//! Persistent named sessions. A daemonized server owns the PTY and terminal
//! model; one local client attaches over a bounded Unix seqpacket protocol.

const std = @import("std");
const platform = @import("platform.zig");
const os = platform.os;
const c = @import("libc.zig");
const config_module = @import("config.zig");
const defaults = @import("defaults.zig");
const model = @import("model.zig");
const compositor_module = @import("compositor.zig");
const protocol = @import("protocol.zig");
const render = @import("render.zig");
const terminal_types = @import("terminal.zig");
const notifications = terminal_types.notifications;
const max_styles = @import("terminal/screen.zig").max_styles;
const theme_config = @import("theme.zig");

comptime {
    if (model.max_tabs != protocol.max_tabs or
        model.max_tab_name_bytes != protocol.max_tab_name_bytes or
        model.max_search_query_bytes != protocol.max_search_query_bytes)
        @compileError("model and protocol tab bounds must match");
}

const stdin_fd: i32 = 0;
const stdout_fd: i32 = 1;
const queue_capacity = 64 * 1024;
const unix_path_capacity = @sizeOf(@FieldType(os.sockaddr.un, "path"));
/// nf-md-layers: one display column plus one trailing space.
const hidden_popup_indicator = "󰹙";
const hidden_popup_indicator_columns: usize = 2;
/// nf-fa-bolt: one display column plus one trailing space.
const tab_activity_indicator = "";
const tab_activity_indicator_columns: usize = 2;
/// Each Nerd Font mode glyph occupies one display column; the renderer adds
/// one trailing space so every mode icon has the same two-column footprint.
const status_terminal_icon = ""; // nf-fa-terminal
const status_pane_icon = "󰕮"; // nf-md-view_dashboard
const status_scroll_icon = "󰹺"; // nf-md-arrow_up_down_bold
const status_lock_icon = "󰌾"; // nf-md-lock
const status_pane_icon_codepoint: u32 = 0xf056e;
const status_scroll_icon_codepoint: u32 = 0xf0e7a;
const status_lock_icon_codepoint: u32 = 0xf033e;
const status_zoom_icon_codepoint: u32 = compositor_module.pane_zoom_icon;
const status_mode_icon_columns: usize = 2;
const selection_scroll_interval_ns: isize = 75 * std.time.ns_per_ms;
const selection_scroll_max_catchup: u64 = 8;
const outer_terminal_probe_timeout_ns: u64 = 500 * std.time.ns_per_ms;
const synchronized_output_timeout_ns: u64 = std.time.ns_per_s;
const output_batch_interval_ns: u64 = 8 * std.time.ns_per_ms;
const input_escape_timeout_ns: u64 = 100 * std.time.ns_per_ms;
const kitty_graphics_query = "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA\x1b\\";
const cell_size_query = "\x1b[16t";
const primary_device_attributes_query = "\x1b[c";

pub const OpenMode = enum {
    attach_or_create,
    attach,
    force_attach,
    create,
};

pub const Paths = struct {
    directory: [:0]const u8,
    socket: [:0]const u8,
    lock: [:0]const u8,
};

extern "c" fn forkpty(
    master: *c_int,
    name: ?[*]u8,
    term: ?*const c.Termios,
    size: ?*const std.posix.winsize,
) std.posix.pid_t;

extern "c" fn openpty(
    master: *c_int,
    slave: *c_int,
    name: ?[*]u8,
    term: ?*const c.Termios,
    size: ?*const std.posix.winsize,
) c_int;

const ByteQueue = struct {
    bytes: [queue_capacity]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    fn available(self: *const ByteQueue) usize {
        return self.bytes.len - self.len;
    }

    fn isFull(self: *const ByteQueue) bool {
        return self.len == self.bytes.len;
    }

    fn writeSlice(self: *ByteQueue) []u8 {
        if (self.isFull()) return self.bytes[0..0];
        const tail = (self.head + self.len) % self.bytes.len;
        return self.bytes[tail..][0..@min(self.available(), self.bytes.len - tail)];
    }

    fn readSlice(self: *const ByteQueue) []const u8 {
        if (self.len == 0) return self.bytes[0..0];
        return self.bytes[self.head..][0..@min(self.len, self.bytes.len - self.head)];
    }

    fn produce(self: *ByteQueue, amount: usize) void {
        std.debug.assert(amount <= self.available());
        self.len += amount;
    }

    fn consume(self: *ByteQueue, amount: usize) void {
        std.debug.assert(amount <= self.len);
        self.head = (self.head + amount) % self.bytes.len;
        self.len -= amount;
    }

    fn append(self: *ByteQueue, source: []const u8) usize {
        var copied: usize = 0;
        while (copied < source.len and !self.isFull()) {
            const destination = self.writeSlice();
            const amount = @min(destination.len, source.len - copied);
            @memcpy(destination[0..amount], source[copied..][0..amount]);
            self.produce(amount);
            copied += amount;
        }
        return copied;
    }
};

const CommandQueue = struct {
    const Entry = struct {
        bytes: [
            1 + @max(
                protocol.max_tab_name_bytes,
                protocol.max_search_query_bytes,
            )
        ]u8 = undefined,
        len: u8,
    };

    values: [32]Entry = undefined,
    head: usize = 0,
    len: usize = 0,

    fn push(self: *CommandQueue, value: protocol.Command) bool {
        return self.pushArgument(value, "");
    }

    fn pushArgument(
        self: *CommandQueue,
        value: protocol.Command,
        argument: []const u8,
    ) bool {
        std.debug.assert(argument.len <= self.values[0].bytes.len - 1);
        if (self.len == self.values.len) return false;
        const index = (self.head + self.len) % self.values.len;
        self.values[index].bytes[0] = @backingInt(value);
        @memcpy(self.values[index].bytes[1..][0..argument.len], argument);
        self.values[index].len = @intCast(1 + argument.len);
        self.len += 1;
        return true;
    }

    fn pushMouseEvent(self: *CommandQueue, event: protocol.MouseEvent) bool {
        var argument: [protocol.mouse_event_argument_len]u8 = undefined;
        const payload = protocol.mouseEventPayload(&argument, event);
        const motion = event.button & 32 != 0;
        if (self.len != 0) {
            const last_index = (self.head + self.len - 1) % self.values.len;
            const last = &self.values[last_index];
            if (last.bytes[0] == @backingInt(protocol.Command.mouse_event)) {
                const last_event = protocol.mouseEvent(last.bytes[1..last.len]) catch null;
                if (last_event) |previous| {
                    if ((motion and previous.button & 32 != 0) or
                        (event.release and self.len == self.values.len and
                            previous.button & 32 != 0))
                    {
                        @memcpy(last.bytes[1..][0..payload.len], payload);
                        last.len = @intCast(1 + payload.len);
                        return true;
                    }
                }
            }
        }
        // A captured press must leave room for at least one final motion or
        // release so bounded input bursts cannot strand server-side drag state.
        if (!event.release and !motion and self.len + 1 >= self.values.len) return false;
        return self.pushArgument(.mouse_event, payload);
    }

    fn front(self: *const CommandQueue) protocol.Command {
        std.debug.assert(self.len != 0);
        return @fromBackingInt(@intCast(self.values[self.head].bytes[0]));
    }

    fn frontPayload(self: *const CommandQueue) []const u8 {
        std.debug.assert(self.len != 0);
        return self.values[self.head].bytes[0..self.values[self.head].len];
    }

    fn pop(self: *CommandQueue) void {
        std.debug.assert(self.len != 0);
        self.head = (self.head + 1) % self.values.len;
        self.len -= 1;
    }
};

const ClientCommandMode = enum {
    normal,
    locked,
    tab,
    pane,
    resize,
    rename_tab,
    search,
    search_prompt,
};

const FrameChromeMode = enum {
    normal,
    locked,
    tab,
    pane,
    scroll,
};

/// Coordinates of the tab cells actually drawn, in the outer terminal's
/// one-based mouse space. Rebuilt with chrome so clipping never leaves stale
/// targets for tabs that are no longer visible.
const StatusTabHits = struct {
    const Span = struct { first: u16, end: u16, tab: u8 };
    row: u16 = 0,
    spans: [protocol.max_tabs]Span = undefined,
    count: usize = 0,

    fn tabAt(self: *const StatusTabHits, column: u16) ?u8 {
        for (self.spans[0..self.count]) |span| {
            if (column >= span.first and column < span.end) return span.tab;
        }
        return null;
    }
};

const ClientInputState = struct {
    session_prefix: bool = false,
    command_mode: ClientCommandMode = .normal,
    rename_bytes: [protocol.max_tab_name_bytes]u8 = undefined,
    rename_len: u8 = 0,
    rename_returns_to_tab: bool = false,
    ui_extensions_supported: bool = false,
    chrome_cells_supported: bool = false,
    search_supported: bool = false,
    native_clipboard_supported: bool = false,
    pane_zoom_supported: bool = false,
    pane_swap_supported: bool = false,
    terminal_queries_supported: bool = false,
    terminal_responses_supported: bool = false,
    terminal_notifications_supported: bool = false,
    terminal_query_replies_pending: u8 = 0,
    search_bytes: [protocol.max_search_query_bytes]u8 = undefined,
    search_len: u8 = 0,
    search_prompt_bytes: [protocol.max_search_query_bytes]u8 = undefined,
    search_prompt_len: u8 = 0,
    tab_count: u8 = 1,
    active_tab: u8 = 0,
    tab_origin: u8 = 0,
    status_position: config_module.StatusPosition = .top,
    status_tabs: ?*StatusTabHits = null,
    prefix_byte: u8,
    tab_prefix_byte: u8,
    pane_prefix_byte: u8,
    resize_prefix_byte: u8 = 0x0e,

    fn renameSlice(self: *const ClientInputState) []const u8 {
        return self.rename_bytes[0..self.rename_len];
    }

    fn searchSlice(self: *const ClientInputState) []const u8 {
        return self.search_bytes[0..self.search_len];
    }

    fn searchPromptSlice(self: *const ClientInputState) []const u8 {
        return self.search_prompt_bytes[0..self.search_prompt_len];
    }

    fn statusLabel(self: *const ClientInputState) []const u8 {
        if (self.session_prefix) return " TMUX ";
        return switch (self.command_mode) {
            .normal => " NORMAL ",
            .locked => " LOCKED ",
            .tab => " TAB ",
            .pane => " PANE ",
            .resize => " RESIZE ",
            .rename_tab => " RENAME ",
            .search, .search_prompt => " SEARCH ",
        };
    }

    fn statusIcon(self: *const ClientInputState) []const u8 {
        if (self.session_prefix) return status_terminal_icon;
        return switch (self.command_mode) {
            .locked => status_lock_icon,
            .pane => status_pane_icon,
            .search, .search_prompt => status_scroll_icon,
            else => status_terminal_icon,
        };
    }

    fn frameChromeMode(self: *const ClientInputState) FrameChromeMode {
        return switch (self.command_mode) {
            .locked => .locked,
            .tab => .tab,
            .pane => .pane,
            .search, .search_prompt => .scroll,
            else => .normal,
        };
    }

    fn statusBackground(
        self: *const ClientInputState,
        configured_theme: *const theme_config.Theme,
    ) theme_config.Rgb {
        if (self.session_prefix) return configured_theme.status_tmux_mode_background;
        return switch (self.command_mode) {
            .normal => configured_theme.status_normal_mode_background,
            .locked => configured_theme.status_locked_mode_background,
            .tab => configured_theme.status_tab_mode_background,
            .pane => configured_theme.status_pane_mode_background,
            .resize => configured_theme.status_resize_mode_background,
            .rename_tab => configured_theme.status_rename_mode_background,
            .search, .search_prompt => configured_theme.status_search_mode_background,
        };
    }

    fn syncTabs(self: *ClientInputState, state: protocol.TabState) void {
        self.tab_count = state.count;
        self.active_tab = state.active;
    }

    fn enterTabMode(self: *ClientInputState) void {
        self.command_mode = .tab;
        self.tab_origin = self.active_tab;
    }

    fn previewPreviousTab(self: *ClientInputState) void {
        if (self.tab_count <= 1) return;
        self.active_tab = if (self.active_tab == 0)
            self.tab_count - 1
        else
            self.active_tab - 1;
    }

    fn previewNextTab(self: *ClientInputState) void {
        if (self.tab_count <= 1) return;
        self.active_tab = if (self.active_tab + 1 >= self.tab_count)
            0
        else
            self.active_tab + 1;
    }

    fn previewClosedTab(self: *ClientInputState) void {
        if (self.tab_count <= 1) return;
        const closed = self.active_tab;
        self.tab_count -= 1;
        self.active_tab = if (closed >= self.tab_count) self.tab_count - 1 else closed;
        if (self.tab_origin > closed) {
            self.tab_origin -= 1;
        } else if (self.tab_origin == closed) {
            self.tab_origin = self.active_tab;
        }
    }

    fn leaveRenameMode(self: *ClientInputState) void {
        self.command_mode = if (self.rename_returns_to_tab) .tab else .normal;
        self.rename_returns_to_tab = false;
        self.rename_len = 0;
    }

    fn enterSearchMode(self: *ClientInputState) void {
        self.command_mode = .search;
        self.search_len = 0;
        self.search_prompt_len = 0;
    }

    fn beginSearchPrompt(self: *ClientInputState) void {
        self.command_mode = .search_prompt;
        @memcpy(
            self.search_prompt_bytes[0..self.search_len],
            self.search_bytes[0..self.search_len],
        );
        self.search_prompt_len = self.search_len;
    }

    fn cancelSearchPrompt(self: *ClientInputState) void {
        self.command_mode = .search;
        self.search_prompt_len = 0;
    }

    fn leaveSearchMode(self: *ClientInputState) void {
        self.command_mode = .normal;
        self.search_len = 0;
        self.search_prompt_len = 0;
    }
};

const MouseDecoder = struct {
    const terminal_response_capacity = 8;

    pending: [64]u8 = undefined,
    pending_len: usize = 0,
    deadline: ?u64 = null,
    status_click_active: bool = false,
    terminal_response_bytes: [terminal_response_capacity][64]u8 = undefined,
    terminal_response_lens: [terminal_response_capacity]u8 = undefined,
    terminal_response_head: usize = 0,
    terminal_response_len: usize = 0,

    fn terminalResponse(self: *const MouseDecoder) []const u8 {
        std.debug.assert(self.terminal_response_len != 0);
        const len = self.terminal_response_lens[self.terminal_response_head];
        return self.terminal_response_bytes[self.terminal_response_head][0..len];
    }

    fn popTerminalResponse(self: *MouseDecoder) void {
        std.debug.assert(self.terminal_response_len != 0);
        self.terminal_response_head =
            (self.terminal_response_head + 1) % terminal_response_capacity;
        self.terminal_response_len -= 1;
    }

    fn pushTerminalResponse(self: *MouseDecoder, response: []const u8) bool {
        std.debug.assert(response.len <= self.terminal_response_bytes[0].len);
        if (self.terminal_response_len == terminal_response_capacity) return false;
        const index = (self.terminal_response_head + self.terminal_response_len) %
            terminal_response_capacity;
        @memcpy(self.terminal_response_bytes[index][0..response.len], response);
        self.terminal_response_lens[index] = @intCast(response.len);
        self.terminal_response_len += 1;
        return true;
    }

    fn feed(
        self: *MouseDecoder,
        source: []const u8,
        outgoing: *ByteQueue,
        input_state: *ClientInputState,
        detach: *bool,
        server_capabilities: u8,
        terminal_modes: u16,
        commands: *CommandQueue,
    ) void {
        for (source) |byte| {
            if (self.pending_len == 0) {
                if (byte == 0x1b) {
                    self.pending[0] = byte;
                    self.pending_len = 1;
                } else {
                    processClientByte(
                        byte,
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    );
                }
                continue;
            }

            if (self.pending_len == 1 and enqueueAltPaneCommand(
                byte,
                input_state,
                server_capabilities,
                commands,
            )) {
                self.pending_len = 0;
                continue;
            }

            if (self.pending_len == self.pending.len) {
                self.flushPending(
                    outgoing,
                    input_state,
                    detach,
                    server_capabilities,
                    commands,
                );
            }
            self.pending[self.pending_len] = byte;
            self.pending_len += 1;

            if (input_state.terminal_query_replies_pending != 0 and
                self.pending_len >= 2 and self.pending[0] == 0x1b and
                self.pending[1] == ']')
            {
                const complete = byte == 0x07 or
                    (byte == '\\' and self.pending_len >= 2 and
                        self.pending[self.pending_len - 2] == 0x1b);
                if (complete) {
                    const response = self.pending[0..self.pending_len];
                    if (protocol.terminalColorResponse(response)) |_| {
                        _ = self.pushTerminalResponse(response);
                        input_state.terminal_query_replies_pending -= 1;
                        self.pending_len = 0;
                    } else |_| {
                        self.flushPending(
                            outgoing,
                            input_state,
                            detach,
                            server_capabilities,
                            commands,
                        );
                    }
                }
                continue;
            }

            if (input_state.command_mode == .tab and (byte == 'C' or byte == 'D')) {
                if (decodeTabArrow(self.pending[0..self.pending_len])) |event| {
                    if (event.event_type != 3) processClientByte(
                        @intCast(event.codepoint),
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    );
                    self.pending_len = 0;
                    continue;
                }
            }

            if (byte == 'u') {
                if (decodeKittyKey(self.pending[0..self.pending_len])) |event| {
                    if (!consumeKittyKey(
                        event,
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    )) self.flushPending(
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    );
                    self.pending_len = 0;
                    continue;
                }
            }

            if (self.pending_len == 3 and self.pending[0] == 0x1b and
                self.pending[1] == '[' and input_state.command_mode == .resize)
            {
                if (resizeArrowKey(byte)) |key| {
                    processClientByte(
                        key,
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    );
                    self.pending_len = 0;
                    continue;
                }
            }

            if (self.pending_len == 3 and
                input_state.command_mode == .search and
                self.pending[0] == 0x1b and
                (self.pending[1] == '[' or self.pending[1] == 'O'))
            {
                if (searchArrowCommand(input_state, byte)) |command_value| {
                    _ = commands.push(command_value);
                    self.pending_len = 0;
                    continue;
                }
            }

            if (self.pending_len == 4 and
                input_state.command_mode == .search and
                self.pending[0] == 0x1b and self.pending[1] == '[' and byte == '~')
            {
                const command_value: ?protocol.Command = switch (self.pending[2]) {
                    '5' => .scroll_page_up,
                    '6' => .scroll_page_down,
                    else => null,
                };
                if (command_value) |value| {
                    _ = commands.push(value);
                    self.pending_len = 0;
                    continue;
                }
            }

            const partial_tab_arrow = input_state.command_mode == .tab and
                self.pending_len == 2 and byte == 'O';
            const search_sequence_prefix = input_state.command_mode == .search and
                ((self.pending_len == 2 and (byte == '[' or byte == 'O')) or
                    (self.pending_len == 3 and self.pending[1] == '[' and
                        (byte == '5' or byte == '6')));
            if (!partial_tab_arrow and !search_sequence_prefix and
                ((self.pending_len == 2 and byte != '[') or
                    (self.pending_len == 3 and byte != '<' and
                        !(byte >= '0' and byte <= '9'))))
            {
                self.flushPending(
                    outgoing,
                    input_state,
                    detach,
                    server_capabilities,
                    commands,
                );
                continue;
            }
            if (self.pending_len < 3) continue;
            if (byte == 'M' or byte == 'm') {
                if (!self.consumeMouse(
                    commands,
                    outgoing,
                    terminal_modes,
                    input_state,
                    server_capabilities,
                ))
                    self.flushPending(
                        outgoing,
                        input_state,
                        detach,
                        server_capabilities,
                        commands,
                    );
                self.pending_len = 0;
            } else if (self.pending_len > 3 and
                !((byte >= '0' and byte <= '9') or byte == ';' or byte == ':'))
            {
                self.flushPending(
                    outgoing,
                    input_state,
                    detach,
                    server_capabilities,
                    commands,
                );
            }
        }

        // ESC and ESC [ can be the beginning of a split keyboard event.
        // A short deadline lets a standalone Escape work without replaying a
        // partial encoded key through the command-mode byte parser.
        const mouse_report = self.pending_len >= 3 and self.pending[1] == '[' and
            self.pending[2] == '<';
        const terminal_response = input_state.terminal_query_replies_pending != 0 and
            self.pending_len >= 2 and self.pending[1] == ']';
        self.deadline = if (self.pending_len != 0 and !mouse_report and !terminal_response)
            (monotonicNanoseconds() orelse 0) +| input_escape_timeout_ns
        else
            null;
    }

    fn expire(
        self: *MouseDecoder,
        now: u64,
        outgoing: *ByteQueue,
        input_state: *ClientInputState,
        detach: *bool,
        server_capabilities: u8,
        commands: *CommandQueue,
    ) bool {
        const end = self.deadline orelse return false;
        if (now < end) return false;
        self.flushPending(outgoing, input_state, detach, server_capabilities, commands);
        return true;
    }

    fn consumeMouse(
        self: *MouseDecoder,
        commands: *CommandQueue,
        outgoing: *ByteQueue,
        terminal_modes: u16,
        input_state: *ClientInputState,
        server_capabilities: u8,
    ) bool {
        if (self.pending_len < 5 or self.pending[0] != 0x1b or
            self.pending[1] != '[' or self.pending[2] != '<') return false;
        var fields = std.mem.splitScalar(u8, self.pending[3 .. self.pending_len - 1], ';');
        const button_text = fields.next() orelse return false;
        const column_text = fields.next() orelse return false;
        const row_text = fields.next() orelse return false;
        if (fields.next() != null or button_text.len == 0 or
            column_text.len == 0 or row_text.len == 0) return false;
        const button = std.fmt.parseInt(u16, button_text, 10) catch return false;
        const column = std.fmt.parseInt(u16, column_text, 10) catch return false;
        const row = std.fmt.parseInt(u16, row_text, 10) catch return false;
        const released = self.pending[self.pending_len - 1] == 'm';
        if (self.status_click_active) {
            if (released) self.status_click_active = false;
            return true;
        }

        // Locked mode deliberately owns and discards outer mouse reports. It
        // cannot change focus, move a split, or resize a frame until Ctrl-g
        // returns the client to normal mode. Shift-selection remains handled
        // by the outer terminal before a report reaches mnfld.
        if (input_state.command_mode == .locked) return true;

        if (input_state.status_tabs) |hits| {
            if (hits.row != 0 and row == hits.row) {
                // The status row belongs to mnfld, even outside tab labels.
                // Keep the release/drag of a tab press out of the new pane.
                if (button == 0 and !released) {
                    self.status_click_active = true;
                    if (server_capabilities & protocol.capability_named_tabs != 0) {
                        if (hits.tabAt(column)) |tab| {
                            if (tab < input_state.tab_count and commands.pushArgument(.select_tab, &.{tab})) {
                                input_state.leaveSearchMode();
                                input_state.session_prefix = false;
                                input_state.rename_len = 0;
                                input_state.rename_returns_to_tab = false;
                                input_state.active_tab = tab;
                                input_state.tab_origin = tab;
                            }
                        }
                    }
                }
                return true;
            }
        }

        const search_mode = input_state.command_mode == .search or input_state.command_mode == .search_prompt;
        if (search_mode and button & 64 != 0 and
            self.pending[self.pending_len - 1] == 'M')
        {
            const command_value: protocol.Command = switch (button & 3) {
                0 => .scroll_up,
                1 => .scroll_down,
                else => return true,
            };
            _ = commands.push(command_value);
            return true;
        }

        if (input_state.ui_extensions_supported) {
            const content_row = if (input_state.status_position == .top) row -| 1 else row;
            _ = commands.pushMouseEvent(.{
                .button = button,
                .column = column,
                .row = content_row,
                .release = self.pending[self.pending_len - 1] == 'm',
            });
            return true;
        }

        if (terminal_types.modes.hasMouseTracking(terminal_modes)) {
            if (input_state.status_position == .top) {
                if (row <= 1) return true;
                var translated_buffer: [64]u8 = undefined;
                const translated = std.fmt.bufPrint(
                    &translated_buffer,
                    "\x1b[<{d};{d};{d}{c}",
                    .{ button, column, row - 1, self.pending[self.pending_len - 1] },
                ) catch return false;
                _ = outgoing.append(translated);
            } else {
                _ = outgoing.append(self.pending[0..self.pending_len]);
            }
            return true;
        }

        // Valid non-wheel mouse reports are intentionally consumed. Manifold
        // owns mouse reporting while attached; Shift remains available to the
        // outer terminal for native selection.
        if (button & 64 == 0 or self.pending[self.pending_len - 1] != 'M') return true;
        const direction: enum { up, down } = switch (button & 3) {
            0 => .up,
            1 => .down,
            else => return true,
        };
        if (terminal_modes & terminal_types.modes.alternate_screen != 0) {
            const application = terminal_modes & terminal_types.modes.application_cursor_keys != 0;
            const sequence = if (application)
                (if (direction == .up) "\x1bOA" else "\x1bOB")
            else if (direction == .up)
                "\x1b[A"
            else
                "\x1b[B";
            for (0..3) |_| _ = outgoing.append(sequence);
        } else {
            _ = commands.push(if (direction == .up) .scroll_up else .scroll_down);
        }
        return true;
    }

    fn flushPending(
        self: *MouseDecoder,
        outgoing: *ByteQueue,
        input_state: *ClientInputState,
        detach: *bool,
        server_capabilities: u8,
        commands: *CommandQueue,
    ) void {
        self.deadline = null;
        if (self.pending_len >= 2 and self.pending[0] == 0x1b and
            (self.pending[1] == '[' or self.pending[1] == 'O') and
            clientCommandActive(input_state))
        {
            // Unbound encoded keys belong to the current command mode. Their
            // leading Escape is not a request to leave that mode.
            self.pending_len = 0;
            return;
        }
        for (self.pending[0..self.pending_len]) |byte|
            processClientByte(
                byte,
                outgoing,
                input_state,
                detach,
                server_capabilities,
                commands,
            );
        self.pending_len = 0;
    }
};

const SignalMask = platform.SignalMask;

const ClientTerminal = struct {
    original: c.Termios,
    active: bool = false,

    fn enter() !ClientTerminal {
        if (std.c.isatty(stdin_fd) != 1 or std.c.isatty(stdout_fd) != 1)
            return error.NotATerminal;
        const original = try c.getTermios(stdin_fd);
        var raw = original;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;
        try c.setTermios(stdin_fd, .FLUSH, raw);
        errdefer c.setTermios(stdin_fd, .FLUSH, original) catch {};
        try writeAll(stdout_fd, "\x1b[22;2t\x1b[?1049h\x1b[2J\x1b[H\x1b[?25l\x1b[>0u");
        return .{ .original = original, .active = true };
    }

    fn restore(self: *ClientTerminal) void {
        if (!self.active) return;
        writeAll(
            stdout_fd,
            "\x1b[?2026l\x1b[?1l\x1b>\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1003l" ++
                "\x1b[?1006l\x1b[0m\x1b[?25h\x1b[<u\x1b[?1049l\x1b[23;2t",
        ) catch {};
        c.setTermios(stdin_fd, .FLUSH, self.original) catch {};
        self.active = false;
    }
};

const ClientModeState = struct {
    applied: u16 = 0xffff,

    fn update(
        self: *ClientModeState,
        writer: *std.Io.Writer,
        scrollback_supported: bool,
        ui_extensions_supported: bool,
        inner: u16,
    ) !void {
        const client_bits = terminal_types.modes.application_cursor_keys |
            terminal_types.modes.application_keypad |
            terminal_types.modes.bracketed_paste |
            terminal_types.modes.mouse_tracking_mask |
            terminal_types.modes.sgr_mouse |
            terminal_types.modes.keyboard_mask;
        var desired = inner & client_bits;
        if (!terminal_types.modes.hasMouseTracking(inner) and scrollback_supported) {
            desired |= terminal_types.modes.mouse_button | terminal_types.modes.sgr_mouse;
        }
        if (ui_extensions_supported)
            desired |= terminal_types.modes.mouse_button_motion | terminal_types.modes.sgr_mouse;
        if (desired == self.applied) return;

        try writer.writeAll(
            "\x1b[?1l\x1b>\x1b[?2004l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1006l",
        );
        if (desired & terminal_types.modes.application_cursor_keys != 0)
            try writer.writeAll("\x1b[?1h");
        if (desired & terminal_types.modes.application_keypad != 0)
            try writer.writeAll("\x1b=");
        if (desired & terminal_types.modes.bracketed_paste != 0)
            try writer.writeAll("\x1b[?2004h");
        if (desired & terminal_types.modes.mouse_button != 0)
            try writer.writeAll("\x1b[?1000h");
        if (desired & terminal_types.modes.mouse_button_motion != 0)
            try writer.writeAll("\x1b[?1002h");
        if (desired & terminal_types.modes.mouse_any_motion != 0)
            try writer.writeAll("\x1b[?1003h");
        if (desired & terminal_types.modes.sgr_mouse != 0)
            try writer.writeAll("\x1b[?1006h");
        try writer.print("\x1b[={d}u", .{terminal_types.modes.keyboardFlags(desired)});
        self.applied = desired;
    }
};

pub fn makePaths(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
    name: []const u8,
) !Paths {
    try validateName(name);
    const directory = directory: {
        if (environment.get("XDG_RUNTIME_DIR")) |base| {
            const candidate = try std.fmt.allocPrintSentinel(allocator, "{s}/mnfld", .{base}, 0);
            ensureDirectory(candidate) catch {
                const fallback = try std.fmt.allocPrintSentinel(
                    allocator,
                    "/tmp/mnfld-{d}",
                    .{os.getuid()},
                    0,
                );
                try ensureDirectory(fallback);
                break :directory fallback;
            };
            break :directory candidate;
        }
        const fallback = try std.fmt.allocPrintSentinel(
            allocator,
            "/tmp/mnfld-{d}",
            .{os.getuid()},
            0,
        );
        try ensureDirectory(fallback);
        break :directory fallback;
    };
    const socket = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.sock", .{ directory, name }, 0);
    const lock = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}.lock", .{ directory, name }, 0);
    if (socket.len >= unix_path_capacity) return error.SessionPathTooLong;
    return .{ .directory = directory, .socket = socket, .lock = lock };
}

pub fn open(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment_map: *const std.process.Environ.Map,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    name: []const u8,
    mode: OpenMode,
    configured_theme: *const theme_config.Theme,
    configured_config: *const config_module.Config,
) !u8 {
    const paths = try makePaths(allocator, environment_map, name);
    var socket_fd: i32 = undefined;

    switch (mode) {
        .attach, .force_attach => socket_fd = try connectSocket(paths.socket),
        .create, .attach_or_create => {
            const lock_fd = try acquireLock(paths.lock);
            defer closeFd(lock_fd);

            const existing = connectSocket(paths.socket);
            if (existing) |fd| {
                if (mode == .create) {
                    closeFd(fd);
                    return error.SessionExists;
                }
                socket_fd = fd;
            } else |err| switch (err) {
                error.NoSession => {
                    const original = try c.getTermios(stdin_fd);
                    const size = try normalizedSize(try terminalSize());
                    try launchServer(
                        paths.socket,
                        shell,
                        environment,
                        original,
                        size,
                        configured_config.*,
                        lock_fd,
                    );
                    socket_fd = try connectSocket(paths.socket);
                },
                else => return err,
            }
        },
    }
    defer closeFd(socket_fd);
    return runClient(
        io,
        socket_fd,
        name,
        configured_theme,
        configured_config.prefix,
        configured_config.tab_prefix,
        configured_config.pane_prefix,
        configured_config.resize_prefix,
        configured_config.status_position,
        mode == .force_attach,
    );
}

pub fn list(io: std.Io, paths: Paths, writer: *std.Io.Writer) !void {
    var directory = try std.Io.Dir.openDirAbsolute(io, paths.directory, .{ .iterate = true });
    defer directory.close(io);
    var iterator = directory.iterate();
    var count: usize = 0;
    while (try iterator.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".sock")) continue;
        try writer.print("{s}\n", .{entry.name[0 .. entry.name.len - ".sock".len]});
        count += 1;
    }
    if (count == 0) try writer.writeAll("no sessions\n");
}

fn runClient(
    io: std.Io,
    socket_fd: i32,
    session_name: []const u8,
    configured_theme: *const theme_config.Theme,
    prefix_byte: u8,
    tab_prefix_byte: u8,
    pane_prefix_byte: u8,
    resize_prefix_byte: u8,
    status_position: config_module.StatusPosition,
    force_attach: bool,
) !u8 {
    // Terminal probing and the hello exchange can outlast an SSH resize.
    // Retain WINCH from the first size read until signalfd takes ownership;
    // termination signals keep their normal startup behavior.
    var attach_resize_mask = try SignalMask.blockResize();
    defer attach_resize_mask.restore();
    var outer_size = try normalizedSize(try terminalSize());
    var terminal = try ClientTerminal.enter();
    defer terminal.restore();
    var outer_cell_size = terminalCellSize(outer_size);
    const outer_probe = try probeOuterTerminal(outer_cell_size == null);
    const outer_kitty_graphics = outer_probe.kitty_graphics;
    if (outer_probe.cell_size) |cell_size| outer_cell_size = cell_size;
    outer_size = try refreshClientGeometry(&outer_cell_size);
    var dimensions_buffer: [4]u8 = undefined;
    const initial_server_capabilities = try sendClientHelloAndAwaitReady(
        socket_fd,
        protocol.capability_styled_cells | protocol.capability_multiple_panes |
            protocol.capability_scrollback | protocol.capability_terminal_modes |
            protocol.capability_tabs | protocol.capability_named_tabs |
            protocol.capability_automatic_split |
            protocol.capability_tab_edge_navigation,
        protocol.dimensionsPayload(&dimensions_buffer, outer_size.col, outer_size.row),
        force_attach,
    );
    // A takeover/hello reply can arrive after another window-size change.
    // The extension resize must describe the terminal as it is now.
    outer_size = try refreshClientGeometry(&outer_cell_size);
    try sendMessageBlockingFlags(
        socket_fd,
        .resize,
        protocol.resize_flag_ui_extensions |
            protocol.resize_flag_native_clipboard |
            protocol.resize_flag_chrome_cells |
            protocol.resize_flag_tab_activity |
            protocol.resize_flag_pane_zoom |
            protocol.resize_flag_terminal_queries |
            protocol.resize_flag_terminal_responses |
            (if (outer_kitty_graphics)
                protocol.resize_flag_kitty_graphics
            else
                0),
        protocol.dimensionsPayload(&dimensions_buffer, outer_size.col, outer_size.row),
    );
    try sendMessageBlockingFlags(
        socket_fd,
        .resize,
        protocol.resize_flag_ui_extensions_v2 | protocol.resize_v2_flag_terminal_notifications,
        protocol.dimensionsPayload(&dimensions_buffer, outer_size.col, outer_size.row),
    );
    try setNonBlocking(socket_fd);

    var signal_mask = try SignalMask.block(true, false);
    defer signal_mask.restore();

    const signal_fd = try signal_mask.source();
    defer closeFd(signal_fd);
    const status_clock_fd = try createStatusClockTimer();
    defer closeFd(status_clock_fd);
    const epoll_fd = try createEpoll();
    defer closeFd(epoll_fd);
    try addEpoll(epoll_fd, stdin_fd, os.EPOLL.IN);
    try addEpoll(epoll_fd, socket_fd, os.EPOLL.IN | os.EPOLL.RDHUP);
    try addEpoll(epoll_fd, signal_fd, os.EPOLL.IN);
    try addEpoll(epoll_fd, status_clock_fd, os.EPOLL.IN);

    var output_buffer: [128 * 1024]u8 = undefined;
    var output_file: std.Io.File.Writer = .init(.stdout(), io, &output_buffer);
    const writer = &output_file.interface;
    var tab_state: protocol.TabState = .{ .count = 1, .active = 0 };
    tab_state.setName(0, model.default_tab_name);
    var status_tabs: StatusTabHits = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = prefix_byte,
        .tab_prefix_byte = tab_prefix_byte,
        .pane_prefix_byte = pane_prefix_byte,
        .resize_prefix_byte = resize_prefix_byte,
        .status_position = status_position,
        .status_tabs = &status_tabs,
    };
    input_state.syncTabs(tab_state);
    try writer.print("\x1b]2;mnfld:{s}\x1b\\", .{session_name});
    try render.writeStyleThemed(writer, .default, configured_theme);
    try drawStatus(writer, outer_size, session_name, &input_state, tab_state, configured_theme);
    try writer.flush();

    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var server_capabilities = initial_server_capabilities;
    var inner_terminal_modes: u16 = 0;
    var client_mode_state: ClientModeState = .{};
    var presentation: ClientPresentation = .{};
    var stdin_enabled = true;
    var socket_write_enabled = false;
    var pending_resize: ?std.posix.winsize = null;
    var pending_terminal_geometry: ?std.posix.winsize = null;
    var kitty_graphics_negotiated = false;
    var styles = ClientStyles.init();
    var events: [8]os.epoll_event = undefined;
    var exit_code: ?u8 = null;
    var pending_probe_input = outer_probe.input();

    client_loop: while (exit_code == null) {
        const deadline = if (presentation.deadline) |display_end|
            (if (mouse_decoder.deadline) |input_end| @min(display_end, input_end) else display_end)
        else
            mouse_decoder.deadline;
        const event_count = try waitEpollUntil(epoll_fd, &events, deadline);
        try presentation.expire(writer, monotonicNanoseconds() orelse 0);
        for (events[0..event_count]) |event| {
            const fd = event.data.fd;
            if (fd == stdin_fd and (event.events & os.EPOLL.IN) != 0) {
                var input_bytes: [protocol.max_input - 1]u8 = undefined;
                const amount = std.posix.read(stdin_fd, &input_bytes) catch |err| switch (err) {
                    error.WouldBlock => 0,
                    else => return err,
                };
                if (amount == 0) continue;
                var detach = false;
                processClientInput(
                    input_bytes[0..amount],
                    &outgoing,
                    &input_state,
                    &detach,
                    server_capabilities,
                    inner_terminal_modes,
                    &commands,
                    &mouse_decoder,
                );
                try drawStatus(
                    writer,
                    outer_size,
                    session_name,
                    &input_state,
                    tab_state,
                    configured_theme,
                );
                if (detach) {
                    try serviceClientOutput(
                        socket_fd,
                        &outgoing,
                        &pending_resize,
                        &pending_terminal_geometry,
                        kitty_graphics_negotiated,
                        &commands,
                        &mouse_decoder,
                        input_state.terminal_responses_supported,
                    );
                    _ = try sendMessage(socket_fd, .detach, "");
                    break :client_loop;
                }
            } else if (fd == socket_fd) {
                if ((event.events & os.EPOLL.IN) != 0) {
                    const result = try drainServerMessages(
                        socket_fd,
                        writer,
                        &styles,
                        configured_theme,
                        &server_capabilities,
                        &inner_terminal_modes,
                        &tab_state,
                        outer_size,
                        session_name,
                        &input_state,
                        outer_kitty_graphics,
                        &kitty_graphics_negotiated,
                        &pending_terminal_geometry,
                        &presentation,
                    );
                    if (result) |code| {
                        exit_code = code;
                        break :client_loop;
                    }
                    try client_mode_state.update(
                        writer,
                        server_capabilities & protocol.capability_scrollback != 0,
                        input_state.ui_extensions_supported,
                        inner_terminal_modes,
                    );
                }
                if ((event.events & (os.EPOLL.HUP | os.EPOLL.ERR | os.EPOLL.RDHUP)) != 0)
                    return error.SessionDisconnected;
            } else if (fd == status_clock_fd) {
                try drainStatusClock(status_clock_fd);
                try drawStatus(
                    writer,
                    outer_size,
                    session_name,
                    &input_state,
                    tab_state,
                    configured_theme,
                );
            } else if (fd == signal_fd) {
                var resized = false;
                var terminate = false;
                try drainClientSignals(signal_fd, &resized, &terminate);
                if (terminate) break :client_loop;
                if (resized) {
                    outer_size = try refreshClientGeometry(&outer_cell_size);
                    pending_resize = outer_size;
                    if (kitty_graphics_negotiated)
                        pending_terminal_geometry = outer_size;
                    try render.writeStyleThemed(writer, .default, configured_theme);
                    try writer.writeAll("\x1b[2J");
                    try drawStatus(
                        writer,
                        outer_size,
                        session_name,
                        &input_state,
                        tab_state,
                        configured_theme,
                    );
                }
            }
        }

        if (pending_probe_input.len != 0) {
            var detach = false;
            processClientInput(
                pending_probe_input,
                &outgoing,
                &input_state,
                &detach,
                server_capabilities,
                inner_terminal_modes,
                &commands,
                &mouse_decoder,
            );
            pending_probe_input = pending_probe_input[pending_probe_input.len..];
            try drawStatus(
                writer,
                outer_size,
                session_name,
                &input_state,
                tab_state,
                configured_theme,
            );
            if (detach) {
                _ = try sendMessage(socket_fd, .detach, "");
                break :client_loop;
            }
        }

        const frame_mode_before = input_state.frameChromeMode();
        var detach_after_timeout = false;
        if (mouse_decoder.expire(
            monotonicNanoseconds() orelse 0,
            &outgoing,
            &input_state,
            &detach_after_timeout,
            server_capabilities,
            &commands,
        )) {
            queueClientChromeRefresh(frame_mode_before, &input_state, &commands);
            try drawStatus(writer, outer_size, session_name, &input_state, tab_state, configured_theme);
            if (detach_after_timeout) {
                _ = try sendMessage(socket_fd, .detach, "");
                break :client_loop;
            }
        }

        try serviceClientOutput(
            socket_fd,
            &outgoing,
            &pending_resize,
            &pending_terminal_geometry,
            kitty_graphics_negotiated,
            &commands,
            &mouse_decoder,
            input_state.terminal_responses_supported,
        );
        const wants_write = outgoing.len != 0 or pending_resize != null or
            pending_terminal_geometry != null or commands.len != 0 or
            mouse_decoder.terminal_response_len != 0 or platform.socketPending(socket_fd);
        if (wants_write != socket_write_enabled) {
            try modifyEpoll(
                epoll_fd,
                socket_fd,
                os.EPOLL.IN | os.EPOLL.RDHUP |
                    (if (wants_write) @as(u32, os.EPOLL.OUT) else 0),
            );
            socket_write_enabled = wants_write;
        }
        if (stdin_enabled and outgoing.available() < protocol.max_input) {
            try modifyEpoll(epoll_fd, stdin_fd, 0);
            stdin_enabled = false;
        } else if (!stdin_enabled and outgoing.available() >= protocol.max_input) {
            try modifyEpoll(epoll_fd, stdin_fd, os.EPOLL.IN);
            stdin_enabled = true;
        }
        try presentation.finishBatch(writer);
        try writer.flush();
    }

    try presentation.finish(writer);
    try writer.flush();
    return exit_code orelse 0;
}

fn processClientInput(
    source: []const u8,
    outgoing: *ByteQueue,
    input_state: *ClientInputState,
    detach: *bool,
    server_capabilities: u8,
    terminal_modes: u16,
    commands: *CommandQueue,
    mouse_decoder: *MouseDecoder,
) void {
    const frame_mode_before = input_state.frameChromeMode();
    mouse_decoder.feed(
        source,
        outgoing,
        input_state,
        detach,
        server_capabilities,
        terminal_modes,
        commands,
    );
    queueClientChromeRefresh(frame_mode_before, input_state, commands);
}

fn queueClientChromeRefresh(
    frame_mode_before: FrameChromeMode,
    input_state: *const ClientInputState,
    commands: *CommandQueue,
) void {
    const frame_mode_after = input_state.frameChromeMode();
    if (frame_mode_before != frame_mode_after and input_state.chrome_cells_supported) {
        // The original extension command names predate mode-specific frame
        // icons. Both commands are deliberately server-side chrome refreshes;
        // the client owns the actual color and icon choice.
        _ = commands.push(if (frame_mode_after == .tab) .enter_tab_mode else .leave_tab_mode);
    }
}

fn enqueueAltPaneCommand(
    byte: u8,
    input_state: *const ClientInputState,
    server_capabilities: u8,
    commands: *CommandQueue,
) bool {
    const command_value = altPaneCommand(byte, input_state, server_capabilities) orelse
        return false;
    return commands.push(command_value);
}

fn altPaneCommand(
    byte: u8,
    input_state: *const ClientInputState,
    server_capabilities: u8,
) ?protocol.Command {
    if (input_state.command_mode != .normal or input_state.session_prefix or
        server_capabilities & protocol.capability_multiple_panes == 0) return null;
    return switch (byte) {
        'n' => if (server_capabilities & protocol.capability_automatic_split != 0)
            .split_automatic
        else
            .split_vertical,
        'p' => if (server_capabilities & protocol.capability_tab_edge_navigation != 0)
            .new_popup
        else
            return null,
        'h' => if (server_capabilities & protocol.capability_tab_edge_navigation != 0)
            .focus_left_or_previous_tab
        else
            .focus_left,
        'j' => .focus_down,
        'k' => .focus_up,
        'l' => if (server_capabilities & protocol.capability_tab_edge_navigation != 0)
            .focus_right_or_next_tab
        else
            .focus_right,
        '+', '=' => if (input_state.ui_extensions_supported)
            .resize_increase
        else
            return null,
        '-' => if (input_state.ui_extensions_supported)
            .resize_decrease
        else
            return null,
        else => null,
    };
}

const KittyKey = struct {
    codepoint: u32,
    modifiers: u16,
    event_type: u8,
};

fn clientCommandActive(input_state: *const ClientInputState) bool {
    return input_state.session_prefix or
        (input_state.command_mode != .normal and input_state.command_mode != .locked);
}

fn decodeTabArrow(sequence: []const u8) ?KittyKey {
    if (sequence.len < 3 or sequence[0] != 0x1b) return null;
    const final = sequence[sequence.len - 1];
    const key: u32 = switch (final) {
        'D' => 'h',
        'C' => 'l',
        else => return null,
    };
    if (sequence.len == 3 and (sequence[1] == '[' or sequence[1] == 'O'))
        return .{ .codepoint = key, .modifiers = 0, .event_type = 1 };
    if (sequence[1] != '[') return null;
    // Arrow keys use CSI 1 ; modifiers:event C/D even under Kitty's protocol.
    var event = decodeKeyPayload(sequence[2 .. sequence.len - 1]) orelse return null;
    if (event.codepoint != 1 or (event.modifiers & 0x3f != 0 and
        event.modifiers & 0x3f != 4)) return null;
    event.codepoint = key;
    return event;
}

fn isKittyModifierKey(codepoint: u32) bool {
    // Kitty reserves one contiguous functional-key range for the left/right
    // modifiers and the ISO level shifts. With report-all-keys enabled, these
    // otherwise textless events are emitted as CSI-u sequences.
    return codepoint >= 57441 and codepoint <= 57454;
}

fn decodeKittyKey(sequence: []const u8) ?KittyKey {
    if (sequence.len < 4 or sequence[0] != 0x1b or sequence[1] != '[' or
        sequence[sequence.len - 1] != 'u') return null;
    return decodeKeyPayload(sequence[2 .. sequence.len - 1]);
}

fn decodeKeyPayload(payload: []const u8) ?KittyKey {
    const first_separator = std.mem.indexOfScalar(u8, payload, ';');
    const key_field = payload[0 .. first_separator orelse payload.len];
    const key_end = std.mem.indexOfScalar(u8, key_field, ':') orelse key_field.len;
    if (key_end == 0) return null;
    const codepoint = std.fmt.parseInt(u32, key_field[0..key_end], 10) catch return null;

    var modifier_value: u16 = 1;
    var event_type: u8 = 1;
    if (first_separator) |separator| {
        const remaining = payload[separator + 1 ..];
        const field_end = std.mem.indexOfScalar(u8, remaining, ';') orelse remaining.len;
        const modifier_field = remaining[0..field_end];
        const event_separator = std.mem.indexOfScalar(u8, modifier_field, ':');
        const modifier_end = event_separator orelse modifier_field.len;
        if (modifier_end == 0) return null;
        modifier_value = std.fmt.parseInt(
            u16,
            modifier_field[0..modifier_end],
            10,
        ) catch return null;
        if (modifier_value == 0) return null;
        if (event_separator) |event_start| {
            const event_bytes = modifier_field[event_start + 1 ..];
            if (event_bytes.len == 0) return null;
            event_type = std.fmt.parseInt(u8, event_bytes, 10) catch return null;
            if (event_type < 1 or event_type > 3) return null;
        }
    }
    return .{
        .codepoint = codepoint,
        .modifiers = modifier_value - 1,
        .event_type = event_type,
    };
}

fn consumeKittyKey(
    event: KittyKey,
    outgoing: *ByteQueue,
    input_state: *ClientInputState,
    detach: *bool,
    server_capabilities: u8,
    commands: *CommandQueue,
) bool {
    const primary_modifiers = event.modifiers & 0x3f;
    const released = event.event_type == 3;

    if (input_state.command_mode == .tab and primary_modifiers == 4 and
        (event.codepoint == 'h' or event.codepoint == 'l'))
    {
        if (!released) processClientByte(
            @intCast(event.codepoint),
            outgoing,
            input_state,
            detach,
            server_capabilities,
            commands,
        );
        return true;
    }

    if (primary_modifiers == 4 and event.codepoint >= 'a' and event.codepoint <= 'z') {
        const control_byte: u8 = @intCast(event.codepoint - 'a' + 1);
        if (clientOwnsControlByte(control_byte, input_state, server_capabilities)) {
            if (!released) processClientByte(
                control_byte,
                outgoing,
                input_state,
                detach,
                server_capabilities,
                commands,
            );
            return true;
        }
    }

    if (primary_modifiers == 2 and event.codepoint <= 0x7f) {
        const byte: u8 = @intCast(event.codepoint);
        if (altPaneCommand(byte, input_state, server_capabilities)) |command_value| {
            if (!released) _ = commands.push(command_value);
            return true;
        }
    }

    const client_command_active = clientCommandActive(input_state);
    if (client_command_active and isKittyModifierKey(event.codepoint)) return true;
    if (client_command_active and event.codepoint <= 0x7f and
        (primary_modifiers == 0 or primary_modifiers == 1))
    {
        if (!released) {
            var byte: u8 = @intCast(event.codepoint);
            if (primary_modifiers == 1 and byte >= 'a' and byte <= 'z')
                byte -= 'a' - 'A';
            processClientByte(
                byte,
                outgoing,
                input_state,
                detach,
                server_capabilities,
                commands,
            );
        }
        return true;
    }
    return client_command_active;
}

fn clientOwnsControlByte(
    byte: u8,
    input_state: *const ClientInputState,
    server_capabilities: u8,
) bool {
    if (byte == 0x07) return true;
    if (input_state.command_mode == .locked) return false;
    if (byte == input_state.prefix_byte) return true;
    if (byte == input_state.tab_prefix_byte)
        return server_capabilities & protocol.capability_tabs != 0;
    if (byte == input_state.pane_prefix_byte)
        return server_capabilities & protocol.capability_multiple_panes != 0;
    if (byte == input_state.resize_prefix_byte)
        return server_capabilities & protocol.capability_multiple_panes != 0 and
            input_state.ui_extensions_supported;
    return byte == 0x13 and input_state.search_supported and
        server_capabilities & protocol.capability_scrollback != 0;
}

fn resizeArrowKey(byte: u8) ?u8 {
    return switch (byte) {
        'A' => 'k',
        'B' => 'j',
        'C' => 'l',
        'D' => 'h',
        else => null,
    };
}

fn searchArrowCommand(
    input_state: *const ClientInputState,
    byte: u8,
) ?protocol.Command {
    return switch (byte) {
        'A' => if (input_state.search_len == 0)
            .scroll_line_up
        else
            .search_previous,
        'B' => if (input_state.search_len == 0)
            .scroll_line_down
        else
            .search_next,
        else => null,
    };
}

fn processClientByte(
    byte: u8,
    outgoing: *ByteQueue,
    input_state: *ClientInputState,
    detach: *bool,
    server_capabilities: u8,
    commands: *CommandQueue,
) void {
    if (byte == 0x07) {
        if (input_state.command_mode == .locked) {
            input_state.command_mode = .normal;
        } else {
            if (input_state.command_mode == .search or
                input_state.command_mode == .search_prompt)
                _ = commands.push(.scroll_to_live);
            input_state.session_prefix = false;
            input_state.rename_len = 0;
            input_state.rename_returns_to_tab = false;
            input_state.search_len = 0;
            input_state.search_prompt_len = 0;
            input_state.command_mode = .locked;
        }
        return;
    }

    if (input_state.command_mode == .locked) {
        _ = outgoing.append(&.{byte});
        return;
    }

    if (input_state.command_mode == .search_prompt) {
        switch (byte) {
            0x13 => {
                input_state.leaveSearchMode();
                _ = commands.push(.scroll_to_live);
            },
            0x1b => input_state.cancelSearchPrompt(),
            '\r', '\n' => {
                if (input_state.search_prompt_len == 0) {
                    if (commands.push(.search_scrollback)) {
                        input_state.search_len = 0;
                        input_state.cancelSearchPrompt();
                    }
                } else if (commands.pushArgument(
                    .search_scrollback,
                    input_state.searchPromptSlice(),
                )) {
                    @memcpy(
                        input_state.search_bytes[0..input_state.search_prompt_len],
                        input_state.search_prompt_bytes[0..input_state.search_prompt_len],
                    );
                    input_state.search_len = input_state.search_prompt_len;
                    input_state.search_prompt_len = 0;
                    input_state.command_mode = .search;
                }
            },
            0x08, 0x7f => if (input_state.search_prompt_len != 0) {
                input_state.search_prompt_len -= 1;
            },
            0x15 => input_state.search_prompt_len = 0,
            0x20...0x7e => if (input_state.search_prompt_len <
                protocol.max_search_query_bytes)
            {
                input_state.search_prompt_bytes[input_state.search_prompt_len] = byte;
                input_state.search_prompt_len += 1;
            },
            else => {},
        }
        return;
    }

    if (input_state.command_mode == .search) {
        if (byte == 0x13 or byte == 0x1b) {
            input_state.leaveSearchMode();
            _ = commands.push(.scroll_to_live);
        } else if (byte == '/') {
            input_state.beginSearchPrompt();
        } else {
            const command_value: ?protocol.Command = switch (byte) {
                'k' => .scroll_line_up,
                'j' => .scroll_line_down,
                'u' => .scroll_page_up,
                'd' => .scroll_page_down,
                'n' => if (input_state.search_len != 0) .search_next else null,
                'N' => if (input_state.search_len != 0) .search_previous else null,
                else => null,
            };
            if (command_value) |value| _ = commands.push(value);
        }
        return;
    }

    if (input_state.command_mode == .rename_tab) {
        switch (byte) {
            0x1b => {
                input_state.leaveRenameMode();
            },
            '\r', '\n' => {
                if (input_state.rename_len == 0 or commands.pushArgument(
                    .rename_tab,
                    input_state.renameSlice(),
                )) {
                    input_state.leaveRenameMode();
                }
            },
            0x08, 0x7f => if (input_state.rename_len != 0) {
                input_state.rename_len -= 1;
            },
            0x15 => input_state.rename_len = 0,
            0x20...0x7e => if (input_state.rename_len < protocol.max_tab_name_bytes) {
                input_state.rename_bytes[input_state.rename_len] = byte;
                input_state.rename_len += 1;
            },
            else => {},
        }
        return;
    }

    if (input_state.session_prefix) {
        input_state.session_prefix = false;
        if (byte == 'd') {
            detach.* = true;
            return;
        }
        if (server_capabilities & protocol.capability_multiple_panes != 0) {
            const command_value: ?protocol.Command = switch (byte) {
                '%' => .split_vertical,
                '"' => .split_horizontal,
                'h' => .focus_left,
                'j' => .focus_down,
                'k' => .focus_up,
                'l' => .focus_right,
                'o' => .focus_next,
                'x' => .close_pane,
                'z' => if (input_state.pane_zoom_supported)
                    .toggle_pane_zoom
                else
                    null,
                'c' => .new_tab,
                'n' => .next_tab,
                'p' => .previous_tab,
                'w' => .close_tab,
                else => null,
            };
            if (command_value) |value| {
                if (commands.push(value)) return;
            }
        }
        if (server_capabilities & protocol.capability_named_tabs != 0) {
            if (byte >= '1' and byte <= '8') {
                if (commands.pushArgument(.select_tab, &.{byte - '1'})) return;
            }
            if (byte == ',' or byte == 'r') {
                input_state.command_mode = .rename_tab;
                input_state.rename_len = 0;
                input_state.rename_returns_to_tab = false;
                return;
            }
        }
        var pair = [_]u8{ input_state.prefix_byte, byte };
        _ = outgoing.append(&pair);
        return;
    }

    if (input_state.command_mode == .tab) {
        if (byte == '\r' or byte == '\n') {
            input_state.command_mode = .normal;
            return;
        }
        if (byte == 0x1b) {
            if (server_capabilities & protocol.capability_named_tabs != 0 and
                input_state.tab_origin < input_state.tab_count and
                input_state.tab_origin != input_state.active_tab)
            {
                if (!commands.pushArgument(.select_tab, &.{input_state.tab_origin})) return;
                input_state.active_tab = input_state.tab_origin;
            }
            input_state.command_mode = .normal;
            return;
        }
        if (server_capabilities & protocol.capability_tabs == 0) return;
        const command_value: ?protocol.Command = switch (byte) {
            'n' => .new_tab,
            'h', 0x08 => .previous_tab,
            'l', 0x0c => .next_tab,
            'x' => .close_tab,
            else => null,
        };
        if (command_value) |value| {
            if (commands.push(value)) {
                if (value == .previous_tab) input_state.previewPreviousTab();
                if (value == .next_tab) input_state.previewNextTab();
                if (value == .close_tab) input_state.previewClosedTab();
            }
            return;
        }
        if (byte >= '1' and byte <= '8' and
            server_capabilities & protocol.capability_named_tabs != 0)
        {
            if (commands.pushArgument(.select_tab, &.{byte - '1'}) and
                byte - '1' < input_state.tab_count)
                input_state.active_tab = byte - '1';
            return;
        }
        if (byte == 'r' and server_capabilities & protocol.capability_named_tabs != 0) {
            input_state.command_mode = .rename_tab;
            input_state.rename_len = 0;
            input_state.rename_returns_to_tab = true;
        }
        return;
    }

    if (input_state.command_mode == .resize) {
        if (byte == input_state.resize_prefix_byte or byte == '\r' or byte == '\n' or
            byte == ' ' or byte == 0x1b)
        {
            input_state.command_mode = .normal;
            return;
        }
        const command_value: ?protocol.Command = switch (byte) {
            'h' => .resize_increase_left,
            'j' => .resize_increase_down,
            'k' => .resize_increase_up,
            'l' => .resize_increase_right,
            'H' => .resize_decrease_left,
            'J' => .resize_decrease_down,
            'K' => .resize_decrease_up,
            'L' => .resize_decrease_right,
            '=', '+' => .resize_increase,
            '-' => .resize_decrease,
            else => null,
        };
        if (command_value) |value| _ = commands.push(value);
        return;
    }

    if (input_state.command_mode == .pane) {
        input_state.command_mode = .normal;
        if (byte == 0x1b) return;
        if (server_capabilities & protocol.capability_multiple_panes == 0) return;
        const command_value: ?protocol.Command = switch (byte) {
            'h', 'd' => .split_horizontal,
            'v', 'r' => .split_vertical,
            'j' => .focus_down,
            'k' => .focus_up,
            'l' => .focus_right,
            'o' => .focus_next,
            'x' => .close_pane,
            '[' => if (input_state.pane_swap_supported) .swap_pane_left else null,
            ']' => if (input_state.pane_swap_supported) .swap_pane_right else null,
            else => null,
        };
        if (command_value) |value| _ = commands.push(value);
        return;
    }

    if (byte == input_state.prefix_byte) {
        input_state.session_prefix = true;
    } else if (byte == input_state.tab_prefix_byte and
        server_capabilities & protocol.capability_tabs != 0)
    {
        input_state.enterTabMode();
    } else if (byte == input_state.pane_prefix_byte and
        server_capabilities & protocol.capability_multiple_panes != 0)
    {
        input_state.command_mode = .pane;
    } else if (byte == input_state.resize_prefix_byte and
        server_capabilities & protocol.capability_multiple_panes != 0 and
        input_state.ui_extensions_supported)
    {
        input_state.command_mode = .resize;
    } else if (byte == 0x13 and input_state.search_supported and
        server_capabilities & protocol.capability_scrollback != 0)
    {
        input_state.enterSearchMode();
    } else {
        _ = outgoing.append(&.{byte});
    }
}

fn serviceClientOutput(
    socket_fd: i32,
    outgoing: *ByteQueue,
    pending_resize: *?std.posix.winsize,
    pending_terminal_geometry: *?std.posix.winsize,
    kitty_graphics_negotiated: bool,
    commands: *CommandQueue,
    input_decoder: *MouseDecoder,
    terminal_responses_supported: bool,
) !void {
    switch (try platform.flushSocket(socket_fd)) {
        .sent => {},
        .blocked => return,
        .closed => return error.SessionDisconnected,
    }
    if (pending_resize.*) |size| {
        var payload: [4]u8 = undefined;
        switch (try sendMessage(
            socket_fd,
            .resize,
            protocol.dimensionsPayload(&payload, size.col, size.row),
        )) {
            .sent => pending_resize.* = null,
            .blocked => return,
            .closed => return error.SessionDisconnected,
        }
    }
    if (pending_terminal_geometry.*) |size| {
        if (!kitty_graphics_negotiated) {
            pending_terminal_geometry.* = null;
        } else if (size.xpixel == 0 or size.ypixel == 0) {
            pending_terminal_geometry.* = null;
        } else {
            var payload: [protocol.terminal_geometry_payload_len]u8 = undefined;
            switch (try sendMessage(
                socket_fd,
                .terminal_geometry,
                protocol.terminalGeometryPayload(&payload, .{
                    .cols = size.col,
                    .rows = size.row,
                    .pixel_width = size.xpixel,
                    .pixel_height = size.ypixel,
                }),
            )) {
                .sent => pending_terminal_geometry.* = null,
                .blocked => return,
                .closed => return error.SessionDisconnected,
            }
        }
    }
    while (input_decoder.terminal_response_len != 0) {
        const kind: protocol.Kind = if (terminal_responses_supported)
            .terminal_response
        else
            .input;
        switch (try sendMessage(socket_fd, kind, input_decoder.terminalResponse())) {
            .sent => input_decoder.popTerminalResponse(),
            .blocked => return,
            .closed => return error.SessionDisconnected,
        }
    }
    while (commands.len != 0) {
        switch (try sendMessage(socket_fd, .command, commands.frontPayload())) {
            .sent => commands.pop(),
            .blocked => return,
            .closed => return error.SessionDisconnected,
        }
    }
    while (outgoing.len != 0) {
        const source = outgoing.readSlice();
        const amount = @min(source.len, protocol.max_input);
        switch (try sendMessage(socket_fd, .input, source[0..amount])) {
            .sent => outgoing.consume(amount),
            .blocked => return,
            .closed => return error.SessionDisconnected,
        }
    }
}

/// One outer synchronized update spans text, graphics, and cursor packets,
/// including socket backpressure. Graphics-only boundaries from older daemons
/// participate in the same batch without nesting DECSET/DECRST 2026.
const ClientPresentation = struct {
    active: bool = false,
    frame_open: bool = false,
    graphics_open: bool = false,
    deadline: ?u64 = null,

    fn begin(self: *ClientPresentation, writer: *std.Io.Writer) !void {
        if (self.active) return;
        try writer.writeAll("\x1b[?2026h");
        self.active = true;
        self.deadline = if (monotonicNanoseconds()) |now|
            now +| synchronized_output_timeout_ns
        else
            null;
    }

    fn finishBatch(self: *ClientPresentation, writer: *std.Io.Writer) !void {
        if (!self.frame_open and !self.graphics_open) try self.finish(writer);
    }

    fn finish(self: *ClientPresentation, writer: *std.Io.Writer) !void {
        if (self.active) try writer.writeAll("\x1b[?2026l");
        self.* = .{};
    }

    fn expire(self: *ClientPresentation, writer: *std.Io.Writer, now: u64) !void {
        if (self.deadline) |end| {
            if (now >= end) try self.finish(writer);
        }
    }
};

/// Coalesce adjacent PTY reads from applications that do not emit BSU/ESU.
/// The first read sets a fixed deadline, so continuous output cannot postpone
/// presentation indefinitely. No timer runs when output is idle.
const OutputBatch = struct {
    deadline: ?u64 = null,

    fn note(self: *OutputBatch, now: u64) void {
        if (self.deadline == null) self.deadline = now +| output_batch_interval_ns;
    }

    fn pending(self: *OutputBatch, now: u64) ?u64 {
        if (self.deadline) |end| {
            if (now >= end) self.deadline = null;
        }
        return self.deadline;
    }
};

const ClientStyles = struct {
    values: [max_styles]terminal_types.Style,
    count: u16,

    fn init() ClientStyles {
        var result: ClientStyles = undefined;
        result.values[0] = .default;
        result.count = 1;
        return result;
    }

    fn define(self: *ClientStyles, payload: []const u8) !void {
        if (payload.len != protocol.style_payload_len) return error.InvalidStyleMessage;
        const id = std.mem.readInt(u16, payload[0..2], .little);
        if (id >= max_styles or (id != 0 and id > self.count))
            return error.InvalidStyleMessage;
        self.values[id] = .{
            .foreground = .{ .raw = std.mem.readInt(u32, payload[2..6], .little) },
            .background = .{ .raw = std.mem.readInt(u32, payload[6..10], .little) },
            .attributes = std.mem.readInt(u16, payload[10..12], .little),
            .underline_style = payload[12],
        };
        // Style zero starts a complete table replay. Drop the old logical
        // length so recycled IDs cannot remain valid across compositor
        // generations if a genuine layout change rebuilds the registry.
        if (id == 0) {
            self.count = 1;
            return;
        }
        if (id == self.count) self.count += 1;
    }

    fn get(self: *const ClientStyles, id: u16) terminal_types.Style {
        if (id >= self.count) return .default;
        return self.values[id];
    }
};

fn drainServerMessages(
    socket_fd: i32,
    writer: *std.Io.Writer,
    styles: *ClientStyles,
    configured_theme: *const theme_config.Theme,
    server_capabilities: *u8,
    terminal_modes: *u16,
    tab_state: *protocol.TabState,
    outer_size: std.posix.winsize,
    session_name: []const u8,
    input_state: *ClientInputState,
    outer_kitty_graphics: bool,
    kitty_graphics_negotiated: *bool,
    pending_terminal_geometry: *?std.posix.winsize,
    presentation: *ClientPresentation,
) !?u8 {
    var packet_buffer: [protocol.max_packet]u8 = undefined;
    const row_offset: u16 = if (input_state.status_position == .top) 1 else 0;
    while (true) {
        const amount = receivePacket(socket_fd, &packet_buffer) catch |err| switch (err) {
            error.WouldBlock => return null,
            else => return err,
        };
        if (amount == 0) return error.SessionDisconnected;
        const message = try protocol.decode(packet_buffer[0..amount]);
        try presentation.begin(writer);
        switch (message.kind) {
            .ready => server_capabilities.* = message.flags,
            .ui_extensions_v2 => {
                if (message.payload.len != 0) return error.InvalidExtensionMessage;
                input_state.terminal_notifications_supported =
                    message.flags & protocol.ui_extension_v2_terminal_notifications != 0;
            },
            .ui_extensions => {
                if (message.payload.len != 0) return error.InvalidExtensionMessage;
                input_state.ui_extensions_supported = true;
                input_state.chrome_cells_supported =
                    message.flags & protocol.ui_extension_chrome_cells != 0;
                input_state.search_supported =
                    message.flags & protocol.ui_extension_scrollback_search != 0;
                input_state.native_clipboard_supported =
                    message.flags & protocol.ui_extension_native_clipboard != 0;
                input_state.pane_zoom_supported =
                    message.flags & protocol.ui_extension_pane_zoom != 0;
                input_state.terminal_queries_supported =
                    message.flags & protocol.ui_extension_terminal_queries != 0;
                input_state.terminal_responses_supported =
                    message.flags & protocol.ui_extension_terminal_responses != 0;
                kitty_graphics_negotiated.* = outer_kitty_graphics and
                    message.flags & protocol.ui_extension_kitty_graphics != 0;
                if (kitty_graphics_negotiated.*)
                    pending_terminal_geometry.* = outer_size;
            },
            .row => try drawRow(writer, message.payload, configured_theme, row_offset),
            .style => try styles.define(message.payload),
            .styled_row => {
                if (message.flags & ~protocol.styled_row_flag_chrome_only != 0)
                    return error.InvalidRowMessage;
                const chrome_only =
                    message.flags & protocol.styled_row_flag_chrome_only != 0;
                if (chrome_only and !input_state.chrome_cells_supported)
                    return error.InvalidRowMessage;
                if (chrome_only and try drawFocusedTitleRow(writer, message.payload)) {
                    // This reserved row first appeared with the second
                    // extension bundle, so it also proves that new pane
                    // command tags are safe to send to this daemon.
                    input_state.pane_swap_supported = true;
                    continue;
                }
                try drawStyledRowMode(
                    writer,
                    styles,
                    message.payload,
                    configured_theme,
                    row_offset,
                    input_state.command_mode,
                    chrome_only,
                );
            },
            .cursor => try drawCursor(writer, message.payload, row_offset),
            .cursor_visibility => {
                try drawCursorVisibility(writer, message.payload);
                if (message.flags & protocol.cursor_visibility_flag_frame_begin != 0)
                    presentation.frame_open = true;
                if (message.flags & protocol.cursor_visibility_flag_frame_end != 0)
                    presentation.frame_open = false;
            },
            .terminal_modes => {
                if (message.payload.len != 2) return error.InvalidTerminalModesMessage;
                terminal_modes.* = std.mem.readInt(u16, message.payload[0..2], .little);
            },
            .tab_state => {
                tab_state.* = try protocol.tabState(message.payload);
                input_state.syncTabs(tab_state.*);
                try drawStatus(
                    writer,
                    outer_size,
                    session_name,
                    input_state,
                    tab_state.*,
                    configured_theme,
                );
            },
            .graphics_begin => {
                if (!kitty_graphics_negotiated.* or message.payload.len != 0)
                    return error.InvalidGraphicsMessage;
                presentation.graphics_open = true;
                try writer.writeAll("\x1b_Ga=d,d=A,q=2\x1b\\");
            },
            .graphics_command => {
                if (!kitty_graphics_negotiated.*)
                    return error.InvalidGraphicsMessage;
                const command = try protocol.graphicsCommand(message.payload);
                if (command.body.len == 0 or command.body[0] != 'G')
                    return error.InvalidGraphicsMessage;
                if (command.first) try writer.print("\x1b[{d};{d}H", .{
                    command.row + row_offset + 1,
                    command.col + 1,
                });
                try writer.writeAll("\x1b_");
                try writer.writeAll(command.body);
                try writer.writeAll("\x1b\\");
            },
            .graphics_end => {
                if (!kitty_graphics_negotiated.* or message.payload.len != 0)
                    return error.InvalidGraphicsMessage;
                presentation.graphics_open = false;
            },
            .clipboard => {
                if (!input_state.native_clipboard_supported or
                    message.payload.len == 0 or
                    message.payload.len > protocol.max_clipboard_bytes)
                    return error.InvalidClipboardMessage;
                try writeClipboard(writer, message.payload);
            },
            .terminal_query => {
                if (!input_state.terminal_queries_supported)
                    return error.InvalidTerminalQueryMessage;
                try writeTerminalQuery(writer, message.payload);
                input_state.terminal_query_replies_pending +|= 1;
            },
            .terminal_notification => {
                if (!input_state.terminal_notifications_supported)
                    return error.InvalidTerminalNotification;
                const kind = std.enums.fromInt(notifications.Kind, message.flags) orelse
                    return error.InvalidTerminalNotification;
                try notifications.write(writer, kind, message.payload);
            },
            .exit => {
                if (message.payload.len != 1) return error.InvalidExitMessage;
                return message.payload[0];
            },
            .failure => return error.SessionBusy,
            .taken_over => {
                if (message.payload.len != 0) return error.UnexpectedServerMessage;
                return error.SessionTakenOver;
            },
            else => return error.UnexpectedServerMessage,
        }
    }
}

fn drawRow(
    writer: *std.Io.Writer,
    payload: []const u8,
    configured_theme: *const theme_config.Theme,
    row_offset: u16,
) !void {
    if (payload.len < 4) return error.InvalidRowMessage;
    const row = std.mem.readInt(u16, payload[0..2], .little);
    const cols: usize = std.mem.readInt(u16, payload[2..4], .little);
    if (cols > protocol.max_cols or payload.len != 4 + cols * @sizeOf(u32))
        return error.InvalidRowMessage;
    try writer.print("\x1b[?25l\x1b[{d};1H", .{row + row_offset + 1});
    try render.writeStyleThemed(writer, .default, configured_theme);
    for (0..cols) |column| {
        const offset = 4 + column * @sizeOf(u32);
        try render.writeCodepoint(
            writer,
            std.mem.readInt(u32, payload[offset..][0..4], .little),
        );
    }
    try writer.writeAll("\x1b[0m");
}

fn drawStyledRow(
    writer: *std.Io.Writer,
    styles: *const ClientStyles,
    payload: []const u8,
    configured_theme: *const theme_config.Theme,
    row_offset: u16,
    command_mode: ClientCommandMode,
) !void {
    return drawStyledRowMode(
        writer,
        styles,
        payload,
        configured_theme,
        row_offset,
        command_mode,
        false,
    );
}

fn drawFocusedTitleRow(writer: *std.Io.Writer, payload: []const u8) !bool {
    if (payload.len < 4 or
        std.mem.readInt(u16, payload[0..2], .little) != protocol.focused_title_row)
        return false;
    const codepoint_count: usize = std.mem.readInt(u16, payload[2..4], .little);
    if (codepoint_count > terminal_types.Parser.max_title_bytes or
        payload.len != 4 + codepoint_count * protocol.styled_cell_len)
        return error.InvalidTerminalTitleMessage;

    for (0..codepoint_count) |index| {
        const offset = 4 + index * protocol.styled_cell_len;
        const codepoint = std.mem.readInt(u32, payload[offset..][0..4], .little);
        if (std.mem.readInt(u16, payload[offset + 4 ..][0..2], .little) != 0 or
            payload[offset + 6] != 0 or payload[offset + 7] != 0 or
            codepoint < 0x20 or codepoint == 0x7f or
            (codepoint >= 0x80 and codepoint <= 0x9f) or
            codepoint > 0x10ffff or (codepoint >= 0xd800 and codepoint <= 0xdfff))
            return error.InvalidTerminalTitleMessage;
    }

    try writer.writeAll("\x1b]2;");
    for (0..codepoint_count) |index| {
        const offset = 4 + index * protocol.styled_cell_len;
        try render.writeCodepoint(
            writer,
            std.mem.readInt(u32, payload[offset..][0..4], .little),
        );
    }
    try writer.writeAll("\x1b\\");
    return true;
}

fn drawStyledRowMode(
    writer: *std.Io.Writer,
    styles: *const ClientStyles,
    payload: []const u8,
    configured_theme: *const theme_config.Theme,
    row_offset: u16,
    command_mode: ClientCommandMode,
    chrome_only: bool,
) !void {
    if (payload.len < 4) return error.InvalidRowMessage;
    const row = std.mem.readInt(u16, payload[0..2], .little);
    const cols: usize = std.mem.readInt(u16, payload[2..4], .little);
    if (cols > protocol.max_cols or
        payload.len != 4 + cols * protocol.styled_cell_len)
        return error.InvalidRowMessage;

    if (!chrome_only) {
        try writer.print("\x1b[?25l\x1b[{d};1H", .{row + row_offset + 1});
        try render.writeStyleThemed(writer, .default, configured_theme);
    }
    var active_style: u16 = 0;
    var active_ui_flags: u8 = 0;
    var positioned = !chrome_only;
    var wrote_any = false;
    var previous_frame_cell: ?bool = null;
    for (0..cols) |column| {
        const offset = 4 + column * protocol.styled_cell_len;
        const style_id = std.mem.readInt(u16, payload[offset + 4 ..][0..2], .little);
        const cell_width = payload[offset + 6];
        const ui_flags = payload[offset + 7] & terminal_types.Cell.Flag.ui_mask;
        if (style_id >= styles.count or cell_width > 2) return error.InvalidRowMessage;
        if (cell_width == 0) continue;
        const frame_cell = ui_flags & (terminal_types.Cell.Flag.ui_active_border |
            terminal_types.Cell.Flag.ui_inactive_border) != 0;
        if (chrome_only and !frame_cell) {
            positioned = false;
            continue;
        }
        if (!chrome_only and previous_frame_cell != null and
            previous_frame_cell.? != frame_cell)
        {
            positioned = false;
        }
        if (!positioned) {
            if (!wrote_any) try writer.writeAll("\x1b[?25l");
            try writer.print("\x1b[{d};{d}H", .{
                row + row_offset + 1,
                column + 1,
            });
            try render.writeStyleThemed(writer, .default, configured_theme);
            active_style = 0;
            active_ui_flags = 0;
            positioned = true;
        }
        if (style_id != active_style or ui_flags != active_ui_flags) {
            const value = if (ui_flags & terminal_types.Cell.Flag.ui_selection != 0)
                selectionStyle(configured_theme, styles.get(style_id))
            else if (ui_flags & terminal_types.Cell.Flag.ui_search_current_match != 0)
                searchMatchStyle(configured_theme, styles.get(style_id), true)
            else if (ui_flags & terminal_types.Cell.Flag.ui_search_match != 0)
                searchMatchStyle(configured_theme, styles.get(style_id), false)
            else if (ui_flags != 0)
                paneBorderStyle(configured_theme, ui_flags, command_mode)
            else
                styles.get(style_id);
            try render.writeStyleThemed(writer, value, configured_theme);
            active_style = style_id;
            active_ui_flags = ui_flags;
        }
        const codepoint = std.mem.readInt(u32, payload[offset..][0..4], .little);
        try render.writeCodepoint(writer, paneFrameCodepoint(codepoint, ui_flags, command_mode));
        wrote_any = true;
        previous_frame_cell = frame_cell;
    }
    if (!chrome_only or wrote_any) try writer.writeAll("\x1b[0m");
}

fn paneFrameCodepoint(codepoint: u32, flags: u8, command_mode: ClientCommandMode) u32 {
    const icon_role = terminal_types.Cell.Flag.ui_pane_title |
        terminal_types.Cell.Flag.ui_pane_scrollback;
    if (flags & terminal_types.Cell.Flag.ui_active_border == 0 or
        flags & icon_role != icon_role) return codepoint;
    if (codepoint == status_zoom_icon_codepoint) return codepoint;
    return switch (command_mode) {
        .locked => status_lock_icon_codepoint,
        .pane => status_pane_icon_codepoint,
        .search, .search_prompt => status_scroll_icon_codepoint,
        else => codepoint,
    };
}

fn searchMatchStyle(
    configured_theme: *const theme_config.Theme,
    base: terminal_types.Style,
    current: bool,
) terminal_types.Style {
    var value = base;
    const foreground = if (current)
        configured_theme.search_current_match_foreground
    else
        configured_theme.search_match_foreground;
    const background = if (current)
        configured_theme.search_current_match_background
    else
        configured_theme.search_match_background;
    value.foreground = terminal_types.Color.rgb(
        foreground.r,
        foreground.g,
        foreground.b,
    );
    value.background = terminal_types.Color.rgb(
        background.r,
        background.g,
        background.b,
    );
    value.attributes &= ~(terminal_types.Attribute.inverse | terminal_types.Attribute.hidden);
    return value;
}

fn paneBorderStyle(
    configured_theme: *const theme_config.Theme,
    flags: u8,
    command_mode: ClientCommandMode,
) terminal_types.Style {
    const active = flags & terminal_types.Cell.Flag.ui_active_border != 0;
    const zoomed = flags & terminal_types.Cell.Flag.ui_pane_zoom != 0;
    const metadata_role = flags & (terminal_types.Cell.Flag.ui_pane_title |
        terminal_types.Cell.Flag.ui_pane_scrollback);
    const icon_role = terminal_types.Cell.Flag.ui_pane_title |
        terminal_types.Cell.Flag.ui_pane_scrollback;
    const color = if (metadata_role == icon_role)
        if (active)
            configured_theme.pane_active_icon
        else
            configured_theme.pane_inactive_icon
    else if (metadata_role == terminal_types.Cell.Flag.ui_pane_title)
        if (active)
            configured_theme.pane_active_title
        else
            configured_theme.pane_inactive_title
    else if (metadata_role == terminal_types.Cell.Flag.ui_pane_scrollback)
        if (active)
            configured_theme.pane_active_scrollback
        else
            configured_theme.pane_inactive_scrollback
    else if (zoomed)
        configured_theme.pane_zoom_border
    else if (active and command_mode == .tab)
        configured_theme.pane_tab_mode_border
    else if (active and command_mode == .pane)
        configured_theme.pane_pane_mode_border
    else if (active and
        (command_mode == .search or command_mode == .search_prompt))
        configured_theme.pane_search_mode_border
    else if (active)
        configured_theme.pane_active_border
    else
        configured_theme.pane_inactive_border;
    return .{ .foreground = terminal_types.Color.rgb(color.r, color.g, color.b) };
}

fn selectionStyle(
    configured_theme: *const theme_config.Theme,
    base: terminal_types.Style,
) terminal_types.Style {
    var value = base;
    value.foreground = terminal_types.Color.rgb(
        configured_theme.selection_foreground.r,
        configured_theme.selection_foreground.g,
        configured_theme.selection_foreground.b,
    );
    value.background = terminal_types.Color.rgb(
        configured_theme.selection_background.r,
        configured_theme.selection_background.g,
        configured_theme.selection_background.b,
    );
    value.attributes &= ~(terminal_types.Attribute.inverse | terminal_types.Attribute.hidden);
    return value;
}

fn writeClipboard(writer: *std.Io.Writer, bytes: []const u8) !void {
    try writer.writeAll("\x1b]52;c;");
    try std.base64.standard.Encoder.encodeWriter(writer, bytes);
    try writer.writeByte(0x07);
}

fn writeTerminalQuery(writer: *std.Io.Writer, query: []const u8) !void {
    const foreground = terminal_types.Parser.TerminalQuery.default_foreground.sequence();
    const background = terminal_types.Parser.TerminalQuery.default_background.sequence();
    if (!std.mem.eql(u8, query, foreground) and !std.mem.eql(u8, query, background))
        return error.InvalidTerminalQueryMessage;
    try writer.writeAll(query);
}

fn drawCursor(writer: *std.Io.Writer, payload: []const u8, row_offset: u16) !void {
    if (payload.len != 4) return error.InvalidCursorMessage;
    const row = std.mem.readInt(u16, payload[0..2], .little);
    const col = std.mem.readInt(u16, payload[2..4], .little);
    try writer.print("\x1b[{d};{d}H\x1b[?25h", .{ row + row_offset + 1, col + 1 });
}

fn drawCursorVisibility(writer: *std.Io.Writer, payload: []const u8) !void {
    if (payload.len != 1 or payload[0] > 1) return error.InvalidCursorMessage;
    try writer.writeAll(if (payload[0] == 1) "\x1b[?25h" else "\x1b[?25l");
}

fn statusTabName(
    input_state: *const ClientInputState,
    tab_state: *const protocol.TabState,
    tab_index: u8,
) []const u8 {
    if (tab_index == tab_state.active and input_state.command_mode == .rename_tab)
        return if (input_state.rename_len == 0) "_" else input_state.renameSlice();
    return tab_state.name(tab_index);
}

fn statusCenterColumns(
    input_state: *const ClientInputState,
    tab_state: *const protocol.TabState,
) usize {
    const tab_separator_columns: usize = 3;
    var columns = statusModeColumns(input_state);
    var tab_index: u8 = 0;
    while (tab_index < tab_state.count) : (tab_index += 1)
        columns += tab_separator_columns + 4 +
            statusTabName(input_state, tab_state, tab_index).len +
            (if (tab_index != tab_state.active and tab_state.hasActivity(tab_index))
                @as(usize, tab_activity_indicator_columns)
            else
                0) +
            (if (tab_state.hasHiddenPopups(tab_index)) @as(usize, 2) else 0);
    return columns;
}

fn statusSearchSlice(input_state: *const ClientInputState) []const u8 {
    return if (input_state.command_mode == .search_prompt)
        input_state.searchPromptSlice()
    else
        input_state.searchSlice();
}

fn statusModeColumns(input_state: *const ClientInputState) usize {
    var columns = input_state.statusLabel().len + status_mode_icon_columns;
    if (input_state.command_mode == .search_prompt or input_state.search_len != 0) {
        columns += 1 + statusSearchSlice(input_state).len +
            @intFromBool(input_state.command_mode == .search_prompt) + 1;
    }
    return columns;
}

fn formatStatusClockParts(
    buffer: *[48]u8,
    weekday: usize,
    day: u8,
    month: usize,
    year: u16,
    hour: u8,
    minute: u8,
) []const u8 {
    const weekdays = [_][]const u8{
        "Sunday",
        "Monday",
        "Tuesday",
        "Wednesday",
        "Thursday",
        "Friday",
        "Saturday",
    };
    const months = [_][]const u8{
        "Jan", "Feb", "Mar", "Apr", "May", "Jun",
        "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
    };
    if (weekday >= weekdays.len or month >= months.len) return "";
    return std.fmt.bufPrint(
        buffer,
        "{s}, {d:0>2} {s} {d} {d:0>2}:{d:0>2}",
        .{ weekdays[weekday], day, months[month], year, hour, minute },
    ) catch "";
}

fn formatStatusClock(buffer: *[48]u8) []const u8 {
    var now = c.time(null);
    var local: c.Tm = undefined;
    if (c.localtime_r(&now, &local) == null or
        local.tm_wday < 0 or local.tm_mon < 0 or local.tm_mday < 0 or
        local.tm_year < -1900 or local.tm_hour < 0 or local.tm_min < 0) return "";
    return formatStatusClockParts(
        buffer,
        @intCast(local.tm_wday),
        @intCast(local.tm_mday),
        @intCast(local.tm_mon),
        @intCast(local.tm_year + 1900),
        @intCast(local.tm_hour),
        @intCast(local.tm_min),
    );
}

fn drawStatus(
    writer: *std.Io.Writer,
    size: std.posix.winsize,
    session_name: []const u8,
    input_state: *const ClientInputState,
    tab_state: protocol.TabState,
    configured_theme: *const theme_config.Theme,
) !void {
    const tab_separator_columns: usize = 3;
    const clock_icon_columns: usize = 2;
    const mode = input_state.statusLabel();
    const cols: usize = size.col;
    var left_buffer: [36]u8 = undefined;
    const left = std.fmt.bufPrint(
        &left_buffer,
        "{s}{s}",
        .{ defaults.status.session_label, session_name },
    ) catch unreachable;
    const left_columns = @min(cols, left.len);
    var clock_buffer: [48]u8 = undefined;
    const clock = formatStatusClock(&clock_buffer);
    const clock_columns = clock_icon_columns + clock.len;
    var show_clock = clock.len != 0 and clock_columns <= cols and
        left_columns + clock_columns <= cols;
    var clock_start = if (show_clock) cols - clock_columns else cols;

    const desired_center_columns = @min(
        cols,
        statusCenterColumns(input_state, &tab_state),
    );
    var center_columns = desired_center_columns;
    while (center_columns != 0) : (center_columns -= 1) {
        const candidate_start = (cols - center_columns) / 2;
        if (candidate_start >= left_columns and
            candidate_start + center_columns <= clock_start) break;
    }
    const minimum_center_columns = @min(
        desired_center_columns,
        tab_separator_columns + mode.len + status_mode_icon_columns,
    );
    if (show_clock and center_columns < minimum_center_columns) {
        show_clock = false;
        clock_start = cols;
        center_columns = desired_center_columns;
        while (center_columns != 0) : (center_columns -= 1) {
            const candidate_start = (cols - center_columns) / 2;
            if (candidate_start >= left_columns) break;
        }
    }
    const center_start = (cols - center_columns) / 2;
    const base_mode_columns = mode.len + status_mode_icon_columns;
    const desired_mode_columns = statusModeColumns(input_state);
    const mode_columns = if (center_columns >= base_mode_columns)
        @min(center_columns, desired_mode_columns)
    else
        0;
    const status_row: u16 = if (input_state.status_position == .top) 1 else size.row;
    if (input_state.status_tabs) |hits| hits.* = .{ .row = status_row };
    try writer.print("\x1b7\x1b[{d};1H\x1b[0m", .{status_row});
    try writeBackground(writer, configured_theme.status_background);
    try writeForeground(writer, configured_theme.status_accent);
    try writer.splatByteAll(' ', cols);
    try writer.print("\x1b[{d};1H", .{status_row});
    try writer.writeAll(left[0..left_columns]);
    try writer.print("\x1b[{d};{d}H", .{ status_row, center_start + 1 });

    if (mode_columns != 0) {
        try writeBackground(writer, input_state.statusBackground(configured_theme));
        try writeForeground(writer, configured_theme.status_active_foreground);
        try writer.writeAll(mode);
        try writer.writeAll(input_state.statusIcon());
        try writer.writeByte(' ');
        var mode_remaining = mode_columns - base_mode_columns;
        if (mode_remaining != 0) {
            try writer.writeByte('/');
            mode_remaining -= 1;
            const query = statusSearchSlice(input_state);
            const query_len = @min(query.len, mode_remaining);
            try writer.writeAll(query[0..query_len]);
            mode_remaining -= query_len;
            if (input_state.command_mode == .search_prompt and mode_remaining != 0) {
                try writer.writeByte('_');
                mode_remaining -= 1;
            }
            try writer.splatByteAll(' ', mode_remaining);
        }
    }
    try writeBackground(writer, configured_theme.status_background);
    try writeForeground(writer, configured_theme.status_accent);
    var remaining = center_columns - mode_columns;
    var tab_index: u8 = 0;
    while (tab_index < tab_state.count and remaining != 0) : (tab_index += 1) {
        if (remaining < tab_separator_columns) break;
        try writeBackground(writer, configured_theme.status_background);
        try writeForeground(writer, configured_theme.status_accent);
        try writer.writeAll(defaults.status.tab_separator);
        remaining -= tab_separator_columns;
        if (remaining == 0) break;
        const tab_start = center_start + center_columns - remaining;
        const active = tab_index == tab_state.active;
        try writeBackground(
            writer,
            if (active)
                activeTabBackground(input_state.command_mode, configured_theme)
            else
                configured_theme.status_inactive_background,
        );
        const tab_name = statusTabName(input_state, &tab_state, tab_index);
        var number_buffer: [4]u8 = undefined;
        const number = std.fmt.bufPrint(&number_buffer, " {d} ", .{tab_index + 1}) catch
            unreachable;
        try writeForeground(
            writer,
            if (active)
                configured_theme.status_active_number_foreground
            else
                configured_theme.status_foreground,
        );
        const number_len = @min(remaining, number.len);
        try writer.writeAll(number[0..number_len]);
        remaining -= number_len;
        var label_complete = number_len == number.len;
        if (label_complete and remaining != 0) {
            try writeForeground(
                writer,
                if (active)
                    configured_theme.status_active_name_foreground
                else
                    configured_theme.status_foreground,
            );
            const name_len = @min(remaining, tab_name.len);
            try writer.writeAll(tab_name[0..name_len]);
            remaining -= name_len;
            label_complete = name_len == tab_name.len;
            if (label_complete and remaining != 0) {
                try writer.writeByte(' ');
                remaining -= 1;
            } else {
                label_complete = false;
            }
        }
        if (label_complete and tab_index != tab_state.active and
            tab_state.hasActivity(tab_index) and
            remaining >= tab_activity_indicator_columns)
        {
            try writeForeground(writer, configured_theme.status_tab_mode_background);
            try writer.writeAll(tab_activity_indicator);
            try writer.writeByte(' ');
            remaining -= tab_activity_indicator_columns;
        }
        if (label_complete and tab_state.hasHiddenPopups(tab_index) and
            remaining >= hidden_popup_indicator_columns)
        {
            try writeForeground(
                writer,
                if (active)
                    configured_theme.status_active_name_foreground
                else
                    configured_theme.status_foreground,
            );
            try writer.writeAll(hidden_popup_indicator);
            try writer.writeByte(' ');
            remaining -= hidden_popup_indicator_columns;
        }
        if (input_state.status_tabs) |hits| {
            hits.spans[hits.count] = .{
                .first = @intCast(tab_start + 1),
                .end = @intCast(center_start + center_columns - remaining + 1),
                .tab = tab_index,
            };
            hits.count += 1;
        }
    }
    try writeBackground(writer, configured_theme.status_background);
    try writeForeground(writer, configured_theme.status_foreground);
    try writer.splatByteAll(' ', remaining);
    if (show_clock) {
        try writer.print("\x1b[{d};{d}H", .{ status_row, clock_start + 1 });
        try writeBackground(writer, configured_theme.status_background);
        try writeForeground(writer, configured_theme.status_clock_icon_foreground);
        try writer.writeAll(defaults.status.clock_icon);
        try writeForeground(writer, configured_theme.status_clock_foreground);
        try writer.writeAll(clock);
    }
    try writer.writeAll("\x1b[0m\x1b8");
}

fn activeTabBackground(
    command_mode: ClientCommandMode,
    configured_theme: *const theme_config.Theme,
) theme_config.Rgb {
    return switch (command_mode) {
        .tab => configured_theme.status_tab_mode_background,
        .pane => configured_theme.status_pane_mode_background,
        .search, .search_prompt => configured_theme.status_search_mode_background,
        else => configured_theme.status_active_background,
    };
}

fn writeForeground(writer: *std.Io.Writer, color: theme_config.Rgb) !void {
    try writer.print("\x1b[38;2;{d};{d};{d}m", .{ color.r, color.g, color.b });
}

fn writeBackground(writer: *std.Io.Writer, color: theme_config.Rgb) !void {
    try writer.print("\x1b[48;2;{d};{d};{d}m", .{ color.r, color.g, color.b });
}

const PopupResizeEdge = enum { left, down, up, right };
const mouse_drag_preview_interval_ns: u64 = 33 * std.time.ns_per_ms;

const MouseDrag = union(enum) {
    tiled: struct {
        handle: model.BoundaryHandle,
        pointer_offset: isize,
    },
    popup_move: struct {
        pane_id: model.PaneId,
        rect: model.Rect,
        anchor_x: usize,
        anchor_y: usize,
    },
    popup_resize: struct {
        pane_id: model.PaneId,
        rect: model.Rect,
        edge: PopupResizeEdge,
        pointer_offset: isize,
    },
};

const PendingTerminalQuery = struct {
    pane_id: model.PaneId,
    query: terminal_types.Parser.TerminalQuery,
};

const SelectionScrollDirection = enum { up, down };

const SelectionAutoScroll = struct {
    direction: SelectionScrollDirection,
    column: usize,
};

const AttachedClient = struct {
    fd: i32,
    view: ?render.ClientView = null,
    hello_received: bool = false,
    ready_sent: bool = false,
    presentation_open: bool = false,
    styled_cells: bool = false,
    multiple_panes: bool = false,
    scrollback: bool = false,
    terminal_modes: bool = false,
    tabs: bool = false,
    named_tabs: bool = false,
    automatic_split: bool = false,
    tab_edge_navigation: bool = false,
    ui_extensions: bool = false,
    ui_extensions_sent: bool = false,
    ui_extensions_v2: bool = false,
    ui_extensions_v2_sent: bool = false,
    terminal_notifications: bool = false,
    notifications: notifications.Queue = .{},
    native_clipboard: bool = false,
    chrome_cells: bool = false,
    tab_activity: bool = false,
    pane_zoom: bool = false,
    terminal_queries: bool = false,
    terminal_responses: bool = false,
    pending_terminal_query: ?PendingTerminalQuery = null,
    clipboard_bytes: [protocol.max_clipboard_bytes]u8 = undefined,
    clipboard_len: usize = 0,
    kitty_graphics: bool = false,
    graphics_revision_sent: ?u64 = null,
    graphics_revision_sending: ?u64 = null,
    graphics_next_command: usize = 0,
    graphics_stage: GraphicsStage = .begin,
    mouse_drag: ?MouseDrag = null,
    mouse_drag_needs_commit: bool = false,
    mouse_drag_last_preview_ns: ?u64 = null,
    mouse_forward_pane: ?model.PaneId = null,
    mouse_selection_pane: ?model.PaneId = null,
    selection_auto_scroll: ?SelectionAutoScroll = null,
    terminal_modes_sent: ?u16 = null,
    tab_revision_sent: ?u32 = null,
    focused_title_pane_sent: ?model.PaneId = null,
    focused_title_revision_sent: ?u64 = null,
    styles_sent: u16 = 0,
    style_epoch_sent: u64 = 0,
    chrome_refresh_row: ?usize = null,
    interest: u32 = os.EPOLL.IN | os.EPOLL.RDHUP,
    exit_queued: bool = false,

    fn beginMouseDrag(self: *AttachedClient, drag: MouseDrag) void {
        self.mouse_drag = drag;
        self.mouse_drag_needs_commit = false;
        self.mouse_drag_last_preview_ns = null;
        self.mouse_forward_pane = null;
    }

    fn clearMouseDrag(self: *AttachedClient) void {
        self.mouse_drag = null;
        self.mouse_drag_needs_commit = false;
        self.mouse_drag_last_preview_ns = null;
    }

    fn clearMouseSelection(self: *AttachedClient) void {
        self.mouse_selection_pane = null;
        self.selection_auto_scroll = null;
    }

    fn mousePreviewDueAt(self: *AttachedClient, now_ns: u64) bool {
        if (self.mouse_drag_last_preview_ns) |previous| {
            if (now_ns >= previous and now_ns - previous < mouse_drag_preview_interval_ns)
                return false;
        }
        self.mouse_drag_last_preview_ns = now_ns;
        return true;
    }

    fn mousePreviewDue(self: *AttachedClient) bool {
        const now_ns = monotonicNanoseconds() orelse return true;
        return self.mousePreviewDueAt(now_ns);
    }

    fn deinit(self: *AttachedClient) void {
        if (self.view) |*view| view.deinit();
        closeFd(self.fd);
        self.* = undefined;
    }
};

const ClientAction = enum { keep, detach, shutdown };
const FlushResult = enum { complete, blocked, closed, exit_sent };
const GraphicsStage = enum { begin, commands, end };
const RejectedClientAction = enum { keep, takeover };

/// One bounded connection waiting to receive the daemon's busy rejection.
/// Keeping it open until the peer reads the failure avoids Linux discarding
/// the queued reply when the peer's hello is still unread at close time.
const RejectedClient = struct {
    fd: i32,
    hello_received: bool = false,
    failure_sent: bool = false,
};

const PaneRuntime = struct {
    pane_id: model.PaneId,
    master: i32,
    child_pid: std.posix.pid_t,
    input: *ByteQueue,
    pty_cols: u16 = 0,
    pty_rows: u16 = 0,
    pty_xpixel: u16 = 0,
    pty_ypixel: u16 = 0,
    write_enabled: bool = false,
    pty_open: bool = true,
    child_exited: bool = false,
    child_status: u32 = 0,

    fn closeMaster(self: *PaneRuntime, epoll_fd: ?i32) void {
        if (self.master < 0) return;
        if (epoll_fd) |fd| deleteEpoll(fd, self.master);
        closeFd(self.master);
        self.master = -1;
        self.pty_open = false;
        self.write_enabled = false;
    }

    fn deinit(self: *PaneRuntime, allocator: std.mem.Allocator, epoll_fd: ?i32) void {
        self.closeMaster(epoll_fd);
        allocator.destroy(self.input);
        self.* = undefined;
    }
};

fn serverMain(
    allocator: std.mem.Allocator,
    socket_path: [:0]const u8,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: c.Termios,
    initial_size: std.posix.winsize,
    runtime_config: config_module.Config,
    ready_fd: i32,
) !u8 {
    const listener = try createListener(socket_path);
    defer closeFd(listener);
    defer unlinkPath(socket_path);

    var signal_mask = try SignalMask.block(false, true);
    defer signal_mask.restore();

    var session = model.Session.initWithScrollback(
        allocator,
        runtime_config.scrollback_lines,
        runtime_config.scrollback_bytes,
    );
    session.graphics_bytes = runtime_config.graphics_bytes;
    defer session.deinit();
    const pane_capacity = runtime_config.tab_max * model.max_panes;
    try session.panes.ensureTotalCapacity(allocator, pane_capacity);
    var compositor = try compositor_module.Compositor.init(
        allocator,
        initial_size.col,
        initial_size.row - 1,
        runtime_config.pane_frames,
    );
    defer compositor.deinit();
    const initial_content = compositor.paneContentRect(.{
        .x = 0,
        .y = 0,
        .width = initial_size.col,
        .height = initial_size.row - 1,
    });
    const initial_pane_id = try session.createPane(
        initial_content.width,
        initial_content.height,
    );
    const initial_pane_size = paneWinsize(
        initial_size,
        initial_content.width,
        initial_content.height,
    );
    session.pane(initial_pane_id).?.setCellSizePixels(
        cellPixelWidth(initial_pane_size),
        cellPixelHeight(initial_pane_size),
    );
    session.initActiveTab(initial_pane_id);
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer {
        for (runtimes.items) |*runtime| runtime.deinit(allocator, null);
        runtimes.deinit(allocator);
    }
    try runtimes.ensureTotalCapacity(allocator, pane_capacity);
    try runtimes.append(allocator, try spawnPaneRuntime(
        allocator,
        initial_pane_id,
        shell,
        environment,
        &original_termios,
        initial_pane_size,
        &signal_mask,
    ));

    const signal_fd = try signal_mask.source();
    defer closeFd(signal_fd);
    const epoll_fd = try createEpoll();
    defer closeFd(epoll_fd);
    const selection_scroll_fd = try createSelectionScrollTimer();
    defer closeFd(selection_scroll_fd);
    try addEpoll(epoll_fd, listener, os.EPOLL.IN);
    try addEpoll(epoll_fd, signal_fd, os.EPOLL.IN);
    try addEpoll(epoll_fd, selection_scroll_fd, os.EPOLL.IN);
    try addEpoll(epoll_fd, runtimes.items[0].master, os.EPOLL.IN | os.EPOLL.RDHUP);

    var client: ?AttachedClient = null;
    defer dropClient(epoll_fd, &client);
    var rejected_client: ?RejectedClient = null;
    defer dropRejectedClient(epoll_fd, &rejected_client);
    var shutdown = false;
    var session_exited = false;
    var session_status: u32 = 0;
    var current_size = initial_size;
    var selection_scroll_timer_armed = false;
    var presentation_deadline: ?u64 = null;
    var output_batch: OutputBatch = .{};

    try writeAll(ready_fd, &.{1});
    closeFd(ready_fd);

    var events: [12]os.epoll_event = undefined;
    server_loop: while (!shutdown) {
        if (session_exited and client == null) break;
        const event_count = try waitEpollUntil(epoll_fd, &events, presentation_deadline);
        var saw_child_signal = false;
        for (events[0..event_count]) |event| {
            const fd = event.data.fd;
            if (fd == listener) {
                try acceptClients(epoll_fd, listener, &client, &rejected_client);
            } else if (fd == signal_fd) {
                var terminate = false;
                try drainServerSignals(signal_fd, &saw_child_signal, &terminate);
                if (terminate) shutdown = true;
            } else if (fd == selection_scroll_fd) {
                const expirations = try drainTimerExpirations(selection_scroll_fd);
                if (client) |*attached| {
                    const steps = @min(expirations, selection_scroll_max_catchup);
                    for (0..@intCast(steps)) |_| {
                        if (!advanceMouseSelection(&session, &compositor, attached)) break;
                    }
                }
            } else if (rejected_client != null and fd == rejected_client.?.fd) {
                if (serviceRejectedClient(
                    epoll_fd,
                    &rejected_client,
                    event.events,
                ) == .takeover) {
                    const takeover_fd = rejected_client.?.fd;
                    rejected_client = null;
                    if (client) |*attached|
                        _ = sendMessage(attached.fd, .taken_over, "") catch {};
                    dropClient(epoll_fd, &client);
                    client = .{ .fd = takeover_fd };
                }
            } else if (client != null and fd == client.?.fd) {
                const action = try drainClientMessages(
                    allocator,
                    epoll_fd,
                    &session,
                    &compositor,
                    &runtimes,
                    &client.?,
                    &current_size,
                    shell,
                    environment,
                    &original_termios,
                    &signal_mask,
                    runtime_config.wheel_scroll_lines,
                    runtime_config.popup_max,
                    runtime_config.tab_max,
                );
                if (action == .detach or
                    (event.events & (os.EPOLL.HUP | os.EPOLL.ERR | os.EPOLL.RDHUP)) != 0)
                {
                    dropClient(epoll_fd, &client);
                } else if (action == .shutdown) {
                    shutdown = true;
                }
            } else if (runtimeIndexByMaster(&runtimes, fd)) |runtime_index| {
                const runtime = &runtimes.items[runtime_index];
                if ((event.events & (os.EPOLL.IN | os.EPOLL.HUP | os.EPOLL.ERR)) != 0) {
                    if (session.pane(runtime.pane_id)) |pane| {
                        const drained = try drainPty(runtime.master, pane, &client);
                        if (drained.had_output) {
                            _ = session.markPaneActivity(runtime.pane_id);
                            output_batch.note(monotonicNanoseconds() orelse 0);
                        }
                        if (drained.closed) runtime.closeMaster(epoll_fd);
                    }
                }
            }
        }

        if (saw_child_signal) try reapRuntimeChildren(&runtimes);
        for (runtimes.items) |*runtime| {
            if (runtime.master < 0) continue;
            const pane = session.pane(runtime.pane_id) orelse continue;
            try servicePtyInput(runtime.master, pane, runtime.input);
            const wants_write = runtime.input.len != 0 or
                pane.parser.pendingResponse().len != 0;
            if (wants_write != runtime.write_enabled) {
                try modifyEpoll(
                    epoll_fd,
                    runtime.master,
                    os.EPOLL.IN | os.EPOLL.RDHUP |
                        (if (wants_write) @as(u32, os.EPOLL.OUT) else 0),
                );
                runtime.write_enabled = wants_write;
            }
            if (runtime.child_exited) {
                const drained = try drainPty(runtime.master, pane, &client);
                if (drained.had_output) {
                    _ = session.markPaneActivity(runtime.pane_id);
                    output_batch.note(monotonicNanoseconds() orelse 0);
                }
                if (drained.closed) runtime.closeMaster(epoll_fd);
            }
        }

        var runtime_index: usize = 0;
        while (runtime_index < runtimes.items.len) {
            const runtime = &runtimes.items[runtime_index];
            if (!runtime.child_exited or runtime.pty_open) {
                runtime_index += 1;
                continue;
            }
            if (runtimes.items.len == 1 or
                isOnlyTiledPaneOfLastTab(&session, runtime.pane_id))
            {
                session_exited = true;
                session_status = runtime.child_status;
                break;
            }
            const pane_id = runtime.pane_id;
            var removed = runtimes.orderedRemove(runtime_index);
            removed.deinit(allocator, epoll_fd);
            removePaneFromTabLayouts(&session, pane_id);
            _ = session.removePane(pane_id);
            try applyPaneLayout(
                &session,
                session.activeLayout(),
                &compositor,
                &runtimes,
                current_size,
            );
            if (client) |*attached| attached.styles_sent = 0;
        }

        const selection_scroll_wanted = if (client) |*attached|
            attached.mouse_selection_pane != null and attached.selection_auto_scroll != null
        else
            false;
        try syncSelectionScrollTimer(
            selection_scroll_fd,
            &selection_scroll_timer_armed,
            selection_scroll_wanted,
        );

        const presentation_now = monotonicNanoseconds() orelse 0;
        presentation_deadline = synchronizedPresentationDeadline(
            &session,
            &compositor,
            presentation_now,
        );
        if (output_batch.pending(presentation_now)) |end|
            presentation_deadline = if (presentation_deadline) |previous| @min(previous, end) else end;
        const presentation_held = presentation_deadline != null and !session_exited;
        if (!presentation_held) compositor.compose(&session, session.activeLayout());

        if (client) |*attached| {
            const terminal_modes = if (session.focusedPane()) |pane_id|
                if (session.pane(pane_id)) |pane| pane.modeFlags() else 0
            else
                0;
            const transport_flush = try platform.flushSocket(attached.fd);
            const flush: FlushResult = if (transport_flush == .closed) .closed else if (transport_flush == .blocked) .blocked else if (presentation_held) .complete else try flushClient(
                attached,
                &compositor,
                terminal_modes,
                &session,
                session_exited,
                session_status,
            );
            if (flush == .closed or flush == .exit_sent) {
                dropClient(epoll_fd, &client);
                if (flush == .exit_sent) break :server_loop;
            } else {
                const wants_write = platform.socketPending(attached.fd) or (!presentation_held and (flush == .blocked or clientNeedsWrite(
                    attached,
                    &compositor.screen,
                    compositor.styleEpoch(),
                    terminal_modes,
                    &session,
                    graphicsCompositionRevision(&session, &compositor),
                    session_exited,
                )));
                const can_read = focusedInputAvailable(&runtimes, &session) >= protocol.max_input;
                const interest: u32 = os.EPOLL.RDHUP |
                    (if (can_read) @as(u32, os.EPOLL.IN) else 0) |
                    (if (wants_write) @as(u32, os.EPOLL.OUT) else 0);
                if (interest != attached.interest) {
                    try modifyEpoll(epoll_fd, attached.fd, interest);
                    attached.interest = interest;
                }
            }
        }
    }
    return if (session_exited) childExitCode(session_status) else 0;
}

fn spawnPaneRuntime(
    allocator: std.mem.Allocator,
    pane_id: model.PaneId,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: *const c.Termios,
    size: std.posix.winsize,
    signal_mask: *SignalMask,
) !PaneRuntime {
    const input = try allocator.create(ByteQueue);
    errdefer allocator.destroy(input);
    input.* = .{};
    var child_size = size;
    var master: c_int = -1;
    const child_pid = forkpty(&master, null, original_termios, &child_size);
    if (child_pid < 0) return std.posix.unexpectedErrno(std.posix.errno(-1));
    if (child_pid == 0) {
        signal_mask.restore();
        const argv = [_:null]?[*:0]const u8{shell.ptr};
        _ = std.c.execve(shell.ptr, &argv, environment);
        std.c._exit(127);
    }
    errdefer {
        closeFd(master);
        std.posix.kill(child_pid, .HUP) catch {};
    }
    try setNonBlocking(master);
    return .{
        .pane_id = pane_id,
        .master = master,
        .child_pid = child_pid,
        .input = input,
        .pty_cols = size.col,
        .pty_rows = size.row,
        .pty_xpixel = size.xpixel,
        .pty_ypixel = size.ypixel,
    };
}

fn runtimeIndexByMaster(runtimes: *const std.ArrayList(PaneRuntime), master: i32) ?usize {
    for (runtimes.items, 0..) |runtime, index| {
        if (runtime.master == master) return index;
    }
    return null;
}

fn runtimeIndexByPane(
    runtimes: *const std.ArrayList(PaneRuntime),
    pane_id: model.PaneId,
) ?usize {
    for (runtimes.items, 0..) |runtime, index| {
        if (runtime.pane_id == pane_id) return index;
    }
    return null;
}

fn focusedInputAvailable(
    runtimes: *const std.ArrayList(PaneRuntime),
    session: *const model.Session,
) usize {
    const pane_id = session.focusedPane() orelse return 0;
    const index = runtimeIndexByPane(runtimes, pane_id) orelse return 0;
    return runtimes.items[index].input.available();
}

fn isOnlyTiledPaneOfLastTab(
    session: *const model.Session,
    pane_id: model.PaneId,
) bool {
    if (session.tabsLen() != 1) return false;
    const layout = &session.tabs[0].layout;
    return layout.pane_count == 1 and layout.focused() == pane_id;
}

fn removePaneFromTabLayouts(
    session: *model.Session,
    pane_id: model.PaneId,
) void {
    if (session.removePopup(pane_id)) return;
    const tab_count = session.tabsLen();
    var tab_index: ?u8 = null;
    var candidate_tab: u8 = 0;
    while (candidate_tab < tab_count) : (candidate_tab += 1) {
        const layout = &session.tabs[candidate_tab].layout;
        var layout_panes: [model.max_panes]model.PaneId = undefined;
        const layout_count = session.collectLayoutPanes(layout, &layout_panes);
        for (layout_panes[0..layout_count]) |candidate_id| {
            if (candidate_id == pane_id) {
                tab_index = candidate_tab;
                break;
            }
        }
        if (tab_index != null) break;
    }

    const target_tab = tab_index orelse return;
    const layout = &session.tabs[target_tab].layout;
    if (layout.pane_count <= 1) {
        if (target_tab == session.activeTabIndex()) {
            session.closeActiveTab() catch {};
        } else {
            session.closeTabIndex(target_tab) catch {};
        }
        return;
    }
    layout.close(pane_id) catch {};
}

fn applyPaneLayout(
    session: *model.Session,
    layout: *const model.Layout,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    outer_size: std.posix.winsize,
) !void {
    const content_rows = outer_size.row - 1;
    try compositor.resize(outer_size.col, content_rows);
    if (session.zoomedPane()) |pane_id| {
        const zoom_frame = compositor.zoomFrame(pane_id, outer_size.col, content_rows);
        const placement = zoom_frame.placements[0];
        try applyPanePlacement(
            session,
            runtimes,
            outer_size,
            placement,
            compositor.zoomContentRect(placement.rect),
        );
        compositor.invalidateLayout();
        return;
    }
    const frame = compositor.layoutFrame(layout, outer_size.col, content_rows);
    for (frame.placementSlice()) |placement| {
        const content = compositor.paneContentRect(placement.rect);
        try applyPanePlacement(session, runtimes, outer_size, placement, content);
    }
    const popup_frame = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        outer_size.col,
        content_rows,
    );
    for (popup_frame.placementSlice()) |placement| {
        const content = compositor.popupContentRect(placement.rect);
        try applyPanePlacement(session, runtimes, outer_size, placement, content);
    }
    compositor.invalidateLayout();
}

fn applyPanePlacement(
    session: *model.Session,
    runtimes: *std.ArrayList(PaneRuntime),
    outer_size: std.posix.winsize,
    placement: model.Placement,
    content: model.Rect,
) !void {
    if (content.width == 0 or content.height == 0) return;
    const pane = session.pane(placement.pane_id) orelse return;
    if (pane.screen.cols != content.width or pane.screen.rows != content.height)
        try pane.resize(content.width, content.height);
    const size = paneWinsize(outer_size, content.width, content.height);
    pane.setCellSizePixels(cellPixelWidth(size), cellPixelHeight(size));
    if (runtimeIndexByPane(runtimes, placement.pane_id)) |index| {
        const runtime = &runtimes.items[index];
        if (runtime.master >= 0 and
            (runtime.pty_cols != size.col or runtime.pty_rows != size.row or
                runtime.pty_xpixel != size.xpixel or runtime.pty_ypixel != size.ypixel))
        {
            try setPtySize(runtime.master, &size);
            runtime.pty_cols = size.col;
            runtime.pty_rows = size.row;
            runtime.pty_xpixel = size.xpixel;
            runtime.pty_ypixel = size.ypixel;
        }
    }
}

fn resizedOuterGeometry(previous: std.posix.winsize, cols: u16, rows: u16) std.posix.winsize {
    const cell_width = if (previous.col != 0 and previous.xpixel != 0 and
        previous.xpixel % previous.col == 0) previous.xpixel / previous.col else 0;
    const cell_height = if (previous.row != 0 and previous.ypixel != 0 and
        previous.ypixel % previous.row == 0) previous.ypixel / previous.row else 0;
    const pixel_width = std.math.mul(u16, cell_width, cols) catch 0;
    const pixel_height = std.math.mul(u16, cell_height, rows) catch 0;
    return .{
        .col = cols,
        .row = rows,
        .xpixel = pixel_width,
        .ypixel = pixel_height,
    };
}

fn paneWinsize(outer: std.posix.winsize, cols: usize, rows: usize) std.posix.winsize {
    const cell_width: usize = if (outer.col != 0 and outer.xpixel != 0 and
        outer.xpixel % outer.col == 0) outer.xpixel / outer.col else 0;
    const cell_height: usize = if (outer.row != 0 and outer.ypixel != 0 and
        outer.ypixel % outer.row == 0) outer.ypixel / outer.row else 0;
    const pixel_width = std.math.mul(usize, cell_width, cols) catch 0;
    const pixel_height = std.math.mul(usize, cell_height, rows) catch 0;
    return .{
        .col = @intCast(cols),
        .row = @intCast(rows),
        .xpixel = if (pixel_width <= std.math.maxInt(u16)) @intCast(pixel_width) else 0,
        .ypixel = if (pixel_height <= std.math.maxInt(u16)) @intCast(pixel_height) else 0,
    };
}

fn cellPixelWidth(size: std.posix.winsize) u16 {
    if (size.col == 0 or size.xpixel == 0 or size.xpixel % size.col != 0) return 0;
    return size.xpixel / size.col;
}

fn cellPixelHeight(size: std.posix.winsize) u16 {
    if (size.row == 0 or size.ypixel == 0 or size.ypixel % size.row != 0) return 0;
    return size.ypixel / size.row;
}

const TabEdge = enum { previous, next };

/// Returns true only when focus crossed a tab boundary. Pane movement remains
/// the first choice, so a split layout behaves exactly like directional focus
/// until the focused pane reaches its outer horizontal edge.
fn focusDirectionWithTabEdge(
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    direction: model.Direction,
    tab_edge: ?TabEdge,
) bool {
    if (session.activePopup() != null) {
        if (session.pagePopup(direction)) compositor.invalidateLayout();
        return false;
    }
    const layout = session.activeLayout();
    const frame = compositor.layoutFrame(
        layout,
        compositor.screen.cols,
        compositor.screen.rows,
    );
    if (layout.focusDirection(&frame, direction)) return false;
    return if (tab_edge) |edge|
        switch (edge) {
            .previous => session.previousTab(),
            .next => session.nextTab(),
        }
    else
        false;
}

fn automaticSplitAxis(rect: model.Rect, minimum_span: usize) ?model.Axis {
    const can_split_vertical = rect.width >= minimum_span;
    const can_split_horizontal = rect.height >= minimum_span;
    if (!can_split_vertical and !can_split_horizontal) return null;
    if (!can_split_vertical) return .horizontal;
    if (!can_split_horizontal) return .vertical;

    // Terminal cells are normally about twice as tall as they are wide. A
    // pane therefore needs roughly two columns per row to look geometrically
    // wide enough for a side-by-side split.
    return if (rect.width / 2 >= rect.height) .vertical else .horizontal;
}

fn reapRuntimeChildren(runtimes: *std.ArrayList(PaneRuntime)) !void {
    while (true) {
        var status: u32 = 0;
        const result = os.waitpid(-1, @ptrCast(&status), os.W.NOHANG);
        switch (os.errno(result)) {
            .SUCCESS => {
                if (result == 0) return;
                const child_pid: std.posix.pid_t = @intCast(result);
                for (runtimes.items) |*runtime| {
                    if (runtime.child_pid != child_pid) continue;
                    runtime.child_exited = true;
                    runtime.child_status = status;
                    break;
                }
            },
            .INTR => continue,
            .CHILD => return,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn acceptClients(
    epoll_fd: i32,
    listener: i32,
    client: *?AttachedClient,
    rejected_client: *?RejectedClient,
) !void {
    while (true) {
        const result = os.accept4(
            listener,
            null,
            null,
            os.SOCK.CLOEXEC | os.SOCK.NONBLOCK,
        );
        switch (os.errno(result)) {
            .SUCCESS => {
                const fd: i32 = @intCast(result);
                if (client.* != null) {
                    // Bound rejected clients to one descriptor. Waiting for
                    // its hello before replying prevents close(2) from
                    // turning a useful SOCK_SEQPACKET failure into EOF.
                    if (rejected_client.* != null) {
                        closeFd(fd);
                        continue;
                    }
                    addEpoll(epoll_fd, fd, os.EPOLL.IN | os.EPOLL.RDHUP) catch |err| {
                        closeFd(fd);
                        return err;
                    };
                    rejected_client.* = .{ .fd = fd };
                    continue;
                }
                client.* = .{ .fd = fd };
                errdefer {
                    client.*.?.deinit();
                    client.* = null;
                }
                try addEpoll(epoll_fd, fd, os.EPOLL.IN | os.EPOLL.RDHUP);
            },
            .INTR => continue,
            .AGAIN => return,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn serviceRejectedClient(
    epoll_fd: i32,
    rejected_client: *?RejectedClient,
    events: u32,
) RejectedClientAction {
    const pending = if (rejected_client.*) |*value| value else return .keep;
    const transport_flush = platform.flushSocket(pending.fd) catch {
        dropRejectedClient(epoll_fd, rejected_client);
        return .keep;
    };
    if (transport_flush == .closed) {
        dropRejectedClient(epoll_fd, rejected_client);
        return .keep;
    }

    if ((events & os.EPOLL.IN) != 0) {
        var packet_buffer: [protocol.max_packet]u8 = undefined;
        const amount = receivePacket(pending.fd, &packet_buffer) catch |err| switch (err) {
            error.WouldBlock => {
                if ((events & (os.EPOLL.HUP | os.EPOLL.ERR | os.EPOLL.RDHUP)) != 0)
                    dropRejectedClient(epoll_fd, rejected_client);
                return .keep;
            },
            else => {
                dropRejectedClient(epoll_fd, rejected_client);
                return .keep;
            },
        };
        if (amount == 0) {
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        }
        const message = protocol.decode(packet_buffer[0..amount]) catch {
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        };
        if (pending.failure_sent) {
            if (message.kind == .takeover and message.payload.len == 0)
                return .takeover;
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        }
        if (message.kind == .hello) {
            pending.hello_received = true;
        } else {
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        }
    }

    if (pending.hello_received and !pending.failure_sent) {
        const result = sendMessageFlags(
            pending.fd,
            .failure,
            protocol.failure_flag_force_attach,
            "session already has an attached client",
        ) catch {
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        };
        switch (result) {
            .sent => {
                pending.failure_sent = true;
                modifyEpoll(
                    epoll_fd,
                    pending.fd,
                    os.EPOLL.IN | os.EPOLL.RDHUP |
                        (if (platform.socketPending(pending.fd)) @as(u32, os.EPOLL.OUT) else 0),
                ) catch {
                    dropRejectedClient(epoll_fd, rejected_client);
                    return .keep;
                };
            },
            .blocked => {
                modifyEpoll(
                    epoll_fd,
                    pending.fd,
                    os.EPOLL.IN | os.EPOLL.OUT | os.EPOLL.RDHUP,
                ) catch {
                    dropRejectedClient(epoll_fd, rejected_client);
                    return .keep;
                };
            },
            .closed => {
                dropRejectedClient(epoll_fd, rejected_client);
                return .keep;
            },
        }
    }

    // Once sent, retain the descriptor until the client consumes the failure
    // and closes. This is a single bounded fd and cannot affect the attached
    // client's input, rendering, or session lifetime.
    if (pending.failure_sent and !platform.socketPending(pending.fd))
        modifyEpoll(epoll_fd, pending.fd, os.EPOLL.IN | os.EPOLL.RDHUP) catch {
            dropRejectedClient(epoll_fd, rejected_client);
            return .keep;
        };
    if ((events & (os.EPOLL.HUP | os.EPOLL.ERR | os.EPOLL.RDHUP)) != 0)
        dropRejectedClient(epoll_fd, rejected_client);
    return .keep;
}

fn drainClientMessages(
    allocator: std.mem.Allocator,
    epoll_fd: i32,
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    client: *AttachedClient,
    current_size: *std.posix.winsize,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: *const c.Termios,
    signal_mask: *SignalMask,
    wheel_scroll_lines: usize,
    popup_max: usize,
    tab_max: usize,
) !ClientAction {
    var packet_buffer: [protocol.max_packet]u8 = undefined;
    while (focusedInputAvailable(runtimes, session) >= protocol.max_input) {
        const amount = receivePacket(client.fd, &packet_buffer) catch |err| switch (err) {
            error.WouldBlock => return .keep,
            else => return err,
        };
        if (amount == 0) return .detach;
        const message = try protocol.decode(packet_buffer[0..amount]);
        switch (message.kind) {
            .hello, .resize => {
                const dimensions = try protocol.dimensions(message.payload);
                if (message.kind == .resize and
                    message.flags & protocol.resize_flag_ui_extensions == 0 and
                    message.flags & protocol.resize_flag_ui_extensions_v2 != 0)
                {
                    if (!client.hello_received) return error.UnexpectedClientMessage;
                    client.ui_extensions_v2 = true;
                    client.ui_extensions_v2_sent = false;
                    client.terminal_notifications =
                        message.flags & protocol.resize_v2_flag_terminal_notifications != 0;
                    if (!client.terminal_notifications) client.notifications = .{};
                }
                if (message.kind == .resize) {
                    client.clearMouseDrag();
                    client.clearMouseSelection();
                    client.mouse_forward_pane = null;
                }
                if (message.kind == .resize and
                    message.flags & protocol.resize_flag_ui_extensions != 0)
                {
                    client.ui_extensions = true;
                    client.ui_extensions_sent = false;
                    client.kitty_graphics =
                        message.flags & protocol.resize_flag_kitty_graphics != 0;
                    client.native_clipboard =
                        message.flags & protocol.resize_flag_native_clipboard != 0;
                    client.chrome_cells =
                        message.flags & protocol.resize_flag_chrome_cells != 0;
                    client.tab_activity =
                        message.flags & protocol.resize_flag_tab_activity != 0;
                    client.pane_zoom =
                        message.flags & protocol.resize_flag_pane_zoom != 0;
                    client.terminal_queries =
                        message.flags & protocol.resize_flag_terminal_queries != 0;
                    client.terminal_responses = client.terminal_queries and
                        message.flags & protocol.resize_flag_terminal_responses != 0;
                    client.graphics_revision_sent = null;
                    client.graphics_revision_sending = null;
                    client.graphics_next_command = 0;
                    client.graphics_stage = .begin;
                    session.kitty_graphics_supported = client.kitty_graphics;
                    for (session.panes.items) |*pane|
                        pane.setKittyGraphicsSupported(client.kitty_graphics);
                }
                if (message.kind == .hello) {
                    client.ui_extensions_v2 = false;
                    client.ui_extensions_v2_sent = false;
                    client.terminal_notifications = false;
                    client.notifications = .{};
                    // Search mode is attachment-local. A client that vanished
                    // cannot leave stale highlights in the persistent session.
                    for (session.panes.items) |*pane| {
                        _ = pane.clearSearch();
                        _ = pane.clearSelection();
                    }
                    client.styled_cells =
                        message.flags & protocol.capability_styled_cells != 0;
                    client.multiple_panes = client.styled_cells and
                        message.flags & protocol.capability_multiple_panes != 0;
                    client.scrollback =
                        message.flags & protocol.capability_scrollback != 0;
                    client.terminal_modes =
                        message.flags & protocol.capability_terminal_modes != 0;
                    client.tabs = message.flags & protocol.capability_tabs != 0;
                    client.named_tabs = message.flags & protocol.capability_named_tabs != 0;
                    client.automatic_split =
                        message.flags & protocol.capability_automatic_split != 0;
                    client.tab_edge_navigation =
                        message.flags & protocol.capability_tab_edge_navigation != 0;
                    client.terminal_modes_sent = null;
                    client.tab_revision_sent = null;
                    client.focused_title_pane_sent = null;
                    client.focused_title_revision_sent = null;
                    client.styles_sent = 0;
                    for (session.panes.items) |*pane| _ = pane.returnToLive();
                    compositor.invalidateLayout();
                }
                current_size.* = resizedOuterGeometry(current_size.*, dimensions.cols, dimensions.rows);
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    current_size.*,
                );
                client.styles_sent = 0;
                if (client.view) |*view| {
                    try view.resize(compositor.screen.rows);
                } else {
                    client.view = try render.ClientView.init(allocator, compositor.screen.rows);
                }
                // The resized/full view supersedes any partial frame-only
                // repaint that was pending for the previous geometry.
                client.chrome_refresh_row = null;
                client.hello_received = true;
                client.ready_sent = false;
            },
            .terminal_geometry => {
                if (!client.hello_received or !client.kitty_graphics)
                    return error.InvalidTerminalGeometryMessage;
                const geometry = try protocol.terminalGeometry(message.payload);
                current_size.* = .{
                    .col = geometry.cols,
                    .row = geometry.rows,
                    .xpixel = geometry.pixel_width,
                    .ypixel = geometry.pixel_height,
                };
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    current_size.*,
                );
            },
            .input => {
                if (!client.hello_received or message.payload.len > protocol.max_input)
                    return error.InvalidInputMessage;
                const pane_id = session.focusedPane() orelse
                    return error.InvalidInputMessage;
                const runtime_index = runtimeIndexByPane(runtimes, pane_id) orelse
                    return error.InvalidInputMessage;
                if (session.pane(pane_id)) |pane| _ = pane.returnToLive();
                if (runtimes.items[runtime_index].input.append(message.payload) !=
                    message.payload.len)
                    return error.InputQueueOverflow;
            },
            .terminal_response => {
                if (!client.hello_received or !client.terminal_responses)
                    return error.InvalidTerminalResponseMessage;
                try deliverTerminalResponse(client, runtimes, message.payload);
            },
            .command => {
                if (!client.hello_received) continue;
                const command_message = try protocol.commandMessage(message.payload);
                const scroll_command = switch (command_message.kind) {
                    .scroll_up,
                    .scroll_down,
                    .scroll_line_up,
                    .scroll_line_down,
                    .scroll_page_up,
                    .scroll_page_down,
                    .search_scrollback,
                    .search_previous,
                    .search_next,
                    .scroll_to_live,
                    => true,
                    else => false,
                };
                const tab_argument_command = command_message.kind == .select_tab or
                    command_message.kind == .rename_tab;
                const automatic_split_command = command_message.kind == .split_automatic;
                const pane_zoom_command = command_message.kind == .toggle_pane_zoom;
                const pane_swap_command = command_message.kind == .swap_pane_left or
                    command_message.kind == .swap_pane_right;
                const tab_edge_command = command_message.kind == .focus_left_or_previous_tab or
                    command_message.kind == .focus_right_or_next_tab or
                    command_message.kind == .new_popup;
                const ui_extension_command = command_message.kind == .enter_tab_mode or
                    command_message.kind == .leave_tab_mode or switch (command_message.kind) {
                    .resize_increase_left,
                    .resize_increase_down,
                    .resize_increase_up,
                    .resize_increase_right,
                    .resize_decrease_left,
                    .resize_decrease_down,
                    .resize_decrease_up,
                    .resize_decrease_right,
                    .resize_increase,
                    .resize_decrease,
                    .mouse_event,
                    .scroll_line_up,
                    .scroll_line_down,
                    .scroll_page_up,
                    .scroll_page_down,
                    .search_scrollback,
                    .search_previous,
                    .search_next,
                    .scroll_to_live,
                    => true,
                    else => false,
                };
                if ((scroll_command and !client.scrollback) or
                    (!scroll_command and !client.multiple_panes) or
                    (tab_argument_command and !client.named_tabs) or
                    (automatic_split_command and !client.automatic_split) or
                    (pane_zoom_command and !client.pane_zoom) or
                    (pane_swap_command and !client.chrome_cells) or
                    (tab_edge_command and !client.tab_edge_navigation) or
                    (ui_extension_command and !client.ui_extensions)) continue;
                executePaneCommand(
                    allocator,
                    epoll_fd,
                    session,
                    compositor,
                    runtimes,
                    client,
                    current_size.*,
                    command_message.kind,
                    command_message.argument,
                    shell,
                    environment,
                    original_termios,
                    signal_mask,
                    wheel_scroll_lines,
                    popup_max,
                    tab_max,
                ) catch {};
            },
            .detach => return .detach,
            .shutdown => return .shutdown,
            else => return error.UnexpectedClientMessage,
        }
    }
    return .keep;
}

fn leavePaneZoomForNavigation(
    session: *model.Session,
    command_value: protocol.Command,
) bool {
    const pane_navigation = switch (command_value) {
        .focus_left,
        .focus_down,
        .focus_up,
        .focus_right,
        .focus_left_or_previous_tab,
        .focus_right_or_next_tab,
        .focus_next,
        .swap_pane_left,
        .swap_pane_right,
        => true,
        else => false,
    };
    return pane_navigation and session.clearPaneZoom();
}

fn deliverTerminalResponse(
    client: *AttachedClient,
    runtimes: *std.ArrayList(PaneRuntime),
    response: []const u8,
) !void {
    const pending = client.pending_terminal_query orelse
        return error.UnexpectedTerminalResponse;
    const actual = try protocol.terminalColorResponse(response);
    const expected: protocol.TerminalColorQuery = switch (pending.query) {
        .default_foreground => .default_foreground,
        .default_background => .default_background,
    };
    if (actual != expected) return error.UnexpectedTerminalResponse;

    // The query has a single response. Clear it even if its pane exited or
    // its bounded PTY queue filled while the outer terminal was replying.
    client.pending_terminal_query = null;
    const runtime_index = runtimeIndexByPane(runtimes, pending.pane_id) orelse return;
    const queue = runtimes.items[runtime_index].input;
    if (queue.available() < response.len) return;
    std.debug.assert(queue.append(response) == response.len);
}

fn executePaneCommand(
    allocator: std.mem.Allocator,
    epoll_fd: i32,
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    client: *AttachedClient,
    outer_size: std.posix.winsize,
    command_value: protocol.Command,
    command_argument: []const u8,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: *const c.Termios,
    signal_mask: *SignalMask,
    wheel_scroll_lines: usize,
    popup_max: usize,
    tab_max: usize,
) !void {
    const mouse_command = command_value == .mouse_event;
    const left_zoom = leavePaneZoomForNavigation(session, command_value);
    const refreshes_client_chrome = command_value == .enter_tab_mode or
        command_value == .leave_tab_mode;
    const invalidates_layout = paneCommandInvalidatesLayout(command_value);
    if (!mouse_command and client.mouse_drag != null) {
        const needs_commit = client.mouse_drag_needs_commit;
        client.clearMouseDrag();
        client.mouse_forward_pane = null;
        if (needs_commit)
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
    }
    // Genuine layout changes reset and re-intern the compositor's style
    // table. Resend it before any rows that contain the new assignments.
    if (invalidates_layout)
        client.styles_sent = 0;

    // Mode colors and frame icons are attachment-local. Their protocol
    // commands only ask the daemon to present the retained rows again; do not
    // rebuild the compositor or recycle its style IDs for a cosmetic change.
    if (refreshes_client_chrome) {
        if (client.chrome_cells) client.chrome_refresh_row = 0;
    }

    switch (command_value) {
        .enter_tab_mode, .leave_tab_mode => {},
        .toggle_pane_zoom => {
            if (!session.togglePaneZoom()) return;
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
        },
        .new_tab => {
            if (session.tabsLen() >= tab_max) return;
            const new_pane = try session.createPane(1, 1);
            var runtime = try spawnPaneRuntime(
                allocator,
                new_pane,
                shell,
                environment,
                original_termios,
                paneWinsize(outer_size, 1, 1),
                signal_mask,
            );
            var tab_created = false;
            var runtime_added = false;
            var epoll_added = false;
            errdefer {
                if (runtime_added) {
                    if (runtimeIndexByPane(runtimes, new_pane)) |index| {
                        var removed = runtimes.orderedRemove(index);
                        removed.deinit(allocator, epoll_fd);
                    }
                } else {
                    if (epoll_added) deleteEpoll(epoll_fd, runtime.master);
                    runtime.deinit(allocator, null);
                }
                if (tab_created) {
                    session.closeActiveTab() catch {};
                } else {
                    _ = session.removePane(new_pane);
                }
            }

            try session.addTab(new_pane);
            tab_created = true;
            try addEpoll(epoll_fd, runtime.master, os.EPOLL.IN | os.EPOLL.RDHUP);
            epoll_added = true;
            try runtimes.append(allocator, runtime);
            runtime_added = true;
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
        },
        .next_tab => {
            _ = session.nextTab();
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
        },
        .previous_tab => {
            _ = session.previousTab();
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
        },
        .select_tab => {
            if (!session.activateTab(command_argument[0])) return;
            try applyPaneLayout(
                session,
                session.activeLayout(),
                compositor,
                runtimes,
                outer_size,
            );
        },
        .rename_tab => try session.renameActiveTab(command_argument),
        .close_tab => {
            if (session.tabsLen() <= 1) return;
            var panes: [model.max_panes]model.PaneId = undefined;
            const count = session.collectTabPanes(session.activeTabIndex(), &panes);
            for (panes[0..count]) |pane_id| {
                if (runtimeIndexByPane(runtimes, pane_id)) |runtime_index| {
                    var runtime = runtimes.orderedRemove(runtime_index);
                    std.posix.kill(runtime.child_pid, .HUP) catch {};
                    runtime.deinit(allocator, epoll_fd);
                }
                _ = session.removePane(pane_id);
            }
            try session.closeActiveTab();
            if (session.tabsLen() > 0)
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    outer_size,
                );
        },
        .new_popup => {
            if (session.togglePopupLayer()) {
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    outer_size,
                );
                return;
            }
            try createPopup(
                allocator,
                epoll_fd,
                session,
                compositor,
                runtimes,
                outer_size,
                shell,
                environment,
                original_termios,
                signal_mask,
                popup_max,
            );
        },
        .split_vertical, .split_horizontal, .split_automatic => {
            if (session.activePopup() != null) {
                if (command_value == .split_automatic)
                    try createPopup(
                        allocator,
                        epoll_fd,
                        session,
                        compositor,
                        runtimes,
                        outer_size,
                        shell,
                        environment,
                        original_termios,
                        signal_mask,
                        popup_max,
                    );
                return;
            }
            if (session.activeTabPaneCount() >= model.max_panes) return;
            const layout = session.activeLayout();
            const frame = compositor.layoutFrame(
                layout,
                compositor.screen.cols,
                compositor.screen.rows,
            );
            const focused = layout.focused() orelse return;
            const focused_placement = frame.placement(focused) orelse return;
            const axis: model.Axis = switch (command_value) {
                .split_vertical => .vertical,
                .split_horizontal => .horizontal,
                .split_automatic => automaticSplitAxis(
                    focused_placement.rect,
                    compositor.minimumSplitSpan(),
                ) orelse return,
                else => unreachable,
            };
            if (!layout.canSplit(&frame, axis, compositor.minimumSplitSpan())) return;
            _ = session.clearPaneZoom();
            const new_pane = try session.createPane(1, 1);
            var layout_added = false;
            var epoll_added = false;
            var runtime_added = false;
            var runtime: ?PaneRuntime = null;
            errdefer {
                if (runtime_added) {
                    if (runtimeIndexByPane(runtimes, new_pane)) |index| {
                        var removed = runtimes.orderedRemove(index);
                        removed.deinit(allocator, epoll_fd);
                    }
                } else {
                    if (epoll_added) {
                        if (runtime) |value| deleteEpoll(epoll_fd, value.master);
                    }
                    if (runtime) |*value| value.deinit(allocator, null);
                }
                if (layout_added) layout.close(new_pane) catch {};
                _ = session.removePane(new_pane);
            }
            try layout.split(focused, new_pane, axis);
            layout_added = true;
            try applyPaneLayout(session, layout, compositor, runtimes, outer_size);
            const pane = session.pane(new_pane).?;
            runtime = try spawnPaneRuntime(
                allocator,
                new_pane,
                shell,
                environment,
                original_termios,
                paneWinsize(outer_size, pane.screen.cols, pane.screen.rows),
                signal_mask,
            );
            try addEpoll(epoll_fd, runtime.?.master, os.EPOLL.IN | os.EPOLL.RDHUP);
            epoll_added = true;
            try runtimes.append(allocator, runtime.?);
            runtime_added = true;
        },
        .resize_increase_left,
        .resize_increase_down,
        .resize_increase_up,
        .resize_increase_right,
        .resize_decrease_left,
        .resize_decrease_down,
        .resize_decrease_up,
        .resize_decrease_right,
        .resize_increase,
        .resize_decrease,
        => {
            if (session.activePopup() != null) return;
            const layout = session.activeLayout();
            const amount: model.ResizeAmount = switch (command_value) {
                .resize_increase_left,
                .resize_increase_down,
                .resize_increase_up,
                .resize_increase_right,
                .resize_increase,
                => .increase,
                .resize_decrease_left,
                .resize_decrease_down,
                .resize_decrease_up,
                .resize_decrease_right,
                .resize_decrease,
                => .decrease,
                else => unreachable,
            };
            const changed = switch (command_value) {
                .resize_increase_left, .resize_decrease_left => layout.resizeDirection(
                    compositor.screen.cols,
                    compositor.screen.rows,
                    compositor.layoutGap(),
                    compositor.minimumPaneSpan(),
                    amount,
                    .left,
                ),
                .resize_increase_down, .resize_decrease_down => layout.resizeDirection(
                    compositor.screen.cols,
                    compositor.screen.rows,
                    compositor.layoutGap(),
                    compositor.minimumPaneSpan(),
                    amount,
                    .down,
                ),
                .resize_increase_up, .resize_decrease_up => layout.resizeDirection(
                    compositor.screen.cols,
                    compositor.screen.rows,
                    compositor.layoutGap(),
                    compositor.minimumPaneSpan(),
                    amount,
                    .up,
                ),
                .resize_increase_right, .resize_decrease_right => layout.resizeDirection(
                    compositor.screen.cols,
                    compositor.screen.rows,
                    compositor.layoutGap(),
                    compositor.minimumPaneSpan(),
                    amount,
                    .right,
                ),
                .resize_increase, .resize_decrease => layout.resizeFocused(
                    compositor.screen.cols,
                    compositor.screen.rows,
                    compositor.layoutGap(),
                    compositor.minimumPaneSpan(),
                    amount,
                ),
                else => unreachable,
            };
            if (changed)
                try applyPaneLayout(session, layout, compositor, runtimes, outer_size);
        },
        .focus_left,
        .focus_down,
        .focus_up,
        .focus_right,
        .focus_left_or_previous_tab,
        .focus_right_or_next_tab,
        => {
            const direction: model.Direction = switch (command_value) {
                .focus_left, .focus_left_or_previous_tab => .left,
                .focus_down => .down,
                .focus_up => .up,
                .focus_right, .focus_right_or_next_tab => .right,
                else => unreachable,
            };
            const tab_edge: ?TabEdge = switch (command_value) {
                .focus_left_or_previous_tab => .previous,
                .focus_right_or_next_tab => .next,
                else => null,
            };
            if (focusDirectionWithTabEdge(session, compositor, direction, tab_edge) or
                left_zoom)
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    outer_size,
                );
        },
        .focus_next => {
            if (session.activePopup() != null) {
                if (left_zoom)
                    try applyPaneLayout(
                        session,
                        session.activeLayout(),
                        compositor,
                        runtimes,
                        outer_size,
                    );
                return;
            }
            const layout = session.activeLayout();
            const frame = compositor.layoutFrame(
                layout,
                compositor.screen.cols,
                compositor.screen.rows,
            );
            layout.focusNext(&frame);
            if (left_zoom)
                try applyPaneLayout(session, layout, compositor, runtimes, outer_size)
            else
                compositor.invalidateLayout();
        },
        .swap_pane_left, .swap_pane_right => {
            if (session.activePopup() != null) {
                if (left_zoom)
                    try applyPaneLayout(
                        session,
                        session.activeLayout(),
                        compositor,
                        runtimes,
                        outer_size,
                    );
                return;
            }
            const layout = session.activeLayout();
            const frame = compositor.layoutFrame(
                layout,
                compositor.screen.cols,
                compositor.screen.rows,
            );
            const direction: model.Direction = if (command_value == .swap_pane_left)
                .left
            else
                .right;
            if (layout.swapFocused(&frame, direction) or left_zoom)
                try applyPaneLayout(session, layout, compositor, runtimes, outer_size);
        },
        .close_pane => {
            if (session.activePopup()) |pane_id| {
                const runtime_index = runtimeIndexByPane(runtimes, pane_id) orelse return;
                var runtime = runtimes.orderedRemove(runtime_index);
                std.posix.kill(runtime.child_pid, .HUP) catch {};
                runtime.deinit(allocator, epoll_fd);
                _ = session.removePopup(pane_id);
                _ = session.removePane(pane_id);
                try applyPaneLayout(
                    session,
                    session.activeLayout(),
                    compositor,
                    runtimes,
                    outer_size,
                );
                return;
            }
            const layout = session.activeLayout();
            if (layout.pane_count <= 1) return;
            const pane_id = layout.focused() orelse return;
            const runtime_index = runtimeIndexByPane(runtimes, pane_id) orelse return;
            var runtime = runtimes.orderedRemove(runtime_index);
            std.posix.kill(runtime.child_pid, .HUP) catch {};
            runtime.deinit(allocator, epoll_fd);
            layout.close(pane_id) catch {};
            _ = session.removePane(pane_id);
            try applyPaneLayout(session, layout, compositor, runtimes, outer_size);
        },
        .scroll_up, .scroll_down => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            _ = if (command_value == .scroll_up)
                pane.scrollUp(wheel_scroll_lines)
            else
                pane.scrollDown(wheel_scroll_lines);
        },
        .scroll_line_up, .scroll_line_down => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            _ = if (command_value == .scroll_line_up)
                pane.scrollUp(1)
            else
                pane.scrollDown(1);
        },
        .scroll_page_up, .scroll_page_down => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            const page_rows = @max(@as(usize, 1), pane.screen.rows -| 1);
            _ = if (command_value == .scroll_page_up)
                pane.scrollUp(page_rows)
            else
                pane.scrollDown(page_rows);
        },
        .search_scrollback => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            if (command_argument.len == 0)
                _ = pane.clearSearch()
            else
                _ = pane.searchScrollback(command_argument);
        },
        .search_previous, .search_next => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            _ = if (command_value == .search_previous)
                pane.searchPrevious()
            else
                pane.searchNext();
        },
        .scroll_to_live => {
            const pane_id = session.focusedPane() orelse return;
            const pane = session.pane(pane_id) orelse return;
            _ = pane.returnToLive();
        },
        .mouse_event => try handleMouseEvent(
            session,
            compositor,
            runtimes,
            client,
            outer_size,
            try protocol.mouseEvent(command_argument),
            wheel_scroll_lines,
        ),
    }
    if (invalidates_layout) compositor.invalidateLayout();
}

fn paneCommandInvalidatesLayout(command_value: protocol.Command) bool {
    return switch (command_value) {
        .enter_tab_mode,
        .leave_tab_mode,
        .rename_tab,
        .mouse_event,
        .scroll_up,
        .scroll_down,
        .scroll_line_up,
        .scroll_line_down,
        .scroll_page_up,
        .scroll_page_down,
        .search_scrollback,
        .search_previous,
        .search_next,
        .scroll_to_live,
        => false,
        else => true,
    };
}

const MouseTarget = struct {
    pane_id: model.PaneId,
    content: model.Rect,
    popup: bool,
};

const PopupChrome = union(enum) {
    move,
    resize: PopupResizeEdge,
};

fn handleMouseEvent(
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    client: *AttachedClient,
    outer_size: std.posix.winsize,
    event: protocol.MouseEvent,
    wheel_scroll_lines: usize,
) !void {
    const x: usize = event.column - 1;
    const y: usize = if (event.row == 0) 0 else event.row - 1;
    const outside_content = event.row == 0 or x >= compositor.screen.cols or
        y >= compositor.screen.rows;

    if (client.mouse_drag) |drag| {
        if (event.release) {
            defer client.clearMouseDrag();
            try updateMouseDrag(
                session,
                compositor,
                runtimes,
                client,
                outer_size,
                drag,
                x,
                y,
                true,
            );
            return;
        }
        if (event.button & 32 != 0 and client.mousePreviewDue())
            try updateMouseDrag(
                session,
                compositor,
                runtimes,
                client,
                outer_size,
                drag,
                x,
                y,
                false,
            );
        return;
    }

    if (client.mouse_selection_pane) |pane_id| {
        if (!event.release and event.button & 64 != 0) {
            const wheel_button = event.button & 3;
            if (wheel_button == 0 or wheel_button == 1) {
                scrollMouseSelection(
                    session,
                    compositor,
                    client,
                    pane_id,
                    x,
                    y,
                    if (wheel_button == 0) .up else .down,
                    wheel_scroll_lines,
                );
            }
            return;
        }
        if (event.button & 32 != 0 or event.release) {
            updateMouseSelection(
                session,
                compositor,
                client,
                pane_id,
                x,
                y,
                event.release,
            );
        }
        return;
    }

    if (client.mouse_forward_pane) |pane_id| {
        if (event.button & 64 == 0 and (event.button & 32 != 0 or event.release)) {
            if (mouseTargetForPane(session, compositor, pane_id)) |captured_target|
                _ = try forwardMouseToPane(
                    session,
                    runtimes,
                    captured_target,
                    event,
                    x,
                    y,
                );
            if (event.release) client.mouse_forward_pane = null;
            return;
        }
    }
    if (outside_content) return;

    const popup_frame: model.LayoutFrame = if (session.zoomedPane() != null)
        .{}
    else
        compositor.popupFrame(
            session.activePopups(),
            session.activePopupGeometries(),
            session.activePopup(),
            compositor.screen.cols,
            compositor.screen.rows,
        );
    const popup_placement = topmostPlacementAt(&popup_frame, x, y);

    const left_press = !event.release and event.button & 64 == 0 and
        event.button & 32 == 0 and event.button & 3 == 0;
    if (left_press) {
        if (popup_placement) |placement| {
            if (popupChromeAt(placement.rect, x, y)) |chrome| {
                if (session.focusPopup(placement.pane_id)) {
                    compositor.invalidateLayout();
                    client.styles_sent = 0;
                }
                client.beginMouseDrag(switch (chrome) {
                    .move => .{ .popup_move = .{
                        .pane_id = placement.pane_id,
                        .rect = placement.rect,
                        .anchor_x = x - placement.rect.x,
                        .anchor_y = y - placement.rect.y,
                    } },
                    .resize => |edge| .{ .popup_resize = .{
                        .pane_id = placement.pane_id,
                        .rect = placement.rect,
                        .edge = edge,
                        .pointer_offset = popupEdgeCoordinate(placement.rect, edge) -
                            @as(isize, @intCast(if (edge == .left or edge == .right) x else y)),
                    } },
                });
                return;
            }
        } else if (session.zoomedPane() == null and session.activePopup() == null) {
            if (session.activeLayout().hitBoundary(
                compositor.screen.cols,
                compositor.screen.rows,
                compositor.layoutGap(),
                x,
                y,
            )) |hit| {
                const pointer = if (hit.handle.axis == .vertical) x else y;
                client.beginMouseDrag(.{ .tiled = .{
                    .handle = hit.handle,
                    .pointer_offset = @as(isize, @intCast(hit.boundary)) -
                        @as(isize, @intCast(pointer)),
                } });
                return;
            }
        }
    }

    const target = mouseTargetAt(
        session,
        compositor,
        popup_placement,
        x,
        y,
    );
    if (target) |value| {
        if (left_press) {
            const focus_changed = if (value.popup)
                session.focusPopup(value.pane_id)
            else
                session.activeLayout().focusPane(value.pane_id);
            if (focus_changed) {
                compositor.invalidateLayout();
                client.styles_sent = 0;
            }
        }
        if (try forwardMouseToPane(session, runtimes, value, event, x, y)) {
            if (!event.release and event.button & 64 == 0 and event.button & 32 == 0)
                client.mouse_forward_pane = value.pane_id;
            if (event.release) client.mouse_forward_pane = null;
            return;
        }
        if (left_press and client.native_clipboard) {
            beginMouseSelection(session, client, value, x, y);
            return;
        }
    }

    if (event.button & 64 != 0 and !event.release) {
        const pane_id = if (target) |value| value.pane_id else session.focusedPane() orelse return;
        const pane = session.pane(pane_id) orelse return;
        const direction_up = event.button & 3 == 0;
        if (event.button & 3 != 0 and event.button & 3 != 1) return;
        if (pane.modeFlags() & terminal_types.modes.alternate_screen != 0) {
            const application = pane.modeFlags() &
                terminal_types.modes.application_cursor_keys != 0;
            const sequence = if (application)
                (if (direction_up) "\x1bOA" else "\x1bOB")
            else if (direction_up)
                "\x1b[A"
            else
                "\x1b[B";
            const runtime_index = runtimeIndexByPane(runtimes, pane_id) orelse return;
            for (0..3) |_| _ = runtimes.items[runtime_index].input.append(sequence);
        } else {
            _ = if (direction_up)
                pane.scrollUp(wheel_scroll_lines)
            else
                pane.scrollDown(wheel_scroll_lines);
        }
    }
}

fn beginMouseSelection(
    session: *model.Session,
    client: *AttachedClient,
    target: MouseTarget,
    x: usize,
    y: usize,
) void {
    for (session.panes.items) |*pane| _ = pane.clearSelection();
    const pane = session.pane(target.pane_id) orelse return;
    const local_x = std.math.clamp(x, target.content.x, target.content.x + target.content.width - 1) -
        target.content.x;
    const local_y = std.math.clamp(y, target.content.y, target.content.y + target.content.height - 1) -
        target.content.y;
    pane.beginSelection(local_y, local_x);
    client.mouse_selection_pane = target.pane_id;
    client.selection_auto_scroll = null;
}

fn updateMouseSelection(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    client: *AttachedClient,
    pane_id: model.PaneId,
    x: usize,
    y: usize,
    finish: bool,
) void {
    const target = mouseTargetForPane(session, compositor, pane_id) orelse {
        client.clearMouseSelection();
        return;
    };
    const pane = session.pane(pane_id) orelse {
        client.clearMouseSelection();
        return;
    };
    const local_x = std.math.clamp(x, target.content.x, target.content.x + target.content.width - 1) -
        target.content.x;
    const local_y = std.math.clamp(y, target.content.y, target.content.y + target.content.height - 1) -
        target.content.y;
    _ = pane.updateSelection(local_y, local_x);
    if (!finish) {
        client.selection_auto_scroll = if (y <= target.content.y)
            .{ .direction = .up, .column = local_x }
        else if (y >= target.content.y + target.content.height - 1)
            .{ .direction = .down, .column = local_x }
        else
            null;
        return;
    }

    const copied = pane.writeSelection(&client.clipboard_bytes);
    if (copied == 0) {
        _ = pane.clearSelection();
    } else {
        client.clipboard_len = copied;
    }
    client.clearMouseSelection();
}

fn scrollMouseSelection(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    client: *AttachedClient,
    pane_id: model.PaneId,
    x: usize,
    y: usize,
    direction: SelectionScrollDirection,
    amount: usize,
) void {
    const target = mouseTargetForPane(session, compositor, pane_id) orelse {
        client.clearMouseSelection();
        return;
    };
    const pane = session.pane(pane_id) orelse {
        client.clearMouseSelection();
        return;
    };
    const local_x = std.math.clamp(x, target.content.x, target.content.x + target.content.width - 1) -
        target.content.x;
    const local_y = std.math.clamp(y, target.content.y, target.content.y + target.content.height - 1) -
        target.content.y;
    const scrolled = switch (direction) {
        .up => pane.scrollUp(amount),
        .down => pane.scrollDown(amount),
    };
    if (scrolled) _ = pane.updateSelection(local_y, local_x);
}

fn advanceMouseSelection(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    client: *AttachedClient,
) bool {
    const pane_id = client.mouse_selection_pane orelse {
        client.selection_auto_scroll = null;
        return false;
    };
    const scroll = client.selection_auto_scroll orelse return false;
    const target = mouseTargetForPane(session, compositor, pane_id) orelse {
        client.clearMouseSelection();
        return false;
    };
    const pane = session.pane(pane_id) orelse {
        client.clearMouseSelection();
        return false;
    };
    const scrolled = switch (scroll.direction) {
        .up => pane.scrollUp(1),
        .down => pane.scrollDown(1),
    };
    if (!scrolled) {
        client.selection_auto_scroll = null;
        return false;
    }

    const row = switch (scroll.direction) {
        .up => 0,
        .down => target.content.height - 1,
    };
    _ = pane.updateSelection(row, @min(scroll.column, target.content.width - 1));
    if ((scroll.direction == .up and
        pane.screen.viewOffset() == pane.screen.scrollbackLen()) or
        (scroll.direction == .down and pane.screen.viewOffset() == 0))
    {
        client.selection_auto_scroll = null;
    }
    return true;
}

fn updateMouseDrag(
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    client: *AttachedClient,
    outer_size: std.posix.winsize,
    drag: MouseDrag,
    x: usize,
    y: usize,
    commit: bool,
) !void {
    const changed = switch (drag) {
        .tiled => |value| blk: {
            if (session.activePopup() != null) break :blk false;
            const pointer = if (value.handle.axis == .vertical) x else y;
            const maximum = if (value.handle.axis == .vertical)
                compositor.screen.cols
            else
                compositor.screen.rows;
            const boundary = clampSigned(
                @as(isize, @intCast(pointer)) + value.pointer_offset,
                maximum,
            );
            break :blk session.activeLayout().moveBoundary(
                value.handle,
                compositor.screen.cols,
                compositor.screen.rows,
                compositor.layoutGap(),
                compositor.minimumPaneSpan(),
                boundary,
            );
        },
        .popup_move => |value| blk: {
            if (session.activePopup() == null) break :blk false;
            const maximum_x = compositor.screen.cols - value.rect.width;
            const maximum_y = compositor.screen.rows - value.rect.height;
            var rect = value.rect;
            rect.x = clampSigned(
                @as(isize, @intCast(x)) - @as(isize, @intCast(value.anchor_x)),
                maximum_x,
            );
            rect.y = clampSigned(
                @as(isize, @intCast(y)) - @as(isize, @intCast(value.anchor_y)),
                maximum_y,
            );
            break :blk session.setActivePopupRect(value.pane_id, rect);
        },
        .popup_resize => |value| blk: {
            if (session.activePopup() == null) break :blk false;
            const pointer = if (value.edge == .left or value.edge == .right) x else y;
            const maximum = if (value.edge == .left or value.edge == .right)
                compositor.screen.cols - 1
            else
                compositor.screen.rows - 1;
            const edge_coordinate = clampSigned(
                @as(isize, @intCast(pointer)) + value.pointer_offset,
                maximum,
            );
            const rect = resizedPopupRect(
                value.rect,
                value.edge,
                edge_coordinate,
                compositor.screen.cols,
                compositor.screen.rows,
            );
            break :blk session.setActivePopupRect(value.pane_id, rect);
        },
    };
    if (changed) {
        client.styles_sent = 0;
        if (!commit) {
            // Preview only changes frame geometry. Keeping the pane grid and
            // PTY size stable avoids sending applications a SIGWINCH for
            // every mouse cell crossed during one drag.
            client.mouse_drag_needs_commit = true;
            compositor.invalidateLayout();
            return;
        }
    }
    if (commit and (changed or client.mouse_drag_needs_commit)) {
        client.styles_sent = 0;
        try applyPaneLayout(
            session,
            session.activeLayout(),
            compositor,
            runtimes,
            outer_size,
        );
        client.mouse_drag_needs_commit = false;
    }
}

fn resizedPopupRect(
    original: model.Rect,
    edge: PopupResizeEdge,
    coordinate: usize,
    cols: usize,
    rows: usize,
) model.Rect {
    var result = original;
    const minimum_width = @min(@as(usize, 3), cols);
    const minimum_height = @min(@as(usize, 3), rows);
    switch (edge) {
        .left => {
            const right = original.x + original.width - 1;
            result.x = @min(coordinate, right + 1 - minimum_width);
            result.width = right - result.x + 1;
        },
        .right => {
            const right = std.math.clamp(
                coordinate,
                original.x + minimum_width - 1,
                cols - 1,
            );
            result.width = right - original.x + 1;
        },
        .up => {
            const bottom = original.y + original.height - 1;
            result.y = @min(coordinate, bottom + 1 - minimum_height);
            result.height = bottom - result.y + 1;
        },
        .down => {
            const bottom = std.math.clamp(
                coordinate,
                original.y + minimum_height - 1,
                rows - 1,
            );
            result.height = bottom - original.y + 1;
        },
    }
    return result;
}

fn popupEdgeCoordinate(rect: model.Rect, edge: PopupResizeEdge) isize {
    return @intCast(switch (edge) {
        .left => rect.x,
        .right => rect.x + rect.width - 1,
        .up => rect.y,
        .down => rect.y + rect.height - 1,
    });
}

fn popupChromeAt(rect: model.Rect, x: usize, y: usize) ?PopupChrome {
    if (!pointInRect(rect, x, y)) return null;
    const left = x == rect.x;
    const right = x == rect.x + rect.width - 1;
    const top = y == rect.y;
    const bottom = y == rect.y + rect.height - 1;
    if ((left or right) and (top or bottom)) return .move;
    if (left) return .{ .resize = .left };
    if (right) return .{ .resize = .right };
    if (top) return .{ .resize = .up };
    if (bottom) return .{ .resize = .down };
    return null;
}

fn topmostPlacementAt(
    frame: *const model.LayoutFrame,
    x: usize,
    y: usize,
) ?model.Placement {
    var index: usize = frame.placement_count;
    while (index != 0) {
        index -= 1;
        const placement = frame.placements[index];
        if (pointInRect(placement.rect, x, y)) return placement;
    }
    return null;
}

fn mouseTargetAt(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    popup_placement: ?model.Placement,
    x: usize,
    y: usize,
) ?MouseTarget {
    if (session.zoomedPane()) |pane_id| {
        const frame = compositor.zoomFrame(
            pane_id,
            compositor.screen.cols,
            compositor.screen.rows,
        );
        const placement = frame.placements[0];
        const content = compositor.zoomContentRect(placement.rect);
        if (pointInRect(content, x, y)) return .{
            .pane_id = pane_id,
            .content = content,
            .popup = session.activePopup() == pane_id,
        };
        return null;
    }
    if (popup_placement) |placement| {
        const content = compositor.popupContentRect(placement.rect);
        if (pointInRect(content, x, y)) return .{
            .pane_id = placement.pane_id,
            .content = content,
            .popup = true,
        };
        return null;
    }
    if (session.activePopup() != null) return null;
    const frame = compositor.layoutFrame(
        session.activeLayout(),
        compositor.screen.cols,
        compositor.screen.rows,
    );
    for (frame.placementSlice()) |placement| {
        const content = compositor.paneContentRect(placement.rect);
        if (pointInRect(content, x, y)) return .{
            .pane_id = placement.pane_id,
            .content = content,
            .popup = false,
        };
    }
    return null;
}

fn mouseTargetForPane(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    pane_id: model.PaneId,
) ?MouseTarget {
    if (session.zoomedPane()) |zoomed_pane| {
        if (pane_id != zoomed_pane) return null;
        const frame = compositor.zoomFrame(
            pane_id,
            compositor.screen.cols,
            compositor.screen.rows,
        );
        return .{
            .pane_id = pane_id,
            .content = compositor.zoomContentRect(frame.placements[0].rect),
            .popup = session.activePopup() == pane_id,
        };
    }
    const popup_frame = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        compositor.screen.cols,
        compositor.screen.rows,
    );
    if (popup_frame.placement(pane_id)) |placement| return .{
        .pane_id = pane_id,
        .content = compositor.popupContentRect(placement.rect),
        .popup = true,
    };
    const frame = compositor.layoutFrame(
        session.activeLayout(),
        compositor.screen.cols,
        compositor.screen.rows,
    );
    if (frame.placement(pane_id)) |placement| return .{
        .pane_id = pane_id,
        .content = compositor.paneContentRect(placement.rect),
        .popup = false,
    };
    return null;
}

fn forwardMouseToPane(
    session: *model.Session,
    runtimes: *std.ArrayList(PaneRuntime),
    target: MouseTarget,
    event: protocol.MouseEvent,
    x: usize,
    y: usize,
) !bool {
    const pane = session.pane(target.pane_id) orelse return false;
    const modes = pane.modeFlags();
    if (target.content.width == 0 or target.content.height == 0) return false;
    if (!terminal_types.modes.hasMouseTracking(modes)) return false;
    if (event.button & 32 != 0 and
        modes & (terminal_types.modes.mouse_button_motion |
            terminal_types.modes.mouse_any_motion) == 0) return true;
    const runtime_index = runtimeIndexByPane(runtimes, target.pane_id) orelse return false;
    const local_x = if (x <= target.content.x)
        1
    else
        @min(target.content.width, x - target.content.x + 1);
    const local_y = if (y <= target.content.y)
        1
    else
        @min(target.content.height, y - target.content.y + 1);
    var buffer: [64]u8 = undefined;
    const report = try std.fmt.bufPrint(
        &buffer,
        "\x1b[<{d};{d};{d}{c}",
        .{
            event.button,
            local_x,
            local_y,
            if (event.release) @as(u8, 'm') else @as(u8, 'M'),
        },
    );
    _ = runtimes.items[runtime_index].input.append(report);
    return true;
}

fn pointInRect(rect: model.Rect, x: usize, y: usize) bool {
    return x >= rect.x and y >= rect.y and
        x < rect.x + rect.width and y < rect.y + rect.height;
}

fn clampSigned(value: isize, maximum: usize) usize {
    if (value <= 0) return 0;
    return @min(@as(usize, @intCast(value)), maximum);
}

fn monotonicNanoseconds() ?u64 {
    var now: os.timespec = undefined;
    const result = os.clock_gettime(.MONOTONIC, &now);
    if (os.errno(result) != .SUCCESS or now.sec < 0 or now.nsec < 0) return null;
    const seconds = std.math.mul(
        u64,
        @as(u64, @intCast(now.sec)),
        std.time.ns_per_s,
    ) catch return null;
    return std.math.add(u64, seconds, @intCast(now.nsec)) catch null;
}

fn createPopup(
    allocator: std.mem.Allocator,
    epoll_fd: i32,
    session: *model.Session,
    compositor: *compositor_module.Compositor,
    runtimes: *std.ArrayList(PaneRuntime),
    outer_size: std.posix.winsize,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: *const c.Termios,
    signal_mask: *SignalMask,
    popup_max: usize,
) !void {
    if (session.activePopupCount() >= popup_max or
        session.activeTabPaneCount() >= model.max_panes or
        session.panes.items.len >= model.max_session_panes) return;
    const new_pane = try session.createPane(1, 1);
    var popup_added = false;
    var epoll_added = false;
    var runtime_added = false;
    var runtime: ?PaneRuntime = null;
    errdefer {
        if (runtime_added) {
            if (runtimeIndexByPane(runtimes, new_pane)) |index| {
                var removed = runtimes.orderedRemove(index);
                removed.deinit(allocator, epoll_fd);
            }
        } else {
            if (epoll_added) {
                if (runtime) |value| deleteEpoll(epoll_fd, value.master);
            }
            if (runtime) |*value| value.deinit(allocator, null);
        }
        if (popup_added) _ = session.removePopup(new_pane);
        _ = session.removePane(new_pane);
    }
    try session.addPopup(new_pane);
    popup_added = true;
    try applyPaneLayout(
        session,
        session.activeLayout(),
        compositor,
        runtimes,
        outer_size,
    );
    const pane = session.pane(new_pane).?;
    runtime = try spawnPaneRuntime(
        allocator,
        new_pane,
        shell,
        environment,
        original_termios,
        paneWinsize(outer_size, pane.screen.cols, pane.screen.rows),
        signal_mask,
    );
    try addEpoll(epoll_fd, runtime.?.master, os.EPOLL.IN | os.EPOLL.RDHUP);
    epoll_added = true;
    try runtimes.append(allocator, runtime.?);
    runtime_added = true;
}

const GraphicsPlacement = struct {
    pane_id: model.PaneId,
    content: model.Rect,
    occluders: [model.max_popups_per_tab]model.Rect = undefined,
    occluder_count: usize = 0,
    visible_commands: [terminal_types.graphics.max_commands_per_pane]u16 = undefined,
    command_count: usize = 0,
};

const GraphicsFrame = struct {
    placements: [model.max_panes]GraphicsPlacement = undefined,
    count: usize = 0,

    fn slice(self: *const GraphicsFrame) []const GraphicsPlacement {
        return self.placements[0..self.count];
    }

    fn cacheCommands(self: *GraphicsFrame, session: *const model.Session) void {
        for (self.placements[0..self.count]) |*placement| {
            const pane = session.paneConst(placement.pane_id) orelse continue;
            if (pane.screen.viewOffset() != 0 or placement.content.width == 0 or
                placement.content.height == 0) continue;
            var visible = false;
            for (pane.graphics.commandSlice(), 0..) |command, index| {
                if (command.first) visible = graphicsImageVisible(command, placement);
                if (!visible) continue;
                placement.visible_commands[placement.command_count] = @intCast(index);
                placement.command_count += 1;
            }
        }
    }
};

const ComposedGraphicsCommand = struct {
    first: bool,
    row: u16,
    col: u16,
    body: []const u8,
};

fn activeGraphicsFrame(
    session: *const model.Session,
    compositor: *const compositor_module.Compositor,
) GraphicsFrame {
    var result: GraphicsFrame = .{};
    if (session.zoomedPane()) |pane_id| {
        const frame = compositor.zoomFrame(
            pane_id,
            compositor.screen.cols,
            compositor.screen.rows,
        );
        result.placements[0] = .{
            .pane_id = pane_id,
            .content = compositor.zoomContentRect(frame.placements[0].rect),
        };
        result.count = 1;
        result.cacheCommands(session);
        return result;
    }
    const popup_frame = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        compositor.screen.cols,
        compositor.screen.rows,
    );
    const tiled = compositor.layoutFrame(
        session.activeLayoutConst(),
        compositor.screen.cols,
        compositor.screen.rows,
    );
    for (tiled.placementSlice()) |placement| {
        result.placements[result.count] = .{
            .pane_id = placement.pane_id,
            .content = compositor.paneContentRect(placement.rect),
        };
        const graphics_placement = &result.placements[result.count];
        for (popup_frame.placementSlice()) |popup| {
            graphics_placement.occluders[graphics_placement.occluder_count] = popup.rect;
            graphics_placement.occluder_count += 1;
        }
        result.count += 1;
    }
    for (popup_frame.placementSlice(), 0..) |placement, index| {
        result.placements[result.count] = .{
            .pane_id = placement.pane_id,
            .content = compositor.popupContentRect(placement.rect),
        };
        const graphics_placement = &result.placements[result.count];
        for (popup_frame.placementSlice()[index + 1 ..]) |popup| {
            graphics_placement.occluders[graphics_placement.occluder_count] = popup.rect;
            graphics_placement.occluder_count += 1;
        }
        result.count += 1;
    }
    result.cacheCommands(session);
    return result;
}

fn graphicsCompositionRevision(
    session: *const model.Session,
    compositor: *const compositor_module.Compositor,
) u64 {
    const frame = activeGraphicsFrame(session, compositor);
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    mixGraphicsHash(&hash, session.activeTabIndex());
    mixGraphicsHash(&hash, frame.count);
    for (frame.slice()) |placement| {
        mixGraphicsHash(&hash, placement.pane_id);
        mixGraphicsHash(&hash, placement.content.x);
        mixGraphicsHash(&hash, placement.content.y);
        mixGraphicsHash(&hash, placement.content.width);
        mixGraphicsHash(&hash, placement.content.height);
        mixGraphicsHash(&hash, placement.occluder_count);
        for (placement.occluders[0..placement.occluder_count]) |rect| {
            mixGraphicsHash(&hash, rect.x);
            mixGraphicsHash(&hash, rect.y);
            mixGraphicsHash(&hash, rect.width);
            mixGraphicsHash(&hash, rect.height);
        }
        const pane = session.paneConst(placement.pane_id) orelse continue;
        mixGraphicsHash(&hash, pane.graphics.revision);
        mixGraphicsHash(&hash, pane.graphics.commandSlice().len);
        mixGraphicsHash(&hash, pane.screen.viewOffset());
    }
    return hash;
}

fn mixGraphicsHash(hash: *u64, value: anytype) void {
    var remaining: u64 = @intCast(value);
    for (0..8) |_| {
        hash.* = (hash.* ^ @as(u8, @truncate(remaining))) *% 0x100_0000_01b3;
        remaining >>= 8;
    }
}

fn deadlineMilliseconds(end: u64, now: u64) i32 {
    if (now >= end) return 0;
    return @intCast(@min(std.math.maxInt(i32), std.math.divCeil(u64, end - now, std.time.ns_per_ms) catch unreachable));
}

/// Keep the previous composition visible while an application is between BSU
/// and ESU. PTY draining and input continue; only presentation waits. An idle
/// application missing ESU is released by the epoll deadline, without polling.
fn synchronizedPresentationDeadline(
    session: *model.Session,
    compositor: *const compositor_module.Compositor,
    now: u64,
) ?u64 {
    const frame = activeGraphicsFrame(session, compositor);
    var result: ?u64 = null;
    for (frame.slice()) |placement| {
        const pane = session.pane(placement.pane_id) orelse continue;
        if (!pane.parser.synchronized_output) {
            pane.synchronized_output_deadline = null;
            continue;
        }
        const end = pane.synchronized_output_deadline orelse
            now +| synchronized_output_timeout_ns;
        if (now >= end) {
            pane.parser.synchronized_output = false;
            pane.synchronized_output_deadline = null;
            continue;
        }
        pane.synchronized_output_deadline = end;
        result = if (result) |previous| @min(previous, end) else end;
    }
    return result;
}

fn graphicsCommandCount(session: *const model.Session, frame: *const GraphicsFrame) usize {
    _ = session;
    var result: usize = 0;
    for (frame.slice()) |placement| {
        result += placement.command_count;
    }
    return result;
}

fn graphicsCommandAt(
    session: *const model.Session,
    frame: *const GraphicsFrame,
    target: usize,
    scratch: *[terminal_types.graphics.max_control_string_bytes]u8,
) ?ComposedGraphicsCommand {
    var index = target;
    for (frame.slice()) |placement| {
        const pane = session.paneConst(placement.pane_id) orelse continue;
        if (index >= placement.command_count) {
            index -= placement.command_count;
            continue;
        }
        const command = pane.graphics.commandSlice()[placement.visible_commands[index]];
        return .{
            .first = command.first,
            .row = if (command.first) @intCast(placement.content.y + command.row) else 0,
            .col = if (command.first) @intCast(placement.content.x + command.col) else 0,
            .body = pane.graphics.replayBytes(command, scratch),
        };
    }
    return null;
}

fn graphicsImageVisible(command: terminal_types.graphics.Command, placement: *const GraphicsPlacement) bool {
    // Keep whole images outside higher popup frames. An intersecting image is
    // suppressed together with every continuation chunk; clipping compressed
    // image data is deliberately outside this retained subset.
    if (command.hidden or command.columns == 0 or command.rows == 0 or
        @as(usize, command.col) + command.columns > placement.content.width or
        @as(usize, command.row) + command.rows > placement.content.height) return false;
    const image: model.Rect = .{
        .x = placement.content.x + command.col,
        .y = placement.content.y + command.row,
        .width = command.columns,
        .height = command.rows,
    };
    for (placement.occluders[0..placement.occluder_count]) |rect| {
        if (image.x < rect.x + rect.width and rect.x < image.x + image.width and
            image.y < rect.y + rect.height and rect.y < image.y + image.height) return false;
    }
    return true;
}

fn encodeStyledRowPayload(
    payload: *[protocol.max_payload]u8,
    screen: *const terminal_types.Screen,
    row_index: usize,
) bool {
    std.mem.writeInt(u16, payload[0..2], @intCast(row_index), .little);
    std.mem.writeInt(u16, payload[2..4], @intCast(screen.cols), .little);
    var has_frame_cell = false;
    for (screen.row(row_index), 0..) |cell, column| {
        const offset = 4 + column * protocol.styled_cell_len;
        std.mem.writeInt(u32, payload[offset..][0..4], cell.codepoint, .little);
        std.mem.writeInt(u16, payload[offset + 4 ..][0..2], cell.style_id, .little);
        payload[offset + 6] = cell.width;
        payload[offset + 7] = cell.flags;
        has_frame_cell = has_frame_cell or cell.flags &
            (terminal_types.Cell.Flag.ui_active_border |
                terminal_types.Cell.Flag.ui_inactive_border) != 0;
    }
    return has_frame_cell;
}

fn encodeFocusedTitleRow(
    payload: *[protocol.max_payload]u8,
    title: []const u8,
) []const u8 {
    std.debug.assert(title.len <= terminal_types.Parser.max_title_bytes);
    std.mem.writeInt(u16, payload[0..2], protocol.focused_title_row, .little);
    var iterator = std.unicode.Utf8View.initUnchecked(title).iterator();
    var codepoint_count: usize = 0;
    while (iterator.nextCodepoint()) |codepoint| : (codepoint_count += 1) {
        const offset = 4 + codepoint_count * protocol.styled_cell_len;
        std.mem.writeInt(u32, payload[offset..][0..4], codepoint, .little);
        std.mem.writeInt(u16, payload[offset + 4 ..][0..2], 0, .little);
        payload[offset + 6] = 0;
        payload[offset + 7] = 0;
    }
    std.mem.writeInt(u16, payload[2..4], @intCast(codepoint_count), .little);
    return payload[0 .. 4 + codepoint_count * protocol.styled_cell_len];
}

fn focusedTitlePending(client: *const AttachedClient, session: *const model.Session) bool {
    if (!client.chrome_cells) return false;
    const pane_id = session.focusedPane() orelse return false;
    const pane = session.paneConst(pane_id) orelse return false;
    return client.focused_title_pane_sent != pane_id or
        client.focused_title_revision_sent != pane.terminalTitleRevision();
}

fn flushClient(
    client: *AttachedClient,
    compositor: *const compositor_module.Compositor,
    terminal_modes: u16,
    session: *model.Session,
    child_exited: bool,
    child_status: u32,
) !FlushResult {
    switch (try platform.flushSocket(client.fd)) {
        .sent => {},
        .blocked => return .blocked,
        .closed => return .closed,
    }
    if (client.exit_queued) return .exit_sent;
    const screen = &compositor.screen;
    if (!client.hello_received) return .complete;
    if (!client.ready_sent) {
        var payload: [4]u8 = undefined;
        switch (try sendMessageFlags(
            client.fd,
            .ready,
            protocol.capability_styled_cells | protocol.capability_multiple_panes |
                protocol.capability_scrollback | protocol.capability_terminal_modes |
                protocol.capability_tabs | protocol.capability_named_tabs |
                protocol.capability_automatic_split |
                protocol.capability_tab_edge_navigation,
            protocol.dimensionsPayload(
                &payload,
                @intCast(screen.cols),
                @intCast(screen.rows + 1),
            ),
        )) {
            .sent => client.ready_sent = true,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.ui_extensions and !client.ui_extensions_sent) {
        switch (try sendMessageFlags(
            client.fd,
            .ui_extensions,
            protocol.ui_extension_scrollback_search |
                protocol.ui_extension_native_clipboard |
                (if (client.pane_zoom) protocol.ui_extension_pane_zoom else 0) |
                (if (client.terminal_queries) protocol.ui_extension_terminal_queries else 0) |
                (if (client.terminal_responses)
                    protocol.ui_extension_terminal_responses
                else
                    0) |
                (if (client.chrome_cells) protocol.ui_extension_chrome_cells else 0) |
                (if (client.tab_activity) protocol.ui_extension_tab_activity else 0) |
                (if (client.kitty_graphics) protocol.ui_extension_kitty_graphics else 0),
            "",
        )) {
            .sent => client.ui_extensions_sent = true,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.ui_extensions_v2 and !client.ui_extensions_v2_sent) {
        switch (try sendMessageFlags(
            client.fd,
            .ui_extensions_v2,
            if (client.terminal_notifications) protocol.ui_extension_v2_terminal_notifications else 0,
            "",
        )) {
            .sent => client.ui_extensions_v2_sent = true,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.terminal_notifications) {
        while (client.notifications.pending()) |event| {
            switch (try sendMessageFlags(client.fd, .terminal_notification, @backingInt(event.kind), event.text)) {
                .sent => client.notifications.consume(),
                .blocked => return .blocked,
                .closed => return .closed,
            }
        }
    }

    if (!client.presentation_open and (client.scrollback or client.terminal_modes) and
        clientNeedsWrite(client, screen, compositor.styleEpoch(), terminal_modes, session, graphicsCompositionRevision(session, compositor), child_exited))
    {
        switch (try sendMessageFlags(client.fd, .cursor_visibility, protocol.cursor_visibility_flag_frame_begin, &.{0})) {
            .sent => client.presentation_open = true,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (focusedTitlePending(client, session)) {
        const pane_id = session.focusedPane().?;
        const pane = session.paneConst(pane_id).?;
        var title_payload: [protocol.max_payload]u8 = undefined;
        switch (try sendMessageFlags(
            client.fd,
            .styled_row,
            protocol.styled_row_flag_chrome_only,
            encodeFocusedTitleRow(&title_payload, pane.terminalTitle()),
        )) {
            .sent => {
                client.focused_title_pane_sent = pane_id;
                client.focused_title_revision_sent = pane.terminalTitleRevision();
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.terminal_queries and
        (!client.terminal_responses or client.pending_terminal_query == null))
    {
        while (session.focusedPane()) |pane_id| {
            const pane = session.pane(pane_id) orelse break;
            const query = pane.pendingTerminalQuery() orelse break;
            switch (try sendMessage(client.fd, .terminal_query, query.sequence())) {
                .sent => {
                    pane.consumeTerminalQuery(query);
                    if (client.terminal_responses) {
                        client.pending_terminal_query = .{
                            .pane_id = pane_id,
                            .query = query,
                        };
                        break;
                    }
                },
                .blocked => return .blocked,
                .closed => return .closed,
            }
        }
    }

    if (client.native_clipboard and client.clipboard_len != 0) {
        switch (try sendMessage(
            client.fd,
            .clipboard,
            client.clipboard_bytes[0..client.clipboard_len],
        )) {
            .sent => client.clipboard_len = 0,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.tabs and client.tab_revision_sent != session.tabRevision()) {
        var tab_state: protocol.TabState = .{
            .count = session.tabsLen(),
            .active = session.activeTabIndex(),
        };
        var tab_payload_buffer: [protocol.max_tab_state_payload]u8 = undefined;
        const tab_payload = if (client.named_tabs) payload: {
            var index: u8 = 0;
            while (index < tab_state.count) : (index += 1) {
                tab_state.setName(index, session.tabName(index));
                tab_state.setHiddenPopups(index, session.tabHasHiddenPopups(index));
                tab_state.setActivity(index, session.tabHasActivity(index));
            }
            break :payload if (client.tab_activity)
                protocol.activityTabStatePayload(&tab_payload_buffer, &tab_state)
            else if (client.ui_extensions)
                protocol.extendedTabStatePayload(&tab_payload_buffer, &tab_state)
            else
                protocol.tabStatePayload(&tab_payload_buffer, &tab_state);
        } else payload: {
            const basic = protocol.basicTabStatePayload(&tab_state);
            @memcpy(tab_payload_buffer[0..basic.len], &basic);
            break :payload tab_payload_buffer[0..basic.len];
        };
        switch (try sendMessage(client.fd, .tab_state, tab_payload)) {
            .sent => {
                client.tab_revision_sent = session.tabRevision();
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.styled_cells) {
        if (client.style_epoch_sent != compositor.styleEpoch()) {
            client.styles_sent = 0;
            client.style_epoch_sent = compositor.styleEpoch();
        }
        while (client.styles_sent < screen.styleCount()) {
            var style_payload: [protocol.style_payload_len]u8 = undefined;
            const id = client.styles_sent;
            const value = screen.style(id);
            std.mem.writeInt(u16, style_payload[0..2], id, .little);
            std.mem.writeInt(u32, style_payload[2..6], value.foreground.raw, .little);
            std.mem.writeInt(u32, style_payload[6..10], value.background.raw, .little);
            std.mem.writeInt(u16, style_payload[10..12], value.attributes, .little);
            style_payload[12] = value.underline_style;
            style_payload[13] = 0;
            switch (try sendMessage(client.fd, .style, &style_payload)) {
                .sent => client.styles_sent += 1,
                .blocked => return .blocked,
                .closed => return .closed,
            }
        }
    }

    const view = if (client.view) |*value| value else return .complete;
    var payload: [protocol.max_payload]u8 = undefined;
    for (0..screen.rows) |row_index| {
        const generation = screen.rowGeneration(row_index);
        if (view.seen_rows[row_index] == generation) continue;
        if (client.styled_cells) {
            _ = encodeStyledRowPayload(&payload, screen, row_index);
        } else {
            std.mem.writeInt(u16, payload[0..2], @intCast(row_index), .little);
            std.mem.writeInt(u16, payload[2..4], @intCast(screen.cols), .little);
            for (screen.row(row_index), 0..) |cell, column| {
                const offset = 4 + column * @sizeOf(u32);
                const codepoint = if (cell.width == 2) '?' else if (cell.width == 0)
                    ' '
                else
                    cell.codepoint;
                std.mem.writeInt(u32, payload[offset..][0..4], codepoint, .little);
            }
        }
        const cell_len: usize = if (client.styled_cells)
            protocol.styled_cell_len
        else
            @sizeOf(u32);
        const payload_len = 4 + screen.cols * cell_len;
        const kind: protocol.Kind = if (client.styled_cells) .styled_row else .row;
        switch (try sendMessage(client.fd, kind, payload[0..payload_len])) {
            .sent => {
                view.seen_rows[row_index] = generation;
                // Drawing a row moves and hides the physical terminal cursor,
                // even when the logical pane cursor did not change. Force a
                // position and visibility refresh after every repaint batch.
                view.invalidateCursor();
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    // Command-mode chrome is client-local. Repaint only cells owned by the
    // compositor (borders, titles, and frame metadata); replaying full rows
    // here needlessly rewrites application prompts and can never be required
    // to change a frame color or icon.
    while (client.chrome_refresh_row) |row_index| {
        if (row_index >= screen.rows) {
            client.chrome_refresh_row = null;
            break;
        }
        const has_frame_cell = encodeStyledRowPayload(&payload, screen, row_index);
        if (!has_frame_cell) {
            client.chrome_refresh_row = row_index + 1;
            continue;
        }
        const payload_len = 4 + screen.cols * protocol.styled_cell_len;
        switch (try sendMessageFlags(
            client.fd,
            .styled_row,
            protocol.styled_row_flag_chrome_only,
            payload[0..payload_len],
        )) {
            .sent => {
                client.chrome_refresh_row = row_index + 1;
                view.invalidateCursor();
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.kitty_graphics) {
        const graphics_frame = activeGraphicsFrame(session, compositor);
        const graphics_revision = graphicsCompositionRevision(session, compositor);
        if (client.graphics_revision_sending) |sending| {
            if (sending != graphics_revision) {
                client.graphics_revision_sending = graphics_revision;
                client.graphics_next_command = 0;
                client.graphics_stage = .begin;
            }
        } else if (client.graphics_revision_sent != graphics_revision) {
            client.graphics_revision_sending = graphics_revision;
            client.graphics_next_command = 0;
            client.graphics_stage = .begin;
        }

        while (client.graphics_revision_sending != null) switch (client.graphics_stage) {
            .begin => switch (try sendMessage(client.fd, .graphics_begin, "")) {
                .sent => client.graphics_stage = .commands,
                .blocked => return .blocked,
                .closed => return .closed,
            },
            .commands => {
                const command_count = graphicsCommandCount(session, &graphics_frame);
                if (client.graphics_next_command >= command_count) {
                    client.graphics_stage = .end;
                    continue;
                }
                var scratch: [terminal_types.graphics.max_control_string_bytes]u8 = undefined;
                const command = graphicsCommandAt(
                    session,
                    &graphics_frame,
                    client.graphics_next_command,
                    &scratch,
                ) orelse {
                    client.graphics_next_command += 1;
                    continue;
                };
                const graphics_payload = try protocol.graphicsCommandPayload(
                    &payload,
                    command.first,
                    command.row,
                    command.col,
                    command.body,
                );
                switch (try sendMessage(client.fd, .graphics_command, graphics_payload)) {
                    .sent => client.graphics_next_command += 1,
                    .blocked => return .blocked,
                    .closed => return .closed,
                }
            },
            .end => switch (try sendMessage(client.fd, .graphics_end, "")) {
                .sent => {
                    client.graphics_revision_sent = client.graphics_revision_sending;
                    client.graphics_revision_sending = null;
                    client.graphics_next_command = 0;
                    client.graphics_stage = .begin;
                    view.invalidateCursor();
                },
                .blocked => return .blocked,
                .closed => return .closed,
            },
        };
    }

    if (view.cursor_row != screen.cursor_row or view.cursor_col != screen.cursor_col) {
        var cursor: [4]u8 = undefined;
        std.mem.writeInt(u16, cursor[0..2], @intCast(screen.cursor_row), .little);
        std.mem.writeInt(u16, cursor[2..4], @intCast(screen.cursor_col), .little);
        switch (try sendMessage(client.fd, .cursor, &cursor)) {
            .sent => {
                view.cursor_row = screen.cursor_row;
                view.cursor_col = screen.cursor_col;
                // The legacy cursor-position packet also emits DECTCEM show
                // for compatibility. Always follow it with authoritative
                // visibility when that extension was negotiated.
                view.cursor_visibility_dirty = true;
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if ((client.scrollback or client.terminal_modes) and
        (view.cursor_visibility_dirty or view.cursor_visible != screen.cursor_visible))
    {
        const visibility = [_]u8{@intFromBool(screen.cursor_visible)};
        switch (try sendMessage(client.fd, .cursor_visibility, &visibility)) {
            .sent => {
                view.cursor_visible = screen.cursor_visible;
                view.cursor_visibility_dirty = false;
            },
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.terminal_modes and client.terminal_modes_sent != terminal_modes) {
        var mode_payload: [2]u8 = undefined;
        std.mem.writeInt(u16, &mode_payload, terminal_modes, .little);
        switch (try sendMessage(client.fd, .terminal_modes, &mode_payload)) {
            .sent => client.terminal_modes_sent = terminal_modes,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (client.presentation_open) {
        switch (try sendMessageFlags(client.fd, .cursor_visibility, protocol.cursor_visibility_flag_frame_end, &.{@intFromBool(screen.cursor_visible)})) {
            .sent => client.presentation_open = false,
            .blocked => return .blocked,
            .closed => return .closed,
        }
    }

    if (child_exited) {
        const exit_payload = [_]u8{childExitCode(child_status)};
        return switch (try sendMessage(client.fd, .exit, &exit_payload)) {
            .sent => blk: {
                client.exit_queued = true;
                break :blk if (platform.socketPending(client.fd)) .blocked else .exit_sent;
            },
            .blocked => .blocked,
            .closed => .closed,
        };
    }
    return if (platform.socketPending(client.fd)) .blocked else .complete;
}

fn clientNeedsWrite(
    client: *const AttachedClient,
    screen: *const terminal_types.Screen,
    style_epoch: u64,
    terminal_modes: u16,
    session: *const model.Session,
    graphics_revision: u64,
    child_exited: bool,
) bool {
    if (!client.hello_received) return false;
    if (client.presentation_open) return true;
    if (!client.ready_sent or
        (client.ui_extensions and !client.ui_extensions_sent) or child_exited) return true;
    if (client.ui_extensions_v2 and !client.ui_extensions_v2_sent) return true;
    if (client.terminal_notifications and client.notifications.len != 0) return true;
    if (client.native_clipboard and client.clipboard_len != 0) return true;
    if (client.tabs and client.tab_revision_sent != session.tabRevision())
        return true;
    if (focusedTitlePending(client, session)) return true;
    if (client.styled_cells and client.style_epoch_sent != style_epoch)
        return true;
    if (client.styled_cells and client.styles_sent < screen.styleCount()) return true;
    if (client.chrome_refresh_row != null) return true;
    if (client.kitty_graphics and
        (client.graphics_revision_sending != null or
            client.graphics_revision_sent != graphics_revision)) return true;
    const view = if (client.view) |*value| value else return false;
    for (0..screen.rows) |row_index| {
        if (view.seen_rows[row_index] != screen.rowGeneration(row_index)) return true;
    }
    return view.cursor_row != screen.cursor_row or view.cursor_col != screen.cursor_col or
        ((client.scrollback or client.terminal_modes) and
            (view.cursor_visibility_dirty or view.cursor_visible != screen.cursor_visible)) or
        (client.terminal_modes and client.terminal_modes_sent != terminal_modes);
}

fn dropClient(epoll_fd: i32, client: *?AttachedClient) void {
    if (client.*) |*attached| {
        deleteEpoll(epoll_fd, attached.fd);
        attached.deinit();
        client.* = null;
    }
}

fn dropRejectedClient(epoll_fd: i32, client: *?RejectedClient) void {
    if (client.*) |rejected| {
        deleteEpoll(epoll_fd, rejected.fd);
        closeFd(rejected.fd);
        client.* = null;
    }
}

fn servicePtyInput(master: i32, pane: *model.Pane, queue: *ByteQueue) !void {
    var response = pane.parser.pendingResponse();
    if (response.len != 0) {
        const copied = queue.append(response);
        pane.parser.consumeResponse(copied);
    }
    try flushPtyInput(master, queue);
    response = pane.parser.pendingResponse();
    if (response.len != 0 and !queue.isFull()) {
        const copied = queue.append(response);
        pane.parser.consumeResponse(copied);
        try flushPtyInput(master, queue);
    }
}

fn flushPtyInput(master: i32, queue: *ByteQueue) !void {
    while (queue.len != 0) {
        const source = queue.readSlice();
        const result = os.write(master, source.ptr, source.len);
        switch (os.errno(result)) {
            .SUCCESS => {
                if (result == 0) return;
                queue.consume(result);
            },
            .INTR => continue,
            .AGAIN, .IO => return,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

const PtyDrainResult = struct {
    closed: bool = false,
    had_output: bool = false,
};

fn collectPaneNotifications(pane: *model.Pane, client: *?AttachedClient) void {
    while (pane.parser.notifications.pending()) |event| {
        if (client.*) |*attached| {
            if (attached.terminal_notifications)
                _ = attached.notifications.push(event.kind, event.text);
        }
        // Detached output and output for an older client must not be replayed
        // as stale notifications on the next attachment.
        pane.parser.notifications.consume();
    }
}

fn drainPty(master: i32, pane: *model.Pane, client: *?AttachedClient) !PtyDrainResult {
    var bytes: [32 * 1024]u8 = undefined;
    var had_output = false;
    while (true) {
        const amount = std.posix.read(master, &bytes) catch |err| switch (err) {
            error.WouldBlock => return .{ .had_output = had_output },
            error.InputOutput => return .{ .closed = true, .had_output = had_output },
            else => return err,
        };
        if (amount == 0) return .{ .closed = true, .had_output = had_output };
        had_output = true;
        pane.feed(bytes[0..amount]);
        collectPaneNotifications(pane, client);
    }
}

fn launchServer(
    socket_path: [:0]const u8,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
    original_termios: c.Termios,
    initial_size: std.posix.winsize,
    runtime_config: config_module.Config,
    inherited_lock_fd: i32,
) !void {
    var ready_pipe: [2]i32 = undefined;
    const pipe_result = os.pipe2(&ready_pipe, .{ .CLOEXEC = true });
    switch (os.errno(pipe_result)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    errdefer {
        closeFd(ready_pipe[0]);
        closeFd(ready_pipe[1]);
    }

    const first_pid = std.c.fork();
    if (first_pid < 0) return std.posix.unexpectedErrno(std.posix.errno(-1));
    if (first_pid == 0) {
        closeFd(ready_pipe[0]);
        closeFd(inherited_lock_fd);
        _ = os.setsid();
        const second_pid = std.c.fork();
        if (second_pid < 0) {
            writeAll(ready_pipe[1], &.{0}) catch {};
            std.c._exit(1);
        }
        if (second_pid > 0) std.c._exit(0);
        redirectStandardFiles();
        const code = serverMain(
            std.heap.c_allocator,
            socket_path,
            shell,
            environment,
            original_termios,
            initial_size,
            runtime_config,
            ready_pipe[1],
        ) catch {
            writeAll(ready_pipe[1], &.{0}) catch {};
            std.c._exit(1);
        };
        std.c._exit(code);
    }

    closeFd(ready_pipe[1]);
    waitPid(first_pid);
    var ready: [1]u8 = undefined;
    const amount = try std.posix.read(ready_pipe[0], &ready);
    closeFd(ready_pipe[0]);
    if (amount != 1 or ready[0] != 1) return error.ServerStartFailed;
}

fn redirectStandardFiles() void {
    closeFd(0);
    closeFd(1);
    closeFd(2);
    const result = os.open("/dev/null", .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (os.errno(result) != .SUCCESS) return;
    const null_fd: i32 = @intCast(result);
    if (null_fd != 0) _ = std.c.dup2(null_fd, 0);
    _ = std.c.dup2(0, 1);
    _ = std.c.dup2(0, 2);
    if (null_fd > 2) closeFd(null_fd);
}

fn acquireLock(path: [:0]const u8) !i32 {
    const fd = try std.posix.openatZ(
        std.posix.AT.FDCWD,
        path.ptr,
        .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true },
        0o600,
    );
    while (true) {
        const result = os.flock(fd, std.posix.LOCK.EX);
        switch (os.errno(result)) {
            .SUCCESS => return fd,
            .INTR => continue,
            else => |err| {
                closeFd(fd);
                return std.posix.unexpectedErrno(err);
            },
        }
    }
}

fn ensureDirectory(path: [:0]const u8) !void {
    const result = os.mkdir(path.ptr, 0o700);
    switch (os.errno(result)) {
        .SUCCESS, .EXIST => {},
        .ROFS, .ACCES, .PERM => return error.RuntimeDirectoryUnavailable,
        else => |err| return std.posix.unexpectedErrno(err),
    }
    const chmod_result = os.chmod(path.ptr, 0o700);
    switch (os.errno(chmod_result)) {
        .SUCCESS => {},
        .ROFS, .ACCES, .PERM => return error.RuntimeDirectoryUnavailable,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > 32) return error.InvalidSessionName;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
        else => return error.InvalidSessionName,
    };
}

fn createListener(path: [:0]const u8) !i32 {
    unlinkPath(path);
    const fd = try createSocket(true);
    errdefer closeFd(fd);
    const address = try unixAddress(path);
    const bind_result = os.bind(fd, @ptrCast(&address.value), address.len);
    switch (os.errno(bind_result)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
    const chmod_result = os.chmod(path.ptr, 0o600);
    if (os.errno(chmod_result) != .SUCCESS)
        return std.posix.unexpectedErrno(os.errno(chmod_result));
    const listen_result = os.listen(fd, 8);
    switch (os.errno(listen_result)) {
        .SUCCESS => return fd,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn connectSocket(path: [:0]const u8) !i32 {
    const fd = try createSocket(false);
    errdefer closeFd(fd);
    const address = try unixAddress(path);
    const result = os.connect(fd, @ptrCast(&address.value), address.len);
    return switch (os.errno(result)) {
        .SUCCESS => fd,
        .NOENT, .CONNREFUSED => error.NoSession,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn createSocket(nonblocking: bool) !i32 {
    const socket_type: u32 = os.SOCK.SEQPACKET | os.SOCK.CLOEXEC |
        (if (nonblocking) @as(u32, os.SOCK.NONBLOCK) else 0);
    const result = os.socket(os.AF.UNIX, socket_type, 0);
    return switch (os.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn unixAddress(path: []const u8) !struct { value: os.sockaddr.un, len: os.socklen_t } {
    if (path.len >= unix_path_capacity) return error.SessionPathTooLong;
    var value: os.sockaddr.un = .{
        .family = os.AF.UNIX,
        .path = @as([unix_path_capacity]u8, @splat(0)),
    };
    @memcpy(value.path[0..path.len], path);
    if (@hasField(os.sockaddr.un, "len"))
        value.len = @intCast(@offsetOf(os.sockaddr.un, "path") + path.len + 1);
    return .{
        .value = value,
        .len = @intCast(@offsetOf(os.sockaddr.un, "path") + path.len + 1),
    };
}

const SendResult = platform.SendResult;

fn sendMessage(fd: i32, kind: protocol.Kind, payload: []const u8) !SendResult {
    return sendMessageFlags(fd, kind, 0, payload);
}

fn sendMessageFlags(fd: i32, kind: protocol.Kind, flags: u8, payload: []const u8) !SendResult {
    var packet_buffer: [protocol.max_packet]u8 = undefined;
    const packet = try protocol.encodeFlags(&packet_buffer, kind, flags, payload);
    while (true) {
        const result = os.sendto(fd, packet.ptr, packet.len, os.MSG.NOSIGNAL, null, 0);
        switch (os.errno(result)) {
            .SUCCESS => return if (result == packet.len) .sent else error.ShortPacketWrite,
            .INTR => continue,
            .AGAIN => return .blocked,
            .PIPE, .CONNRESET, .NOTCONN => return .closed,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn sendMessageBlocking(fd: i32, kind: protocol.Kind, payload: []const u8) !void {
    while (true) switch (try sendMessage(fd, kind, payload)) {
        .sent => return,
        .blocked => continue,
        .closed => return error.SessionDisconnected,
    };
}

fn sendMessageBlockingFlags(fd: i32, kind: protocol.Kind, flags: u8, payload: []const u8) !void {
    while (true) switch (try sendMessageFlags(fd, kind, flags, payload)) {
        .sent => return,
        .blocked => continue,
        .closed => return error.SessionDisconnected,
    };
}

const InitialServerResponse = union(enum) {
    ready: u8,
    busy: u8,
};

/// Complete the initial hello exchange before the client sends any follow-up
/// packet. A force attach first uses the ordinary handshake so it remains safe
/// against older daemons; only a daemon that advertises takeover support will
/// ever receive the additive takeover message.
fn sendClientHelloAndAwaitReady(
    fd: i32,
    flags: u8,
    payload: []const u8,
    force_attach: bool,
) !u8 {
    try sendClientHello(fd, flags, payload);
    const initial = receiveInitialServerResponse(fd) catch |err| {
        if (force_attach and err == error.SessionAttachRefused)
            return error.ForceAttachUnsupported;
        return err;
    };
    switch (initial) {
        .ready => |capabilities| return capabilities,
        .busy => |failure_flags| {
            if (!force_attach) return error.SessionBusy;
            if (failure_flags & protocol.failure_flag_force_attach == 0)
                return error.ForceAttachUnsupported;
        },
    }

    // The daemon keeps this rejected connection alive after its busy reply.
    // Claim that same descriptor, then repeat hello so the promoted attachment
    // follows exactly the normal initialization path.
    try sendMessageBlocking(fd, .takeover, "");
    try sendClientHello(fd, flags, payload);
    const promoted = receiveInitialServerResponse(fd) catch |err| switch (err) {
        error.SessionAttachRefused => return error.SessionDisconnected,
        else => return err,
    };
    return switch (promoted) {
        .ready => |capabilities| capabilities,
        .busy => error.SessionBusy,
    };
}

fn sendClientHello(fd: i32, flags: u8, payload: []const u8) !void {
    while (true) switch (try sendMessageFlags(fd, .hello, flags, payload)) {
        .sent => return,
        .blocked => continue,
        // A peer can queue its rejection before closing. Attempt the receive
        // below so that response remains available to the user.
        .closed => return,
    };
}

fn receiveInitialServerResponse(fd: i32) !InitialServerResponse {
    var packet_buffer: [protocol.max_packet]u8 = undefined;
    const amount = try receivePacket(fd, &packet_buffer);
    // Older running daemons closed a busy socket before draining hello, which
    // could discard their failure packet. Keep that case actionable for a new
    // client even though the exact legacy reason can no longer be recovered.
    if (amount == 0) return error.SessionAttachRefused;
    return decodeInitialServerResponse(packet_buffer[0..amount]);
}

fn decodeInitialServerResponse(packet: []const u8) !InitialServerResponse {
    const message = try protocol.decode(packet);
    return switch (message.kind) {
        .ready => blk: {
            _ = try protocol.dimensions(message.payload);
            break :blk .{ .ready = message.flags };
        },
        .failure => .{ .busy = message.flags },
        else => error.UnexpectedServerMessage,
    };
}

fn initialServerCapabilities(packet: []const u8) !u8 {
    return switch (try decodeInitialServerResponse(packet)) {
        .ready => |capabilities| capabilities,
        .busy => error.SessionBusy,
    };
}

fn receivePacket(fd: i32, buffer: []u8) !usize {
    while (true) {
        const result = os.recvfrom(fd, buffer.ptr, buffer.len, 0, null, null);
        switch (os.errno(result)) {
            .SUCCESS => return result,
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            .CONNRESET, .NOTCONN => return 0,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn terminalSize() !std.posix.winsize {
    var size: std.posix.winsize = undefined;
    const result = os.ioctl(stdin_fd, os.T.IOCGWINSZ, @intFromPtr(&size));
    return switch (os.errno(result)) {
        .SUCCESS => size,
        .NOTTY => error.NotATerminal,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn normalizedSize(size: std.posix.winsize) !std.posix.winsize {
    if (size.col == 0 or size.row < 2) return error.TerminalTooSmall;
    var result = size;
    result.col = @min(result.col, protocol.max_cols);
    result.row = @min(result.row, protocol.max_rows);
    return result;
}

fn refreshClientGeometry(cell_size: *?TerminalCellSize) !std.posix.winsize {
    var size = try normalizedSize(try terminalSize());
    if (terminalCellSize(size)) |reported_cell_size| cell_size.* = reported_cell_size;
    if (cell_size.*) |known_cell_size| size = winsizeWithCellSize(size, known_cell_size);
    return size;
}

const TerminalCellSize = struct {
    width: u16,
    height: u16,
};

const OuterTerminalProbe = struct {
    kitty_graphics: bool = false,
    cell_size: ?TerminalCellSize = null,
    input_bytes: [1024]u8 = undefined,
    input_len: usize = 0,

    fn input(self: *const OuterTerminalProbe) []const u8 {
        return self.input_bytes[0..self.input_len];
    }
};

const ProbeRange = struct { start: usize, end: usize };

const CellSizeProbeResponse = struct {
    range: ProbeRange,
    cell_size: ?TerminalCellSize,
};

fn probeOuterTerminal(query_cell_size: bool) !OuterTerminalProbe {
    var result: OuterTerminalProbe = .{};
    const started = monotonicNanoseconds() orelse return result;
    const deadline = started +| outer_terminal_probe_timeout_ns;

    try writeAll(stdout_fd, kitty_graphics_query);
    if (query_cell_size) try writeAll(stdout_fd, cell_size_query);
    // The primary-device-attributes response is a FIFO completion marker. A
    // terminal that reaches it without answering the graphics query does not
    // implement Kitty graphics, avoiding a timeout on ordinary terminals.
    try writeAll(stdout_fd, primary_device_attributes_query);

    var poll_fds: [1]std.posix.pollfd = .{.{
        .fd = stdin_fd,
        .events = os.POLL.IN,
        .revents = 0,
    }};
    while (result.input_len < result.input_bytes.len) {
        const timeout_ms = probeTimeoutMilliseconds(deadline) orelse break;
        poll_fds[0].revents = 0;
        if (try std.posix.poll(&poll_fds, timeout_ms) == 0) break;
        if (poll_fds[0].revents & os.POLL.IN == 0) break;
        const amount = try std.posix.read(
            stdin_fd,
            result.input_bytes[result.input_len..],
        );
        if (amount == 0) break;
        result.input_len += amount;
        if (consumeOuterProbeResponses(&result)) break;
    }
    return result;
}

fn probeTimeoutMilliseconds(deadline: u64) ?i32 {
    const now = monotonicNanoseconds() orelse return null;
    if (now >= deadline) return null;
    const remaining = deadline - now;
    const milliseconds = remaining / std.time.ns_per_ms +
        @intFromBool(remaining % std.time.ns_per_ms != 0);
    return @intCast(@min(milliseconds, std.math.maxInt(i32)));
}

fn consumeOuterProbeResponses(probe: *OuterTerminalProbe) bool {
    var device_attributes_seen = false;
    while (true) {
        const input = probe.input();
        if (findKittyProbeResponse(input)) |range| {
            probe.kitty_graphics = true;
            removeProbeRange(probe, range);
            continue;
        }
        if (findCellSizeProbeResponse(input)) |response| {
            if (response.cell_size) |cell_size| probe.cell_size = cell_size;
            removeProbeRange(probe, response.range);
            continue;
        }
        if (findPrimaryDeviceAttributesResponse(input)) |range| {
            removeProbeRange(probe, range);
            device_attributes_seen = true;
            continue;
        }
        break;
    }
    return device_attributes_seen;
}

fn findKittyProbeResponse(source: []const u8) ?ProbeRange {
    const prefix = "\x1b_Gi=31;";
    const start = std.mem.indexOf(u8, source, prefix) orelse return null;
    const body_start = start + prefix.len;
    const terminator = std.mem.indexOf(u8, source[body_start..], "\x1b\\") orelse
        return null;
    return .{ .start = start, .end = body_start + terminator + 2 };
}

fn findCellSizeProbeResponse(source: []const u8) ?CellSizeProbeResponse {
    const prefix = "\x1b[6;";
    var search_start: usize = 0;
    while (search_start < source.len) {
        const relative_start = std.mem.indexOf(u8, source[search_start..], prefix) orelse
            return null;
        const start = search_start + relative_start;
        const payload_start = start + prefix.len;
        const relative_end = std.mem.indexOfScalar(u8, source[payload_start..], 't') orelse
            return null;
        const end = payload_start + relative_end;
        if (end - start > 32) {
            search_start = start + 1;
            continue;
        }
        var fields = std.mem.splitScalar(u8, source[payload_start..end], ';');
        const height_text = fields.next() orelse return .{
            .range = .{ .start = start, .end = end + 1 },
            .cell_size = null,
        };
        const width_text = fields.next() orelse return .{
            .range = .{ .start = start, .end = end + 1 },
            .cell_size = null,
        };
        const height = std.fmt.parseInt(u16, height_text, 10) catch 0;
        const width = std.fmt.parseInt(u16, width_text, 10) catch 0;
        return .{
            .range = .{ .start = start, .end = end + 1 },
            .cell_size = if (fields.next() == null and width != 0 and height != 0)
                .{ .width = width, .height = height }
            else
                null,
        };
    }
    return null;
}

fn findPrimaryDeviceAttributesResponse(source: []const u8) ?ProbeRange {
    var search_start: usize = 0;
    while (search_start + 2 < source.len) {
        const relative_start = std.mem.indexOf(u8, source[search_start..], "\x1b[") orelse
            return null;
        const start = search_start + relative_start;
        var index = start + 2;
        if (index < source.len and source[index] == '?') index += 1;
        while (index < source.len and index - start <= 32) : (index += 1) {
            const byte = source[index];
            if (byte == 'c') return .{
                .start = start,
                .end = index + 1,
            };
            if ((byte < '0' or byte > '9') and byte != ';') break;
        }
        search_start = start + 1;
    }
    return null;
}

fn removeProbeRange(probe: *OuterTerminalProbe, range: ProbeRange) void {
    std.debug.assert(range.start <= range.end and range.end <= probe.input_len);
    std.mem.copyForwards(
        u8,
        probe.input_bytes[range.start .. probe.input_len - (range.end - range.start)],
        probe.input_bytes[range.end..probe.input_len],
    );
    probe.input_len -= range.end - range.start;
}

fn terminalCellSize(size: std.posix.winsize) ?TerminalCellSize {
    const width = cellPixelWidth(size);
    const height = cellPixelHeight(size);
    if (width == 0 or height == 0) return null;
    return .{ .width = width, .height = height };
}

fn winsizeWithCellSize(
    size: std.posix.winsize,
    cell_size: TerminalCellSize,
) std.posix.winsize {
    var result = size;
    const pixel_width = @as(u32, size.col) * cell_size.width;
    const pixel_height = @as(u32, size.row) * cell_size.height;
    result.xpixel = if (pixel_width <= std.math.maxInt(u16)) @intCast(pixel_width) else 0;
    result.ypixel = if (pixel_height <= std.math.maxInt(u16)) @intCast(pixel_height) else 0;
    return result;
}

fn setPtySize(master: i32, size: *const std.posix.winsize) !void {
    const result = os.ioctl(master, os.T.IOCSWINSZ, @intFromPtr(size));
    switch (os.errno(result)) {
        .SUCCESS, .IO => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn setNonBlocking(fd: i32) !void {
    const current = os.fcntl(fd, os.F.GETFL, 0);
    if (os.errno(current) != .SUCCESS)
        return std.posix.unexpectedErrno(os.errno(current));
    const nonblock: usize = @as(u32, @bitCast(os.O{ .NONBLOCK = true }));
    const result = os.fcntl(fd, os.F.SETFL, current | nonblock);
    if (os.errno(result) != .SUCCESS)
        return std.posix.unexpectedErrno(os.errno(result));
}

fn drainClientSignals(fd: i32, resized: *bool, terminate: *bool) !void {
    return drainSignals(fd, resized, null, terminate);
}

fn drainServerSignals(fd: i32, saw_child: *bool, terminate: *bool) !void {
    var unused_resize = false;
    return drainSignals(fd, &unused_resize, saw_child, terminate);
}

fn drainSignals(
    fd: i32,
    resized: *bool,
    saw_child: ?*bool,
    terminate: *bool,
) !void {
    var signals: [8]std.posix.SIG = undefined;
    while (true) {
        const amount = try platform.readSignals(fd, &signals);
        if (amount == 0) return;
        for (signals[0..amount]) |signal| {
            switch (signal) {
                .WINCH => resized.* = true,
                .CHLD => {
                    if (saw_child) |value| value.* = true;
                },
                .HUP, .INT, .QUIT, .TERM => terminate.* = true,
                else => {},
            }
        }
    }
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = os.write(fd, bytes[offset..].ptr, bytes.len - offset);
        switch (os.errno(result)) {
            .SUCCESS => {
                if (result == 0) return error.ShortWrite;
                offset += result;
            },
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn createEpoll() !i32 {
    const result = os.epoll_create1(os.EPOLL.CLOEXEC);
    return switch (os.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn createStatusClockTimer() !i32 {
    const result = os.timerfd_create(.REALTIME, .{
        .CLOEXEC = true,
        .NONBLOCK = true,
    });
    const fd: i32 = switch (os.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| return std.posix.unexpectedErrno(err),
    };
    errdefer closeFd(fd);

    const now = c.time(null);
    if (now < 0) return error.ClockUnavailable;
    const next_minute = now - @mod(now, 60) + 60;
    var timer: os.itimerspec = .{
        .it_interval = .{ .sec = 60, .nsec = 0 },
        .it_value = .{ .sec = @intCast(next_minute), .nsec = 0 },
    };
    const set_result = os.timerfd_settime(
        fd,
        .{ .ABSTIME = true },
        &timer,
        null,
    );
    switch (os.errno(set_result)) {
        .SUCCESS => return fd,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn createSelectionScrollTimer() !i32 {
    const result = os.timerfd_create(.MONOTONIC, .{
        .CLOEXEC = true,
        .NONBLOCK = true,
    });
    return switch (os.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn syncSelectionScrollTimer(fd: i32, armed: *bool, wanted: bool) !void {
    if (armed.* == wanted) return;
    const interval: os.timespec = if (wanted)
        .{ .sec = 0, .nsec = selection_scroll_interval_ns }
    else
        .{ .sec = 0, .nsec = 0 };
    var timer: os.itimerspec = .{
        .it_interval = interval,
        .it_value = interval,
    };
    const result = os.timerfd_settime(fd, .{}, &timer, null);
    switch (os.errno(result)) {
        .SUCCESS => armed.* = wanted,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn drainTimerExpirations(fd: i32) !u64 {
    var expirations: u64 = 0;
    const bytes = std.mem.asBytes(&expirations);
    while (true) {
        const result = os.read(fd, bytes.ptr, bytes.len);
        switch (os.errno(result)) {
            .SUCCESS => return if (result == bytes.len) expirations else error.ShortRead,
            .INTR => continue,
            .AGAIN => return 0,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn drainStatusClock(fd: i32) !void {
    var expirations: u64 = 0;
    const bytes = std.mem.asBytes(&expirations);
    while (true) {
        const result = os.read(fd, bytes.ptr, bytes.len);
        switch (os.errno(result)) {
            .SUCCESS => if (result == bytes.len) return else return error.ShortRead,
            .INTR => continue,
            .AGAIN => return,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn addEpoll(epoll_fd: i32, fd: i32, events: u32) !void {
    return controlEpoll(epoll_fd, os.EPOLL.CTL_ADD, fd, events);
}

fn modifyEpoll(epoll_fd: i32, fd: i32, events: u32) !void {
    return controlEpoll(epoll_fd, os.EPOLL.CTL_MOD, fd, events);
}

fn controlEpoll(epoll_fd: i32, operation: u32, fd: i32, events: u32) !void {
    var event: os.epoll_event = .{ .events = events, .data = .{ .u64 = @intCast(fd) } };
    const result = os.epoll_ctl(epoll_fd, operation, fd, &event);
    switch (os.errno(result)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn deleteEpoll(epoll_fd: i32, fd: i32) void {
    _ = os.epoll_ctl(epoll_fd, os.EPOLL.CTL_DEL, fd, null);
}

fn waitEpollUntil(epoll_fd: i32, events: []os.epoll_event, deadline: ?u64) !usize {
    while (true) {
        const timeout: i32 = if (deadline) |end|
            deadlineMilliseconds(end, monotonicNanoseconds() orelse end)
        else
            -1;
        const result = os.epoll_wait(epoll_fd, events.ptr, @intCast(events.len), timeout);
        switch (os.errno(result)) {
            .SUCCESS => return result,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn reapChild(pid: std.posix.pid_t, status: *u32) !bool {
    const result = os.waitpid(pid, @ptrCast(status), os.W.NOHANG);
    return switch (os.errno(result)) {
        .SUCCESS => result != 0,
        .CHILD => true,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn waitPid(pid: std.posix.pid_t) void {
    var status: u32 = 0;
    while (true) {
        const result = os.waitpid(pid, @ptrCast(&status), 0);
        switch (os.errno(result)) {
            .SUCCESS, .CHILD => return,
            .INTR => continue,
            else => return,
        }
    }
}

fn childExitCode(status: u32) u8 {
    if (os.W.IFEXITED(status)) return os.W.EXITSTATUS(status);
    if (os.W.IFSIGNALED(status))
        return 128 + @as(u8, @intCast(@backingInt(os.W.TERMSIG(status))));
    return 1;
}

fn unlinkPath(path: [:0]const u8) void {
    _ = os.unlink(path.ptr);
}

fn closeFd(fd: i32) void {
    _ = os.close(fd);
}

test "initial attach response preserves capabilities and distinguishes a busy session" {
    var packet_buffer: [protocol.max_packet]u8 = undefined;
    var dimensions_buffer: [4]u8 = undefined;
    const capabilities = protocol.capability_styled_cells |
        protocol.capability_multiple_panes | protocol.capability_scrollback;
    const ready = try protocol.encodeFlags(
        &packet_buffer,
        .ready,
        capabilities,
        protocol.dimensionsPayload(&dimensions_buffer, 120, 40),
    );
    try std.testing.expectEqual(capabilities, try initialServerCapabilities(ready));

    const failure = try protocol.encode(
        &packet_buffer,
        .failure,
        "session already has an attached client",
    );
    try std.testing.expectError(error.SessionBusy, initialServerCapabilities(failure));

    const force_failure = try protocol.encodeFlags(
        &packet_buffer,
        .failure,
        protocol.failure_flag_force_attach,
        "session already has an attached client",
    );
    switch (try decodeInitialServerResponse(force_failure)) {
        .busy => |flags| try std.testing.expectEqual(
            protocol.failure_flag_force_attach,
            flags,
        ),
        .ready => return error.TestExpectedBusyResponse,
    }

    const unexpected = try protocol.encode(
        &packet_buffer,
        .hello,
        protocol.dimensionsPayload(&dimensions_buffer, 120, 40),
    );
    try std.testing.expectError(
        error.UnexpectedServerMessage,
        initialServerCapabilities(unexpected),
    );
}

test "configured prefix intercepts detach and preserves other prefixed input" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x01,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        &.{ 0x01, 'x', 0x01, 'd' },
        &outgoing,
        &input_state,
        &detach,
        0,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expect(detach);
    try std.testing.expectEqualSlices(u8, &.{ 0x01, 'x' }, outgoing.readSlice());
}

test "outer terminal OSC color replies remain intact pane input" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .terminal_queries_supported = true,
    };
    var detach = false;
    const response = "\x1b]10;rgb:ffff/eeee/dddd\x1b\\";
    processClientInput(
        response,
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes | protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expect(!detach);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, response, outgoing.readSlice());
}

test "outer terminal color replies cannot cancel persistent tab mode" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var input_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .terminal_queries_supported = true,
        .terminal_responses_supported = true,
        .terminal_query_replies_pending = 1,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_tabs | protocol.capability_named_tabs;

    processClientInput(
        &.{0x14},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &input_decoder,
    );
    processClientInput(
        "\x1b]11;rgb:0000/",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &input_decoder,
    );
    processClientInput(
        "0000/1212\x1b\\",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &input_decoder,
    );
    processClientInput(
        &.{ 'n', 0x14, 'l' },
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &input_decoder,
    );

    try std.testing.expect(!detach);
    try std.testing.expectEqual(ClientCommandMode.tab, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(u8, 0), input_state.terminal_query_replies_pending);
    try std.testing.expectEqual(@as(usize, 1), input_decoder.terminal_response_len);
    try std.testing.expectEqualStrings(
        "\x1b]11;rgb:0000/0000/1212\x1b\\",
        input_decoder.terminalResponse(),
    );
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqual(protocol.Command.new_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
}

test "outer terminal color replies return to their requesting pane" {
    var first_input: ByteQueue = .{};
    var second_input: ByteQueue = .{};
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    try runtimes.append(std.testing.allocator, .{
        .pane_id = 11,
        .master = -1,
        .child_pid = 0,
        .input = &first_input,
    });
    try runtimes.append(std.testing.allocator, .{
        .pane_id = 22,
        .master = -1,
        .child_pid = 0,
        .input = &second_input,
    });
    var client: AttachedClient = .{
        .fd = -1,
        .terminal_responses = true,
        .pending_terminal_query = .{
            .pane_id = 11,
            .query = .default_background,
        },
    };
    const response = "\x1b]11;rgb:0000/0000/1212\x1b\\";
    try deliverTerminalResponse(&client, &runtimes, response);

    try std.testing.expectEqualSlices(u8, response, first_input.readSlice());
    try std.testing.expectEqual(@as(usize, 0), second_input.len);
    try std.testing.expectEqual(@as(?PendingTerminalQuery, null), client.pending_terminal_query);
}

test "tmux pane zoom is intercepted only after extension negotiation" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .pane_zoom_supported = true,
    };
    var detach = false;
    processClientInput(
        &.{ 0x02, 'z' },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.toggle_pane_zoom, commands.front());

    commands.pop();
    input_state.pane_zoom_supported = false;
    processClientInput(
        &.{ 0x02, 'z' },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, &.{ 0x02, 'z' }, outgoing.readSlice());
}

test "control-g locks routing to the focused pane until toggled" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .resize_prefix_byte = 0x0e,
        .ui_extensions_supported = true,
        .chrome_cells_supported = true,
        .search_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_scrollback | protocol.capability_tabs |
        protocol.capability_named_tabs | protocol.capability_tab_edge_navigation;

    processClientInput(
        &.{0x07},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.locked, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
    commands.pop();

    const pane_input = &.{ 0x02, 'd', 0x14, 'n', 0x10, 'h', 0x0e, 'l', 0x13, 0x1b, 'l' };
    processClientInput(
        pane_input,
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expect(!detach);
    try std.testing.expectEqual(ClientCommandMode.locked, input_state.command_mode);
    try std.testing.expectEqualSlices(u8, pane_input, outgoing.readSlice());
    try std.testing.expectEqual(@as(usize, 0), commands.len);

    processClientInput(
        "\x1b[<0;30;10M\x1b[<0;30;10m",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        terminal_types.modes.mouse_button | terminal_types.modes.sgr_mouse,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqualSlices(u8, pane_input, outgoing.readSlice());
    try std.testing.expectEqual(@as(usize, 0), commands.len);

    processClientInput(
        &.{0x07},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
}

test "alt pane aliases create popups split and move focus directly" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1bp\x1bn\x1bh\x1bj\x1bk\x1bl",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes | protocol.capability_scrollback |
            protocol.capability_automatic_split |
            protocol.capability_tab_edge_navigation,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 6), commands.len);
    try std.testing.expectEqual(protocol.Command.new_popup, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_automatic, commands.front());
    commands.pop();
    try std.testing.expectEqual(
        protocol.Command.focus_left_or_previous_tab,
        commands.front(),
    );
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(
        protocol.Command.focus_right_or_next_tab,
        commands.front(),
    );
}

test "alt pane aliases pass through to servers without pane support" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1bp\x1bn\x1bh",
        &outgoing,
        &input_state,
        &detach,
        0,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, "\x1bp\x1bn\x1bh", outgoing.readSlice());
}

test "Kitty keyboard input keeps mnfld shortcuts and forwards shift enter" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_tabs |
        protocol.capability_multiple_panes |
        protocol.capability_automatic_split |
        protocol.capability_tab_edge_navigation;

    processClientInput(
        "\x1b[116;5",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    processClientInput(
        "u\x1b[110u",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.tab, input_state.command_mode);
    try std.testing.expectEqual(protocol.Command.new_tab, commands.front());
    commands.pop();

    processClientInput(
        "\x1b[13u\x1b[110;3u\x1b[112;3u",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(protocol.Command.split_automatic, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.new_popup, commands.front());
    commands.pop();

    processClientInput(
        "\x1b[13;2u",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqualSlices(u8, "\x1b[13;2u", outgoing.readSlice());
    try std.testing.expectEqual(@as(usize, 0), commands.len);
}

test "tab navigation consumes held control keys across every input split" {
    const sequences = [_][]const u8{
        "\x1b[116;5u\x1b[104;5u\x1b[108;5:2u\x1b[108;5:3u\x1b[57364u\r",
        "\x14\x08\x0c\r",
        "\x14\x1b[D\x1b[C\r",
        "\x14\x1bOD\x1bOC\r",
        "\x14\x1b[1;5D\x1b[1;5:2C\x1b[1;5:3C\r",
    };
    for (sequences) |sequence| {
        for (0..sequence.len + 2) |split| {
            var outgoing: ByteQueue = .{};
            var commands: CommandQueue = .{};
            var decoder: MouseDecoder = .{};
            var state: ClientInputState = .{
                .prefix_byte = 0x02,
                .tab_prefix_byte = 0x14,
                .pane_prefix_byte = 0x10,
                .ui_extensions_supported = true,
                .tab_count = 3,
                .active_tab = 1,
            };
            var detach = false;
            const capabilities = protocol.capability_tabs | protocol.capability_named_tabs;
            if (split > sequence.len) {
                for (0..sequence.len) |index|
                    processClientInput(sequence[index .. index + 1], &outgoing, &state, &detach, capabilities, 0, &commands, &decoder);
            } else {
                for ([_][]const u8{ sequence[0..split], sequence[split..] }) |chunk|
                    processClientInput(chunk, &outgoing, &state, &detach, capabilities, 0, &commands, &decoder);
            }
            try std.testing.expectEqual(@as(usize, 0), outgoing.len);
            try std.testing.expectEqual(ClientCommandMode.normal, state.command_mode);
            try std.testing.expectEqual(@as(u8, 1), state.active_tab);
            try std.testing.expectEqual(@as(usize, 2), commands.len);
            try std.testing.expectEqual(protocol.Command.previous_tab, commands.front());
            commands.pop();
            try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
        }
    }
}

test "encoded application keys remain intact across every input split" {
    const sequence = "\x1b[104;5u\x1b[108;5:3u\x1b[13;2u\x1b[1;5D\x1bOC\x1b[57364u";
    for ([_]ClientCommandMode{ .normal, .locked }) |mode| {
        for ([_]bool{ false, true }) |extensions| {
            for (0..sequence.len + 1) |split| {
                var outgoing: ByteQueue = .{};
                var commands: CommandQueue = .{};
                var decoder: MouseDecoder = .{};
                var state: ClientInputState = .{
                    .prefix_byte = 0x02,
                    .tab_prefix_byte = 0x14,
                    .pane_prefix_byte = 0x10,
                    .command_mode = mode,
                    .ui_extensions_supported = extensions,
                };
                var detach = false;
                for ([_][]const u8{ sequence[0..split], sequence[split..] }) |chunk|
                    processClientInput(chunk, &outgoing, &state, &detach, 0, 0, &commands, &decoder);
                try std.testing.expectEqualSlices(u8, sequence, outgoing.readSlice());
                try std.testing.expectEqual(mode, state.command_mode);
                try std.testing.expectEqual(@as(usize, 0), commands.len);
                try std.testing.expectEqual(@as(usize, 0), decoder.pending_len);
                try std.testing.expectEqual(@as(?u64, null), decoder.deadline);
            }
        }
    }
}

test "escape deadline cancels tab preview and preserves bare application escape" {
    for ([_]ClientCommandMode{ .tab, .normal, .locked }) |mode| {
        var outgoing: ByteQueue = .{};
        var commands: CommandQueue = .{};
        var decoder: MouseDecoder = .{};
        var state: ClientInputState = .{
            .prefix_byte = 0x02,
            .tab_prefix_byte = 0x14,
            .pane_prefix_byte = 0x10,
            .command_mode = mode,
            .tab_count = 3,
            .active_tab = 2,
            .tab_origin = 0,
            .chrome_cells_supported = true,
        };
        var detach = false;
        const capabilities = protocol.capability_tabs | protocol.capability_named_tabs;
        processClientInput("\x1b", &outgoing, &state, &detach, capabilities, 0, &commands, &decoder);
        const end = decoder.deadline.?;
        try std.testing.expectEqual(mode, state.command_mode);
        try std.testing.expect(!decoder.expire(end - 1, &outgoing, &state, &detach, capabilities, &commands));
        const before = state.frameChromeMode();
        try std.testing.expect(decoder.expire(end, &outgoing, &state, &detach, capabilities, &commands));
        queueClientChromeRefresh(before, &state, &commands);
        try std.testing.expectEqual(@as(?u64, null), decoder.deadline);
        if (mode == .tab) {
            try std.testing.expectEqual(ClientCommandMode.normal, state.command_mode);
            try std.testing.expectEqual(@as(u8, 0), state.active_tab);
            try std.testing.expectEqual(@as(usize, 0), outgoing.len);
            try std.testing.expectEqual(protocol.Command.select_tab, commands.front());
            const restore = try protocol.commandMessage(commands.frontPayload());
            try std.testing.expectEqualSlices(u8, &.{0}, restore.argument);
            commands.pop();
            try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
        } else {
            try std.testing.expectEqualSlices(u8, "\x1b", outgoing.readSlice());
            try std.testing.expectEqual(mode, state.command_mode);
            try std.testing.expectEqual(@as(usize, 0), commands.len);
        }
    }
}

test "incomplete and unbound encoded keys cannot leave command modes" {
    for ([_]ClientCommandMode{ .tab, .rename_tab, .search, .pane, .resize }) |mode| {
        var outgoing: ByteQueue = .{};
        var commands: CommandQueue = .{};
        var decoder: MouseDecoder = .{};
        var state: ClientInputState = .{
            .prefix_byte = 0x02,
            .tab_prefix_byte = 0x14,
            .pane_prefix_byte = 0x10,
            .command_mode = mode,
        };
        var detach = false;
        processClientInput("\x1b[57364u\x1b[104;9u\x1b[1;9D", &outgoing, &state, &detach, 0, 0, &commands, &decoder);
        try std.testing.expectEqual(mode, state.command_mode);
        processClientInput("\x1b[104;", &outgoing, &state, &detach, 0, 0, &commands, &decoder);
        try std.testing.expect(decoder.expire(decoder.deadline.?, &outgoing, &state, &detach, 0, &commands));
        try std.testing.expectEqual(mode, state.command_mode);
        try std.testing.expectEqual(@as(usize, 0), outgoing.len);
        try std.testing.expectEqual(@as(usize, 0), commands.len);
    }
}

test "Kitty modifier release does not cancel tab commands" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .tab_count = 3,
        .active_tab = 1,
    };
    var detach = false;
    const capabilities = protocol.capability_tabs |
        protocol.capability_multiple_panes |
        protocol.capability_named_tabs;

    // Applications that request report-all-keys cause Kitty to send the
    // standalone Ctrl release between the intercepted Ctrl-t chord and the
    // following tab command. It must not replay its leading Escape through
    // the byte command parser, where it would cancel tab mode.
    processClientInput(
        "\x1b[116;5:1u\x1b[116;5:3u\x1b[57442;1:3u" ++
            "\x1b[104u\x1b[108u\x1b[114u" ++
            "\x1b[100u\x1b[101u\x1b[118u\x1b[13u",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );

    try std.testing.expect(!detach);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(ClientCommandMode.tab, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 3), commands.len);
    try std.testing.expectEqual(protocol.Command.previous_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
    commands.pop();
    const decoded = try protocol.commandMessage(commands.frontPayload());
    try std.testing.expectEqual(protocol.Command.rename_tab, decoded.kind);
    try std.testing.expectEqualStrings("dev", decoded.argument);
}

test "alt n falls back to a vertical split with an older pane server" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1bn",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.split_vertical, commands.front());
}

test "alt horizontal navigation stays pane-only with an older server" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1bp\x1bh\x1bl",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqualSlices(u8, "\x1bp", outgoing.readSlice());
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqual(protocol.Command.focus_left, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_right, commands.front());
}

test "pane mode queues negotiated left and right swaps" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .pane_swap_supported = true,
    };
    var detach = false;
    processClientInput(
        &.{ 0x10, '[', 0x10, ']' },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqual(protocol.Command.swap_pane_left, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.swap_pane_right, commands.front());

    commands = .{};
    input_state.pane_swap_supported = false;
    processClientInput(
        &.{ 0x10, '[', 0x10, ']' },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
}

test "tmux prefix queues negotiated pane commands" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        &.{ 0x02, '%', 0x02, '"', 0x02, 'h', 0x02, 'o', 0x02, 'c', 0x02, 'n', 0x02, 'p', 0x02, 'w' },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 8), commands.len);
    try std.testing.expectEqual(protocol.Command.split_vertical, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_horizontal, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_left, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_next, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.new_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.previous_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.close_tab, commands.front());
}

test "direct tab and pane modes queue only their compact command tables" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        &.{
            0x14, 'h',
            'l',  'p',
            'c',  'n',
            '3',  'r',
            'd',  'e',
            'v',  '\r',
            '\r', 0x10,
            'h',  0x10,
            'v',  0x10,
            'j',  0x10,
            'k',  0x10,
            'l',  0x10,
            'r',  0x10,
            'd',
        },
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes | protocol.capability_tabs |
            protocol.capability_named_tabs,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 12), commands.len);
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(protocol.Command.previous_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.new_tab, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.select_tab, commands.front());
    var decoded = try protocol.commandMessage(commands.frontPayload());
    try std.testing.expectEqualSlices(u8, &.{2}, decoded.argument);
    commands.pop();
    try std.testing.expectEqual(protocol.Command.rename_tab, commands.front());
    decoded = try protocol.commandMessage(commands.frontPayload());
    try std.testing.expectEqualStrings("dev", decoded.argument);
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_horizontal, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_vertical, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.focus_right, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_vertical, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.split_horizontal, commands.front());
}

test "resize mode persists and queues zellij directional resize commands" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .resize_prefix_byte = 0x0e,
        .ui_extensions_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_scrollback;

    processClientInput(
        &.{ 0x0e, 'h', 'J', '=', '-', 0x0e },
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 4), commands.len);
    try std.testing.expectEqual(protocol.Command.resize_increase_left, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_decrease_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_increase, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_decrease, commands.front());
}

test "resize mode accepts fragmented cursor keys and enter exits" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .resize_prefix_byte = 0x0e,
        .ui_extensions_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_scrollback;

    processClientInput(
        "\x0e\x1b[",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    processClientInput(
        "D\x1b[B\r",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqual(protocol.Command.resize_increase_left, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_increase_down, commands.front());
}

test "resize shortcuts pass through without the negotiated ui extension" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .resize_prefix_byte = 0x0e,
    };
    var detach = false;
    processClientInput(
        "\x0e\x1b+\x1b-",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes | protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, "\x0e\x1b+\x1b-", outgoing.readSlice());
}

test "search mode scrolls without a query and navigates submitted matches" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .chrome_cells_supported = true,
        .search_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_scrollback;

    processClientInput(
        "\x13\x1b[A\x1b[B\x1b[5~\x1b[6~",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.search, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 5), commands.len);
    try std.testing.expectEqual(protocol.Command.scroll_line_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_line_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_page_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_page_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
    commands.pop();

    processClientInput(
        "/BrokenPipe\rkjudnN\x1b[A\x1b[B\x1b[<64;8;3M\x1b[<65;8;3M\x1b",
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        terminal_types.modes.mouse_button | terminal_types.modes.sgr_mouse,
        &commands,
        &mouse_decoder,
    );
    const frame_mode_before = input_state.frameChromeMode();
    try std.testing.expect(mouse_decoder.expire(mouse_decoder.deadline.?, &outgoing, &input_state, &detach, capabilities, &commands));
    queueClientChromeRefresh(frame_mode_before, &input_state, &commands);
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 13), commands.len);
    const decoded = try protocol.commandMessage(commands.frontPayload());
    try std.testing.expectEqual(protocol.Command.search_scrollback, decoded.kind);
    try std.testing.expectEqualStrings("BrokenPipe", decoded.argument);
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_line_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_line_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_page_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_page_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.search_next, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.search_previous, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.search_previous, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.search_next, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_down, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_to_live, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
}

test "control-s passes through until scrollback search is negotiated" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
    };
    var detach = false;
    processClientInput(
        "\x13",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqualSlices(u8, "\x13", outgoing.readSlice());
    try std.testing.expectEqual(@as(usize, 0), commands.len);
}

test "alt plus and minus resize without entering a mode" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
    };
    var detach = false;
    processClientInput(
        "\x1b+\x1b=\x1b-",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes | protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 3), commands.len);
    try std.testing.expectEqual(protocol.Command.resize_increase, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_increase, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.resize_decrease, commands.front());
}

test "tab mode persists across previews until enter and escape restores origin" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .tab_count = 3,
        .active_tab = 0,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_tabs | protocol.capability_named_tabs;

    processClientInput(
        &.{ 0x14, 'l', 'l' },
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.tab, input_state.command_mode);
    try std.testing.expectEqual(@as(u8, 2), input_state.active_tab);
    try std.testing.expectEqual(@as(usize, 2), commands.len);

    processClientInput(
        &.{0x1b},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    const frame_mode_before = input_state.frameChromeMode();
    try std.testing.expect(mouse_decoder.expire(mouse_decoder.deadline.?, &outgoing, &input_state, &detach, capabilities, &commands));
    queueClientChromeRefresh(frame_mode_before, &input_state, &commands);
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(u8, 0), input_state.active_tab);
    try std.testing.expectEqual(@as(usize, 3), commands.len);
    commands.pop();
    commands.pop();
    const restore = try protocol.commandMessage(commands.frontPayload());
    try std.testing.expectEqual(protocol.Command.select_tab, restore.kind);
    try std.testing.expectEqualSlices(u8, &.{0}, restore.argument);
    commands.pop();

    processClientInput(
        &.{ 0x14, 'l', '\r' },
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(u8, 1), input_state.active_tab);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.next_tab, commands.front());
}

test "explicit tab mode negotiates focused-frame chrome refreshes" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .chrome_cells_supported = true,
    };
    var detach = false;
    const capabilities = protocol.capability_multiple_panes |
        protocol.capability_tabs | protocol.capability_tab_edge_navigation;

    processClientInput(
        &.{0x14},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.tab, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.enter_tab_mode, commands.front());
    commands.pop();

    processClientInput(
        &.{13},
        &outgoing,
        &input_state,
        &detach,
        capabilities,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
}

test "pane mode negotiates a frame-only chrome refresh" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .ui_extensions_supported = true,
        .chrome_cells_supported = true,
    };
    var detach = false;
    processClientInput(
        &.{0x10},
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.pane, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
}

test "current client does not request legacy full-row chrome refreshes" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        // An older UI-extension daemon does not advertise frame-only rows.
        .ui_extensions_supported = true,
        .chrome_cells_supported = false,
    };
    var detach = false;
    processClientInput(
        &.{0x10},
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_multiple_panes,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(ClientCommandMode.pane, input_state.command_mode);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
}

test "focused-frame chrome refreshes preserve compositor style ids" {
    try std.testing.expect(!paneCommandInvalidatesLayout(.enter_tab_mode));
    try std.testing.expect(!paneCommandInvalidatesLayout(.leave_tab_mode));
    try std.testing.expect(!paneCommandInvalidatesLayout(.scroll_line_up));
    try std.testing.expect(!paneCommandInvalidatesLayout(.rename_tab));
}

test "client style replay resets the cached table at style zero" {
    var styles = ClientStyles.init();
    var definition: [protocol.style_payload_len]u8 = @as([protocol.style_payload_len]u8, @splat(0));

    std.mem.writeInt(u16, definition[0..2], 1, .little);
    std.mem.writeInt(u32, definition[2..6], terminal_types.Color.indexed(1).raw, .little);
    try styles.define(&definition);
    std.mem.writeInt(u16, definition[0..2], 2, .little);
    std.mem.writeInt(u32, definition[2..6], terminal_types.Color.indexed(2).raw, .little);
    try styles.define(&definition);
    try std.testing.expectEqual(@as(u16, 3), styles.count);

    std.mem.writeInt(u16, definition[0..2], 0, .little);
    std.mem.writeInt(u32, definition[2..6], terminal_types.Color.terminal_default.raw, .little);
    try styles.define(&definition);
    try std.testing.expectEqual(@as(u16, 1), styles.count);

    std.mem.writeInt(u16, definition[0..2], 2, .little);
    try std.testing.expectError(error.InvalidStyleMessage, styles.define(&definition));
}

test "SGR mouse wheel becomes negotiated scrollback commands" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1b[<64;12;5M\x1b[<65;12;5M",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 2), commands.len);
    try std.testing.expectEqual(protocol.Command.scroll_up, commands.front());
    commands.pop();
    try std.testing.expectEqual(protocol.Command.scroll_down, commands.front());
}

test "drawn status tab bounds follow indicators clipping and status placement" {
    var hits: StatusTabHits = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .status_tabs = &hits,
    };
    var tabs: protocol.TabState = .{ .count = 3, .active = 0 };
    tabs.setName(0, "shell");
    tabs.setName(1, "editor");
    tabs.setName(2, "logs");
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const wide: std.posix.winsize = .{ .col = 160, .row = 24, .xpixel = 0, .ypixel = 0 };
    try drawStatus(&output.writer, wide, "work", &input_state, tabs, &theme_config.builtin);
    try std.testing.expectEqual(@as(usize, 3), hits.count);
    // These are the actual label cells after the mode badge and separators.
    try std.testing.expectEqual(@as(?u8, 0), hits.tabAt(71));
    try std.testing.expectEqual(@as(?u8, 0), hits.tabAt(79));
    try std.testing.expectEqual(@as(?u8, 1), hits.tabAt(83));
    try std.testing.expectEqual(@as(?u8, 2), hits.tabAt(96));
    try std.testing.expectEqual(@as(?u8, null), hits.tabAt(80));
    try std.testing.expectEqual(@as(?u8, null), hits.tabAt(1));
    tabs.setActivity(1, true);
    tabs.setHiddenPopups(1, true);
    output.clearRetainingCapacity();
    try drawStatus(&output.writer, wide, "work", &input_state, tabs, &theme_config.builtin);
    try std.testing.expectEqual(@as(?u8, 1), hits.tabAt(94));
    try std.testing.expectEqual(@as(?u8, 2), hits.tabAt(98));
    input_state.status_position = .bottom;
    tabs.setActivity(1, false);
    tabs.setHiddenPopups(1, false);
    output.clearRetainingCapacity();
    try drawStatus(&output.writer, .{ .col = 40, .row = 18, .xpixel = 0, .ypixel = 0 }, "work", &input_state, tabs, &theme_config.builtin);
    try std.testing.expectEqual(@as(u16, 18), hits.row);
    try std.testing.expectEqual(@as(usize, 1), hits.count);
    try std.testing.expectEqual(@as(?u8, 0), hits.tabAt(22));
    try std.testing.expectEqual(@as(?u8, null), hits.tabAt(39));
    try std.testing.expectEqual(@as(?u8, null), hits.tabAt(83));
}

test "fragmented tab clicks commit selection and own their drag and release" {
    for ([_]config_module.StatusPosition{ .top, .bottom }) |position| {
        var hits: StatusTabHits = .{};
        var input_state: ClientInputState = .{
            .prefix_byte = 0x02,
            .tab_prefix_byte = 0x14,
            .pane_prefix_byte = 0x10,
            .status_tabs = &hits,
            .status_position = position,
            .command_mode = .tab,
            .chrome_cells_supported = true,
        };
        var tabs: protocol.TabState = .{ .count = 3, .active = 0 };
        tabs.setName(0, "shell");
        tabs.setName(1, "editor");
        tabs.setName(2, "logs");
        input_state.syncTabs(tabs);
        var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer output.deinit();
        try drawStatus(&output.writer, .{ .col = 160, .row = 24, .xpixel = 0, .ypixel = 0 }, "work", &input_state, tabs, &theme_config.builtin);
        var outgoing: ByteQueue = .{};
        var commands: CommandQueue = .{};
        var decoder: MouseDecoder = .{};
        var detach = false;
        const capabilities = protocol.capability_scrollback | protocol.capability_named_tabs;
        const modes = terminal_types.modes.mouse_button_motion | terminal_types.modes.sgr_mouse;
        processClientInput("\x1b[<0;", &outgoing, &input_state, &detach, capabilities, modes, &commands, &decoder);
        var report: [96]u8 = undefined;
        const suffix = try std.fmt.bufPrint(&report, "{d};{d}M\x1b[<32;2;3M\x1b[<0;2;3m", .{ hits.spans[1].first + 1, hits.row });
        processClientInput(suffix, &outgoing, &input_state, &detach, capabilities, modes, &commands, &decoder);
        try std.testing.expectEqual(@as(usize, 0), outgoing.len);
        try std.testing.expectEqual(@as(usize, 2), commands.len);
        const selected = try protocol.commandMessage(commands.frontPayload());
        try std.testing.expectEqual(protocol.Command.select_tab, selected.kind);
        try std.testing.expectEqualSlices(u8, &.{1}, selected.argument);
        commands.pop();
        try std.testing.expectEqual(protocol.Command.leave_tab_mode, commands.front());
        try std.testing.expectEqual(ClientCommandMode.normal, input_state.command_mode);
        try std.testing.expectEqual(@as(u8, 1), input_state.active_tab);
        try std.testing.expectEqual(@as(u8, 1), input_state.tab_origin);
        // Mouse-aware content still receives ordinary clicks after release.
        processClientInput("\x1b[<0;2;3M", &outgoing, &input_state, &detach, capabilities, modes, &commands, &decoder);
        try std.testing.expectEqualStrings(if (position == .top) "\x1b[<0;2;2M" else "\x1b[<0;2;3M", outgoing.readSlice());
    }
}

test "status mouse events respect locked mode capabilities and a full queue" {
    var hits: StatusTabHits = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .status_tabs = &hits,
        .ui_extensions_supported = true,
    };
    var tabs: protocol.TabState = .{ .count = 2, .active = 0 };
    tabs.setName(0, "shell");
    tabs.setName(1, "logs");
    input_state.syncTabs(tabs);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStatus(&output.writer, .{ .col = 160, .row = 24, .xpixel = 0, .ypixel = 0 }, "work", &input_state, tabs, &theme_config.builtin);
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var decoder: MouseDecoder = .{};
    var detach = false;
    const capabilities = protocol.capability_scrollback | protocol.capability_named_tabs;
    var buffer: [64]u8 = undefined;
    const click = try std.fmt.bufPrint(&buffer, "\x1b[<0;{d};1M\x1b[<0;{d};1m", .{ hits.spans[1].first, hits.spans[1].first });
    input_state.command_mode = .locked;
    processClientInput(click, &outgoing, &input_state, &detach, capabilities, 0, &commands, &decoder);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    input_state.command_mode = .search;
    processClientInput("\x1b[<64;1;1M\x1b[<2;1;1M\x1b[<0;1;1M\x1b[<0;1;1m", &outgoing, &input_state, &detach, capabilities, 0, &commands, &decoder);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqual(ClientCommandMode.search, input_state.command_mode);
    processClientInput(click, &outgoing, &input_state, &detach, protocol.capability_scrollback, 0, &commands, &decoder);
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    while (commands.push(.focus_next)) {}
    processClientInput(click, &outgoing, &input_state, &detach, capabilities, 0, &commands, &decoder);
    try std.testing.expectEqual(ClientCommandMode.search, input_state.command_mode);
    try std.testing.expectEqual(@as(u8, 0), input_state.active_tab);
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
}

test "fragmented mouse reports are bounded and ordinary CSI input is preserved" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1b[<64;8",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    processClientInput(
        ";3M\x1b[A",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        0,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 1), commands.len);
    try std.testing.expectEqualSlices(u8, "\x1b[A", outgoing.readSlice());
}

test "alternate-screen wheel input becomes application cursor keys" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var detach = false;
    processClientInput(
        "\x1b[<64;8;3M",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        terminal_types.modes.alternate_screen | terminal_types.modes.application_cursor_keys,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, "\x1bOA\x1bOA\x1bOA", outgoing.readSlice());
}

test "inner mouse tracking receives its reports unchanged" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .status_position = .bottom,
    };
    var detach = false;
    const report = "\x1b[<64;8;3M";
    processClientInput(
        report,
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        terminal_types.modes.mouse_button | terminal_types.modes.sgr_mouse,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, report, outgoing.readSlice());
}

test "top status translates inner SGR mouse rows and owns its row" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .status_position = .top,
    };
    var detach = false;
    processClientInput(
        "\x1b[<0;8;3M\x1b[<0;8;1M",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback,
        terminal_types.modes.mouse_button | terminal_types.modes.sgr_mouse,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), commands.len);
    try std.testing.expectEqualSlices(u8, "\x1b[<0;8;2M", outgoing.readSlice());
}

test "negotiated mouse reports become bounded server geometry events" {
    var outgoing: ByteQueue = .{};
    var commands: CommandQueue = .{};
    var mouse_decoder: MouseDecoder = .{};
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .status_position = .top,
        .ui_extensions_supported = true,
    };
    var detach = false;
    processClientInput(
        "\x1b[<0;61;9M\x1b[<32;70;9M\x1b[<0;70;9m",
        &outgoing,
        &input_state,
        &detach,
        protocol.capability_scrollback | protocol.capability_multiple_panes,
        terminal_types.modes.mouse_button_motion | terminal_types.modes.sgr_mouse,
        &commands,
        &mouse_decoder,
    );
    try std.testing.expectEqual(@as(usize, 0), outgoing.len);
    try std.testing.expectEqual(@as(usize, 3), commands.len);

    var event = try protocol.mouseEvent(
        (try protocol.commandMessage(commands.frontPayload())).argument,
    );
    try std.testing.expectEqual(@as(u16, 0), event.button);
    try std.testing.expectEqual(@as(u16, 61), event.column);
    try std.testing.expectEqual(@as(u16, 8), event.row);
    try std.testing.expect(!event.release);
    commands.pop();

    event = try protocol.mouseEvent(
        (try protocol.commandMessage(commands.frontPayload())).argument,
    );
    try std.testing.expectEqual(@as(u16, 32), event.button);
    try std.testing.expectEqual(@as(u16, 70), event.column);
    commands.pop();

    event = try protocol.mouseEvent(
        (try protocol.commandMessage(commands.frontPayload())).argument,
    );
    try std.testing.expect(event.release);
}

test "mouse motion coalescing preserves press and release under queue pressure" {
    var commands: CommandQueue = .{};
    for (0..30) |_| try std.testing.expect(commands.push(.focus_next));
    try std.testing.expect(commands.pushMouseEvent(.{
        .button = 0,
        .column = 40,
        .row = 10,
        .release = false,
    }));
    try std.testing.expect(commands.pushMouseEvent(.{
        .button = 32,
        .column = 45,
        .row = 10,
        .release = false,
    }));
    try std.testing.expect(commands.pushMouseEvent(.{
        .button = 32,
        .column = 50,
        .row = 10,
        .release = false,
    }));
    try std.testing.expect(commands.pushMouseEvent(.{
        .button = 0,
        .column = 50,
        .row = 10,
        .release = true,
    }));
    try std.testing.expectEqual(@as(usize, 32), commands.len);
    const last_index = (commands.head + commands.len - 1) % commands.values.len;
    const final_event = try protocol.mouseEvent(
        commands.values[last_index].bytes[1..commands.values[last_index].len],
    );
    try std.testing.expect(final_event.release);
    try std.testing.expectEqual(@as(u16, 50), final_event.column);
}

test "client terminal modes select scrollback or inner application mouse ownership" {
    var state: ClientModeState = .{};
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try state.update(&output.writer, true, false, 0);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "\x1b[?1000h") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "\x1b[?1006h") != null);

    output.clearRetainingCapacity();
    try state.update(
        &output.writer,
        true,
        false,
        terminal_types.modes.application_cursor_keys |
            terminal_types.modes.application_keypad |
            terminal_types.modes.bracketed_paste |
            terminal_types.modes.mouse_button_motion,
    );
    const bytes = output.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1h") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b=") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?2004h") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[?1002h") != null);

    output.clearRetainingCapacity();
    try state.update(&output.writer, true, true, 0);
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[?1002h",
    ) != null);

    output.clearRetainingCapacity();
    try state.update(
        &output.writer,
        true,
        true,
        @as(u16, 9) << terminal_types.modes.keyboard_shift,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[=9u",
    ) != null);
}

test "mouse drag moves a tiled split boundary exactly" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(1, 1);
    const second = try session.createPane(1, 1);
    session.initActiveTab(first);
    try session.activeLayout().split(first, second, .vertical);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        80,
        23,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{ .col = 80, .row = 24, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    var client: AttachedClient = .{
        .fd = -1,
        .ui_extensions = true,
        .native_clipboard = true,
    };

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 40, .row = 10, .release = false },
        3,
    );
    try std.testing.expect(client.mouse_drag != null);
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = 51, .row = 10, .release = false },
        3,
    );
    // Motion previews the frame without resizing either PTY-backed grid.
    try std.testing.expectEqual(@as(usize, 38), session.pane(first).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 38), session.pane(second).?.screen.cols);
    try std.testing.expect(client.mouse_drag_needs_commit);
    const frame = compositor.layoutFrame(session.activeLayout(), 80, 23);
    try std.testing.expectEqual(@as(usize, 51), frame.placement(first).?.rect.width);
    try std.testing.expectEqual(@as(usize, 29), frame.placement(second).?.rect.width);

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 51, .row = 10, .release = true },
        3,
    );
    try std.testing.expect(client.mouse_drag == null);
    try std.testing.expect(!client.mouse_drag_needs_commit);
    try std.testing.expectEqual(@as(usize, 49), session.pane(first).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 27), session.pane(second).?.screen.cols);
}

test "native mouse drag highlights and copies pane text" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(1, 1);
    session.initActiveTab(pane_id);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        12,
        5,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{ .col = 12, .row = 6, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    session.pane(pane_id).?.feed("alpha beta");
    var client: AttachedClient = .{
        .fd = -1,
        .ui_extensions = true,
        .native_clipboard = true,
    };

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 2, .row = 2, .release = false },
        3,
    );
    try std.testing.expectEqual(pane_id, client.mouse_selection_pane.?);
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = 6, .row = 2, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 6, .row = 2, .release = true },
        3,
    );

    try std.testing.expect(client.mouse_selection_pane == null);
    try std.testing.expectEqualStrings("alpha", client.clipboard_bytes[0..client.clipboard_len]);
    compositor.compose(&session, session.activeLayout());
    const composed = compositor.screen.row(1);
    for (1..6) |column|
        try std.testing.expect(
            composed[column].flags & terminal_types.Cell.Flag.ui_selection != 0,
        );
    try std.testing.expect(
        composed[6].flags & terminal_types.Cell.Flag.ui_selection == 0,
    );
}

test "mouse wheel extends a native selection beyond the pane viewport" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(1, 1);
    session.initActiveTab(pane_id);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        12,
        5,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{ .col = 12, .row = 6, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    session.pane(pane_id).?.feed("line0\r\nline1\r\nline2\r\nline3\r\nline4");
    const target = mouseTargetForPane(&session, &compositor, pane_id).?;
    try std.testing.expectEqual(@as(usize, 3), target.content.height);
    var client: AttachedClient = .{
        .fd = -1,
        .ui_extensions = true,
        .native_clipboard = true,
    };
    const column: u16 = @intCast(target.content.x + 1);
    const top_row: u16 = @intCast(target.content.y + 1);
    const bottom_row: u16 = @intCast(target.content.y + target.content.height);

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = bottom_row, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = column, .row = top_row, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 64, .column = column, .row = top_row, .release = false },
        3,
    );
    try std.testing.expectEqual(@as(usize, 2), session.pane(pane_id).?.screen.viewOffset());
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = top_row, .release = true },
        3,
    );

    try std.testing.expectEqualStrings(
        "line0\nline1\nline2\nline3\nl",
        client.clipboard_bytes[0..client.clipboard_len],
    );

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = top_row, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = column, .row = bottom_row, .release = false },
        3,
    );
    try std.testing.expectEqual(
        SelectionScrollDirection.down,
        client.selection_auto_scroll.?.direction,
    );
    try std.testing.expect(advanceMouseSelection(&session, &compositor, &client));
    try std.testing.expectEqual(@as(usize, 1), session.pane(pane_id).?.screen.viewOffset());
    try std.testing.expect(advanceMouseSelection(&session, &compositor, &client));
    try std.testing.expectEqual(@as(usize, 0), session.pane(pane_id).?.screen.viewOffset());
    try std.testing.expect(client.selection_auto_scroll == null);
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = bottom_row, .release = true },
        3,
    );
    try std.testing.expectEqualStrings(
        "line0\nline1\nline2\nline3\nl",
        client.clipboard_bytes[0..client.clipboard_len],
    );
}

test "holding a native selection at the pane edge scrolls one row per tick" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(1, 1);
    session.initActiveTab(pane_id);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        12,
        5,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{ .col = 12, .row = 6, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    session.pane(pane_id).?.feed("line0\r\nline1\r\nline2\r\nline3\r\nline4");
    const target = mouseTargetForPane(&session, &compositor, pane_id).?;
    var client: AttachedClient = .{
        .fd = -1,
        .ui_extensions = true,
        .native_clipboard = true,
    };
    const column: u16 = @intCast(target.content.x + 1);
    const top_row: u16 = @intCast(target.content.y + 1);
    const bottom_row: u16 = @intCast(target.content.y + target.content.height);

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = bottom_row, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = column, .row = top_row, .release = false },
        3,
    );
    try std.testing.expectEqual(
        SelectionScrollDirection.up,
        client.selection_auto_scroll.?.direction,
    );
    try std.testing.expect(advanceMouseSelection(&session, &compositor, &client));
    try std.testing.expectEqual(@as(usize, 1), session.pane(pane_id).?.screen.viewOffset());
    try std.testing.expect(advanceMouseSelection(&session, &compositor, &client));
    try std.testing.expectEqual(@as(usize, 2), session.pane(pane_id).?.screen.viewOffset());
    try std.testing.expect(client.selection_auto_scroll == null);

    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = column, .row = top_row, .release = true },
        3,
    );
    try std.testing.expectEqualStrings(
        "line0\nline1\nline2\nline3\nl",
        client.clipboard_bytes[0..client.clipboard_len],
    );
}

test "popup sides resize while popup corners move the frame" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(1, 1);
    const popup = try session.createPane(1, 1);
    session.initActiveTab(tiled);
    try session.addPopup(popup);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        60,
        20,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{ .col = 60, .row = 21, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    var client: AttachedClient = .{ .fd = -1, .ui_extensions = true };

    // The default popup is x=15..44, y=5..14. Drag its right side five cells.
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 45, .row = 9, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = 50, .row = 9, .release = false },
        3,
    );
    try std.testing.expectEqual(@as(usize, 28), session.pane(popup).?.screen.cols);
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 50, .row = 9, .release = true },
        3,
    );
    try std.testing.expectEqual(@as(usize, 33), session.pane(popup).?.screen.cols);
    var frame = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        60,
        20,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 15, .y = 5, .width = 35, .height = 10 },
        frame.placement(popup).?.rect,
    );

    // A corner is a move handle, preserving the resized dimensions.
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 16, .row = 6, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = 6, .row = 2, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 6, .row = 2, .release = true },
        3,
    );
    frame = compositor.popupFrame(
        session.activePopups(),
        session.activePopupGeometries(),
        session.activePopup(),
        60,
        20,
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 5, .y = 1, .width = 35, .height = 10 },
        frame.placement(popup).?.rect,
    );
}

test "mouse drag previews are rate limited independently of final commit" {
    var client: AttachedClient = .{ .fd = -1 };
    var previews: usize = 0;
    for (0..1000) |millisecond| {
        if (client.mousePreviewDueAt(millisecond * std.time.ns_per_ms)) previews += 1;
    }
    try std.testing.expectEqual(@as(usize, 31), previews);
    try std.testing.expect(client.mousePreviewDueAt(1));
}

test "popup resize edges enforce framed minimum dimensions" {
    const rect: model.Rect = .{ .x = 10, .y = 5, .width = 20, .height = 10 };
    try std.testing.expectEqual(
        model.Rect{ .x = 27, .y = 5, .width = 3, .height = 10 },
        resizedPopupRect(rect, .left, 29, 80, 30),
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 10, .y = 5, .width = 3, .height = 10 },
        resizedPopupRect(rect, .right, 10, 80, 30),
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 10, .y = 12, .width = 20, .height = 3 },
        resizedPopupRect(rect, .up, 14, 80, 30),
    );
    try std.testing.expectEqual(
        model.Rect{ .x = 10, .y = 5, .width = 20, .height = 3 },
        resizedPopupRect(rect, .down, 5, 80, 30),
    );
}

test "mouse events inside pane content retain application-local coordinates" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(1, 1);
    session.initActiveTab(pane_id);
    session.pane(pane_id).?.feed("\x1b[?1002;1006h");

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        20,
        10,
        .full,
    );
    defer compositor.deinit();
    var input: ByteQueue = .{};
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    try runtimes.append(std.testing.allocator, .{
        .pane_id = pane_id,
        .master = -1,
        .child_pid = 0,
        .input = &input,
    });
    const outer: std.posix.winsize = .{ .col = 20, .row = 11, .xpixel = 0, .ypixel = 0 };
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
    var client: AttachedClient = .{
        .fd = -1,
        .ui_extensions = true,
        .native_clipboard = true,
    };
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 6, .row = 5, .release = false },
        3,
    );
    try std.testing.expectEqualSlices(u8, "\x1b[<0;5;4M", input.readSlice());
    try std.testing.expect(client.mouse_selection_pane == null);
    input.consume(input.len);
    try std.testing.expectEqual(pane_id, client.mouse_forward_pane.?);
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 32, .column = 1, .row = 0, .release = false },
        3,
    );
    try handleMouseEvent(
        &session,
        &compositor,
        &runtimes,
        &client,
        outer,
        .{ .button = 0, .column = 1, .row = 0, .release = true },
        3,
    );
    try std.testing.expectEqualSlices(
        u8,
        "\x1b[<32;1;1M\x1b[<0;1;1m",
        input.readSlice(),
    );
    try std.testing.expect(client.mouse_forward_pane == null);
}

test "status renders every tab and highlights the active tab" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var tabs: protocol.TabState = .{ .count = 3, .active = 1 };
    tabs.setName(0, "shell");
    tabs.setName(1, "editor");
    tabs.setName(2, "logs");
    try drawStatus(
        &output.writer,
        .{ .col = 120, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    const bytes = output.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[1;1HMNF:work") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[1;38H") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, defaults.status.clock_icon) != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, " NORMAL  ") != null);
    try std.testing.expectEqual(
        @as(usize, 3),
        std.mem.count(u8, bytes, defaults.status.tab_separator),
    );
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[38;2;255;63;159m") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b[38;2;99;119;165m") != null);
    const mode_index = std.mem.indexOf(u8, bytes, " NORMAL ") orelse
        return error.TestExpectedEqual;
    const separator_index = std.mem.indexOf(u8, bytes, defaults.status.tab_separator) orelse
        return error.TestExpectedEqual;
    const first = std.mem.indexOf(u8, bytes, "shell ") orelse
        return error.TestExpectedEqual;
    const second = std.mem.indexOf(u8, bytes, "editor ") orelse
        return error.TestExpectedEqual;
    const third = std.mem.indexOf(u8, bytes, "logs ") orelse
        return error.TestExpectedEqual;
    try std.testing.expect(mode_index < separator_index and separator_index < first);
    try std.testing.expect(first < second and second < third);
    try std.testing.expect(std.mem.indexOf(
        u8,
        bytes,
        "\x1b[48;2;30;144;255m\x1b[38;2;8;7;19m NORMAL  ",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        bytes,
        "\x1b[48;2;30;144;255m\x1b[38;2;8;7;19m 2 " ++
            "\x1b[38;2;255;240;229meditor ",
    ) != null);
}

test "center status content expands evenly around the terminal midpoint" {
    const input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var tabs: protocol.TabState = .{ .count = 1, .active = 0 };
    tabs.setName(0, "shell");
    try std.testing.expectEqual(
        @as(usize, 22),
        statusCenterColumns(&input_state, &tabs),
    );

    tabs.count = 3;
    tabs.active = 1;
    tabs.setName(1, "editor");
    tabs.setName(2, "logs");
    try std.testing.expectEqual(
        @as(usize, 46),
        statusCenterColumns(&input_state, &tabs),
    );
}

test "status marks tabs whose popup layer is hidden" {
    const input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var tabs: protocol.TabState = .{ .count = 2, .active = 0 };
    tabs.setName(0, "shell");
    tabs.setName(1, "logs");
    tabs.setHiddenPopups(1, true);
    try std.testing.expectEqual(
        @as(usize, 35),
        statusCenterColumns(&input_state, &tabs),
    );

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStatus(
        &output.writer,
        .{ .col = 160, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    const bytes = output.writer.buffered();
    const logs = std.mem.indexOf(u8, bytes, "logs ") orelse return error.TestExpectedEqual;
    const popup = std.mem.indexOf(u8, bytes, hidden_popup_indicator) orelse
        return error.TestExpectedEqual;
    try std.testing.expect(logs < popup);
}

test "status marks activity only on background tabs" {
    const input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var tabs: protocol.TabState = .{ .count = 2, .active = 0 };
    tabs.setName(0, "shell");
    tabs.setName(1, "logs");
    tabs.setActivity(1, true);
    try std.testing.expectEqual(
        @as(usize, 35),
        statusCenterColumns(&input_state, &tabs),
    );

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStatus(
        &output.writer,
        .{ .col = 160, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    const bytes = output.writer.buffered();
    const logs = std.mem.indexOf(u8, bytes, "logs ") orelse return error.TestExpectedEqual;
    const activity = std.mem.indexOf(u8, bytes, tab_activity_indicator) orelse
        return error.TestExpectedEqual;
    try std.testing.expect(logs < activity);
    try std.testing.expect(std.mem.indexOf(
        u8,
        bytes,
        "\x1b[38;2;255;113;56m" ++ tab_activity_indicator,
    ) != null);

    tabs.active = 1;
    try std.testing.expectEqual(
        @as(usize, 33),
        statusCenterColumns(&input_state, &tabs),
    );
}

test "status clock uses the requested long local format" {
    var buffer: [48]u8 = undefined;
    try std.testing.expectEqualStrings(
        "Saturday, 29 Aug 2026 19:31",
        formatStatusClockParts(&buffer, 6, 29, 7, 2026, 19, 31),
    );
}

test "status clock timer wakes once per minute" {
    const fd = try createStatusClockTimer();
    defer closeFd(fd);
    var timer: os.itimerspec = undefined;
    const result = os.timerfd_gettime(fd, &timer);
    try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
    try std.testing.expectEqual(@as(isize, 60), timer.it_interval.sec);
    try std.testing.expect(timer.it_value.sec >= 0 and timer.it_value.sec <= 60);
}

test "selection edge scroll timer stays disarmed until requested" {
    const fd = try createSelectionScrollTimer();
    defer closeFd(fd);
    var armed = false;
    var timer: os.itimerspec = undefined;

    var result = os.timerfd_gettime(fd, &timer);
    try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
    try std.testing.expectEqual(@as(isize, 0), timer.it_value.sec);
    try std.testing.expectEqual(@as(isize, 0), timer.it_value.nsec);

    try syncSelectionScrollTimer(fd, &armed, true);
    result = os.timerfd_gettime(fd, &timer);
    try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
    try std.testing.expect(armed);
    try std.testing.expectEqual(selection_scroll_interval_ns, timer.it_interval.nsec);
    try std.testing.expect(timer.it_value.sec == 0 and timer.it_value.nsec > 0);

    try syncSelectionScrollTimer(fd, &armed, false);
    result = os.timerfd_gettime(fd, &timer);
    try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
    try std.testing.expect(!armed);
    try std.testing.expectEqual(@as(isize, 0), timer.it_value.sec);
    try std.testing.expectEqual(@as(isize, 0), timer.it_value.nsec);
}

test "status highlights active tab and pane command modes" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
        .command_mode = .tab,
    };
    var tabs: protocol.TabState = .{ .count = 1, .active = 0 };
    tabs.setName(0, "shell");

    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;113;56m\x1b[38;2;8;7;19m TAB ",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;113;56m\x1b[38;2;8;7;19m 1 " ++
            "\x1b[38;2;255;240;229mshell ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .pane;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;66;232;255m\x1b[38;2;8;7;19m PANE 󰕮 ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .locked;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;63;159m\x1b[38;2;8;7;19m LOCKED 󰌾 ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .resize;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;209;102m\x1b[38;2;8;7;19m RESIZE ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .search;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;255;0m\x1b[38;2;8;7;19m SEARCH 󰹺 ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .rename_tab;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;209;102m\x1b[38;2;8;7;19m RENAME ",
    ) != null);

    output.clearRetainingCapacity();
    input_state.command_mode = .normal;
    input_state.session_prefix = true;
    try drawStatus(
        &output.writer,
        .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 },
        "work",
        &input_state,
        tabs,
        &theme_config.builtin,
    );
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "\x1b[48;2;255;63;159m\x1b[38;2;8;7;19m TMUX ",
    ) != null);
}

test "status position moves chrome and offsets content rows and cursor" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var input_state: ClientInputState = .{
        .prefix_byte = 0x02,
        .tab_prefix_byte = 0x14,
        .pane_prefix_byte = 0x10,
    };
    var tabs: protocol.TabState = .{ .count = 1, .active = 0 };
    tabs.setName(0, "shell");
    const size: std.posix.winsize = .{ .col = 60, .row = 24, .xpixel = 0, .ypixel = 0 };

    try drawStatus(&output.writer, size, "work", &input_state, tabs, &theme_config.builtin);
    try std.testing.expect(std.mem.startsWith(u8, output.writer.buffered(), "\x1b7\x1b[1;1H"));

    output.clearRetainingCapacity();
    input_state.status_position = .bottom;
    try drawStatus(&output.writer, size, "work", &input_state, tabs, &theme_config.builtin);
    try std.testing.expect(std.mem.startsWith(u8, output.writer.buffered(), "\x1b7\x1b[24;1H"));

    output.clearRetainingCapacity();
    var row: [8]u8 = undefined;
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 'T', .little);
    try drawRow(&output.writer, &row, &theme_config.builtin, 1);
    try std.testing.expect(std.mem.startsWith(u8, output.writer.buffered(), "\x1b[?25l\x1b[2;1H"));

    output.clearRetainingCapacity();
    const cursor = [_]u8{ 0, 0, 0, 0 };
    try drawCursor(&output.writer, &cursor, 1);
    try std.testing.expectEqualStrings("\x1b[2;1H\x1b[?25h", output.writer.buffered());
}

test "styled protocol rows render interned attributes and truecolor" {
    var styles = ClientStyles.init();
    var definition: [protocol.style_payload_len]u8 = @as([protocol.style_payload_len]u8, @splat(0));
    std.mem.writeInt(u16, definition[0..2], 1, .little);
    std.mem.writeInt(
        u32,
        definition[2..6],
        terminal_types.Color.rgb(12, 34, 56).raw,
        .little,
    );
    std.mem.writeInt(u32, definition[6..10], terminal_types.Color.indexed(4).raw, .little);
    std.mem.writeInt(u16, definition[10..12], terminal_types.Attribute.bold, .little);
    try styles.define(&definition);

    var row: [4 + protocol.styled_cell_len]u8 = @as([(4 + protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 'A', .little);
    std.mem.writeInt(u16, row[8..10], 1, .little);
    row[10] = 1;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;1;38;2;12;34;56;48;5;4mA\x1b[0m",
        output.writer.buffered(),
    );
}

test "styled rows skip wide continuation cells" {
    var styles = ClientStyles.init();
    var row: [4 + 3 * protocol.styled_cell_len]u8 =
        @as([(4 + 3 * protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 3, .little);
    std.mem.writeInt(u32, row[4..8], 0x754c, .little);
    row[10] = 2;
    std.mem.writeInt(u32, row[12..16], ' ', .little);
    row[18] = 0;
    std.mem.writeInt(u32, row[20..24], '|', .little);
    row[26] = 1;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);

    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "界|") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "界 |") == null);
}

test "styled rows re-anchor at pane frame transitions" {
    var styles = ClientStyles.init();
    var row: [4 + 3 * protocol.styled_cell_len]u8 =
        @as([(4 + 3 * protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 3, .little);
    const codepoints = [_]u32{ 'L', '|', 'R' };
    for (codepoints, 0..) |codepoint, column| {
        const offset = 4 + column * protocol.styled_cell_len;
        std.mem.writeInt(u32, row[offset..][0..4], codepoint, .little);
        row[offset + 6] = 1;
    }
    row[4 + protocol.styled_cell_len + 7] =
        terminal_types.Cell.Flag.ui_active_border;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);

    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "L\x1b[1;2H",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        output.writer.buffered(),
        "|\x1b[1;3H",
    ) != null);
}

test "chrome-only styled rows never replay application cells" {
    var styles = ClientStyles.init();
    var row: [4 + 5 * protocol.styled_cell_len]u8 =
        @as([(4 + 5 * protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 5, .little);
    const codepoints = [_]u32{ 'q', '|', 'x', '-', 'z' };
    for (codepoints, 0..) |codepoint, column| {
        const offset = 4 + column * protocol.styled_cell_len;
        std.mem.writeInt(u32, row[offset..][0..4], codepoint, .little);
        row[offset + 6] = 1;
    }
    row[4 + protocol.styled_cell_len + 7] =
        terminal_types.Cell.Flag.ui_active_border;
    row[4 + 3 * protocol.styled_cell_len + 7] =
        terminal_types.Cell.Flag.ui_active_border;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRowMode(
        &output.writer,
        &styles,
        &row,
        &theme_config.builtin,
        0,
        .pane,
        true,
    );
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;2H\x1b[0m" ++
            "\x1b[0;38;2;255;63;159m|" ++
            "\x1b[1;4H\x1b[0m" ++
            "\x1b[0;38;2;255;63;159m-\x1b[0m",
        output.writer.buffered(),
    );
}

test "focused title rows update the outer title and stay invisible to older clients" {
    var payload_buffer: [protocol.max_payload]u8 = undefined;
    const payload = encodeFocusedTitleRow(&payload_buffer, "vim — main.zig");
    try std.testing.expectEqual(
        protocol.focused_title_row,
        std.mem.readInt(u16, payload[0..2], .little),
    );

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try std.testing.expect(try drawFocusedTitleRow(&output.writer, payload));
    try std.testing.expectEqualStrings(
        "\x1b]2;vim — main.zig\x1b\\",
        output.writer.buffered(),
    );

    // The prior chrome-row renderer sees only zero-width cells and emits no
    // cursor movement or text, which keeps this additive protocol-v1 tunnel
    // safe when a new daemon serves the previous client.
    output.clearRetainingCapacity();
    const styles = ClientStyles.init();
    try drawStyledRowMode(
        &output.writer,
        &styles,
        payload,
        &theme_config.builtin,
        0,
        .normal,
        true,
    );
    try std.testing.expectEqual(@as(usize, 0), output.writer.buffered().len);

    var invalid_buffer = payload_buffer;
    std.mem.writeInt(u32, invalid_buffer[4..8], 0x1b, .little);
    try std.testing.expectError(
        error.InvalidTerminalTitleMessage,
        drawFocusedTitleRow(&output.writer, invalid_buffer[0..payload.len]),
    );
    try std.testing.expectEqual(@as(usize, 0), output.writer.buffered().len);
}

test "focused title delivery notices title and pane focus changes" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(8, 2);
    const second = try session.createPane(8, 2);
    session.initActiveTab(first);
    session.pane(first).?.feed("\x1b]2;fish\x07");

    var client: AttachedClient = .{ .fd = -1, .chrome_cells = true };
    try std.testing.expect(focusedTitlePending(&client, &session));
    client.focused_title_pane_sent = first;
    client.focused_title_revision_sent = session.paneConst(first).?.terminalTitleRevision();
    try std.testing.expect(!focusedTitlePending(&client, &session));

    try session.activeLayout().split(first, second, .vertical);
    try std.testing.expect(focusedTitlePending(&client, &session));
    client.focused_title_pane_sent = second;
    client.focused_title_revision_sent = session.paneConst(second).?.terminalTitleRevision();
    try std.testing.expect(!focusedTitlePending(&client, &session));

    session.pane(second).?.feed("\x1b]0;codex\x1b\\");
    try std.testing.expect(focusedTitlePending(&client, &session));
}

test "clipboard output uses standard OSC 52 base64" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeClipboard(&output.writer, "copy");
    try std.testing.expectEqualStrings("\x1b]52;c;Y29weQ==\x07", output.writer.buffered());
}

test "outer terminal relay accepts only default-color queries" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeTerminalQuery(
        &output.writer,
        terminal_types.Parser.TerminalQuery.default_foreground.sequence(),
    );
    try writeTerminalQuery(
        &output.writer,
        terminal_types.Parser.TerminalQuery.default_background.sequence(),
    );
    try std.testing.expectEqualStrings(
        "\x1b]10;?\x1b\\\x1b]11;?\x1b\\",
        output.writer.buffered(),
    );
    try std.testing.expectError(
        error.InvalidTerminalQueryMessage,
        writeTerminalQuery(&output.writer, "\x1b]52;?\x1b\\"),
    );
}

test "focused pane default-color queries cross the negotiated client protocol" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(4, 1);
    session.initActiveTab(pane_id);
    session.pane(pane_id).?.feed("\x1b]10;?\x1b\\\x1b]11;?\x1b\\");

    var packet: [protocol.max_packet]u8 = undefined;
    const pane = session.pane(pane_id).?;
    const foreground_query = pane.pendingTerminalQuery().?;
    const foreground_packet = try protocol.encode(
        &packet,
        .terminal_query,
        foreground_query.sequence(),
    );
    const foreground = try protocol.decode(foreground_packet);
    try std.testing.expectEqual(protocol.Kind.terminal_query, foreground.kind);
    try std.testing.expectEqualStrings("\x1b]10;?\x1b\\", foreground.payload);
    pane.consumeTerminalQuery(foreground_query);

    const background_query = pane.pendingTerminalQuery().?;
    const background_packet = try protocol.encode(
        &packet,
        .terminal_query,
        background_query.sequence(),
    );
    const background = try protocol.decode(background_packet);
    try std.testing.expectEqual(protocol.Kind.terminal_query, background.kind);
    try std.testing.expectEqualStrings("\x1b]11;?\x1b\\", background.payload);
    pane.consumeTerminalQuery(background_query);
    try std.testing.expectEqual(
        @as(?terminal_types.Parser.TerminalQuery, null),
        pane.pendingTerminalQuery(),
    );
}

test "legacy rows remain accepted by the current client" {
    var row: [8]u8 = undefined;
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 'L', .little);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawRow(&output.writer, &row, &theme_config.builtin, 0);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0mL\x1b[0m",
        output.writer.buffered(),
    );
}

test "styled compositor flags resolve the client-local active divider color" {
    var styles = ClientStyles.init();
    var row: [4 + protocol.styled_cell_len]u8 = @as([(4 + protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 0x258f, .little);
    row[10] = 1;
    row[11] = terminal_types.Cell.Flag.ui_active_divider;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;38;2;66;232;255m" ++
            "\xe2\x96\x8f\x1b[0m",
        output.writer.buffered(),
    );

    output.clearRetainingCapacity();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .tab);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;38;2;255;113;56m" ++
            "\xe2\x96\x8f\x1b[0m",
        output.writer.buffered(),
    );
}

test "search match flags resolve configurable highlight colors" {
    var styles = ClientStyles.init();
    var row: [4 + protocol.styled_cell_len]u8 = @as([(4 + protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 'A', .little);
    row[10] = 1;
    row[11] = terminal_types.Cell.Flag.ui_search_match;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;38;2;8;7;19;48;2;255;209;102mA\x1b[0m",
        output.writer.buffered(),
    );

    output.clearRetainingCapacity();
    row[11] = terminal_types.Cell.Flag.ui_search_current_match;
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;38;2;8;7;19;48;2;255;63;159mA\x1b[0m",
        output.writer.buffered(),
    );
}

test "native selection flags resolve the gray clipboard highlight" {
    var styles = ClientStyles.init();
    var row: [4 + protocol.styled_cell_len]u8 = @as([(4 + protocol.styled_cell_len)]u8, @splat(0));
    std.mem.writeInt(u16, row[0..2], 0, .little);
    std.mem.writeInt(u16, row[2..4], 1, .little);
    std.mem.writeInt(u32, row[4..8], 'A', .little);
    row[10] = 1;
    row[11] = terminal_types.Cell.Flag.ui_selection;

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try drawStyledRow(&output.writer, &styles, &row, &theme_config.builtin, 0, .normal);
    try std.testing.expectEqualStrings(
        "\x1b[?25l\x1b[1;1H" ++
            "\x1b[0m" ++
            "\x1b[0;38;2;255;240;229;48;2;74;74;74mA\x1b[0m",
        output.writer.buffered(),
    );
}

test "pane metadata flags resolve distinct active and inactive theme colors" {
    const active_title = paneBorderStyle(
        &theme_config.builtin,
        terminal_types.Cell.Flag.ui_active_border |
            terminal_types.Cell.Flag.ui_pane_title,
        .normal,
    );
    try std.testing.expectEqual(
        @as(u24, 0x82f1ff),
        active_title.foreground.rgbValue(),
    );

    const active_icon = paneBorderStyle(
        &theme_config.builtin,
        terminal_types.Cell.Flag.ui_active_border |
            terminal_types.Cell.Flag.ui_pane_title |
            terminal_types.Cell.Flag.ui_pane_scrollback,
        .normal,
    );
    try std.testing.expectEqual(
        @as(u24, 0xff3f9f),
        active_icon.foreground.rgbValue(),
    );

    const inactive_scrollback = paneBorderStyle(
        &theme_config.builtin,
        terminal_types.Cell.Flag.ui_inactive_border |
            terminal_types.Cell.Flag.ui_pane_scrollback,
        .normal,
    );
    try std.testing.expectEqual(
        @as(u24, 0x344a66),
        inactive_scrollback.foreground.rgbValue(),
    );
}

test "pane mode accents both the active tab and focused border" {
    try std.testing.expectEqual(
        theme_config.builtin.status_pane_mode_background,
        activeTabBackground(.pane, &theme_config.builtin),
    );
    const border = paneBorderStyle(
        &theme_config.builtin,
        terminal_types.Cell.Flag.ui_active_border,
        .pane,
    );
    try std.testing.expectEqual(
        @as(u24, 0xff3f9f),
        border.foreground.rgbValue(),
    );
}

test "search mode uses bright yellow for both active tab and focused border" {
    const tab_color = activeTabBackground(.search, &theme_config.builtin);
    try std.testing.expectEqual(@as(u8, 0xff), tab_color.r);
    try std.testing.expectEqual(@as(u8, 0xff), tab_color.g);
    try std.testing.expectEqual(@as(u8, 0x00), tab_color.b);
    const border = paneBorderStyle(
        &theme_config.builtin,
        terminal_types.Cell.Flag.ui_active_border,
        .search_prompt,
    );
    try std.testing.expectEqual(
        @as(u24, 0xffff00),
        border.foreground.rgbValue(),
    );
}

test "focused pane frame icon follows locked pane and scroll modes" {
    const original: u32 = 0xf489;
    const active_icon_flags = terminal_types.Cell.Flag.ui_active_border |
        terminal_types.Cell.Flag.ui_pane_title |
        terminal_types.Cell.Flag.ui_pane_scrollback;
    try std.testing.expectEqual(
        status_lock_icon_codepoint,
        paneFrameCodepoint(original, active_icon_flags, .locked),
    );
    try std.testing.expectEqual(
        status_pane_icon_codepoint,
        paneFrameCodepoint(original, active_icon_flags, .pane),
    );
    try std.testing.expectEqual(
        status_scroll_icon_codepoint,
        paneFrameCodepoint(original, active_icon_flags, .search),
    );
    try std.testing.expectEqual(
        original,
        paneFrameCodepoint(original, active_icon_flags, .normal),
    );
    try std.testing.expectEqual(
        original,
        paneFrameCodepoint(
            original,
            terminal_types.Cell.Flag.ui_inactive_border |
                terminal_types.Cell.Flag.ui_pane_title |
                terminal_types.Cell.Flag.ui_pane_scrollback,
            .pane,
        ),
    );
}

test "zoom chrome keeps its icon and only colors the frame outline" {
    const border_flags = terminal_types.Cell.Flag.ui_active_border |
        terminal_types.Cell.Flag.ui_pane_zoom;
    const icon_flags = border_flags |
        terminal_types.Cell.Flag.ui_pane_title |
        terminal_types.Cell.Flag.ui_pane_scrollback;
    try std.testing.expectEqual(
        status_zoom_icon_codepoint,
        paneFrameCodepoint(status_zoom_icon_codepoint, icon_flags, .search),
    );
    const border = paneBorderStyle(&theme_config.builtin, border_flags, .pane);
    try std.testing.expectEqual(
        @as(u24, 0xff3f9f),
        border.foreground.rgbValue(),
    );
    const title = paneBorderStyle(
        &theme_config.builtin,
        border_flags | terminal_types.Cell.Flag.ui_pane_title,
        .pane,
    );
    try std.testing.expectEqual(
        @as(u24, 0x82f1ff),
        title.foreground.rgbValue(),
    );
    const scrollback = paneBorderStyle(
        &theme_config.builtin,
        border_flags | terminal_types.Cell.Flag.ui_pane_scrollback,
        .search,
    );
    try std.testing.expectEqual(
        @as(u24, 0x68a9ff),
        scrollback.foreground.rgbValue(),
    );
}

test "pane layout resize updates every visible retained screen" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(1, 1);
    const second = try session.createPane(1, 1);
    var layout = model.Layout.init(first);
    try layout.split(first, second, .vertical);
    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        2,
        1,
        .dividers,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);

    try applyPaneLayout(
        &session,
        &layout,
        &compositor,
        &runtimes,
        .{ .col = 20, .row = 11, .xpixel = 0, .ypixel = 0 },
    );
    try std.testing.expectEqual(@as(usize, 10), session.pane(first).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 9), session.pane(second).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 10), session.pane(first).?.screen.rows);
    try std.testing.expectEqual(@as(usize, 20), compositor.screen.cols);
    try std.testing.expectEqual(@as(usize, 10), compositor.screen.rows);
}

test "full pane frames reserve border cells from PTY screens" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(1, 1);
    const second = try session.createPane(1, 1);
    var layout = model.Layout.init(first);
    try layout.split(first, second, .vertical);
    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        2,
        1,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);

    try applyPaneLayout(
        &session,
        &layout,
        &compositor,
        &runtimes,
        .{ .col = 20, .row = 11, .xpixel = 0, .ypixel = 0 },
    );
    try std.testing.expectEqual(@as(usize, 8), session.pane(first).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 8), session.pane(second).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 8), session.pane(first).?.screen.rows);
    try std.testing.expectEqual(@as(usize, 8), session.pane(second).?.screen.rows);
    try std.testing.expectEqual(@as(usize, 20), compositor.screen.cols);
    try std.testing.expectEqual(@as(usize, 10), compositor.screen.rows);
}

test "zoom resizes tiled and popup panes without changing stored geometry" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const left = try session.createPane(1, 1);
    const right = try session.createPane(1, 1);
    const popup = try session.createPane(1, 1);
    session.initActiveTab(left);
    try session.activeLayout().split(left, right, .vertical);
    try std.testing.expect(session.activeLayout().focusPane(left));
    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        2,
        1,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    const outer: std.posix.winsize = .{
        .col = 60,
        .row = 21,
        .xpixel = 0,
        .ypixel = 0,
    };

    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        outer,
    );
    try std.testing.expectEqual(@as(usize, 28), session.pane(left).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 28), session.pane(right).?.screen.cols);

    try std.testing.expect(session.togglePaneZoom());
    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        outer,
    );
    try std.testing.expectEqual(@as(usize, 58), session.pane(left).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 28), session.pane(right).?.screen.cols);
    try std.testing.expect(leavePaneZoomForNavigation(&session, .focus_right));
    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        outer,
    );
    try std.testing.expectEqual(@as(usize, 28), session.pane(left).?.screen.cols);

    try session.addPopup(popup);
    try std.testing.expect(session.togglePaneZoom());
    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        outer,
    );
    try std.testing.expectEqual(@as(usize, 58), session.pane(popup).?.screen.cols);
    try std.testing.expect(session.clearPaneZoom());
    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        outer,
    );
    try std.testing.expectEqual(@as(usize, 28), session.pane(popup).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 8), session.pane(popup).?.screen.rows);
}

test "attachment retains resize signals before the client event loop starts" {
    var attach_mask = try SignalMask.blockResize();
    defer attach_mask.restore();
    // A window-size change during terminal probing must survive until the
    // normal client signal handler exists, even though WINCH defaults to ignore.
    try std.posix.kill(@intCast(os.getpid()), .WINCH);
    var client_mask = try SignalMask.block(true, false);
    defer client_mask.restore();
    const signal_fd = try client_mask.source();
    defer closeFd(signal_fd);
    var resized = false;
    var terminate = false;
    try drainClientSignals(signal_fd, &resized, &terminate);
    try std.testing.expect(resized);
    try std.testing.expect(!terminate);
}

test "popup retained screens and real PTY follow changed attachment geometry" {
    var master: c_int = -1;
    var slave: c_int = -1;
    if (openpty(&master, &slave, null, null, null) < 0)
        return std.posix.unexpectedErrno(std.posix.errno(-1));
    defer closeFd(master);
    defer closeFd(slave);
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(1, 1);
    const popup = try session.createPane(1, 1);
    session.initActiveTab(tiled);
    try session.addPopup(popup);
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 80, 23, .full);
    defer compositor.deinit();
    var queue: ByteQueue = .{};
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);
    try runtimes.append(std.testing.allocator, .{
        .pane_id = popup,
        .master = master,
        .child_pid = 0,
        .input = &queue,
    });
    const sizes = [_]std.posix.winsize{
        .{ .col = 80, .row = 24, .xpixel = 0, .ypixel = 0 },
        .{ .col = 120, .row = 40, .xpixel = 0, .ypixel = 0 },
        .{ .col = 120, .row = 40, .xpixel = 1200, .ypixel = 800 },
        .{ .col = 60, .row = 18, .xpixel = 0, .ypixel = 0 },
    };
    const expected_sizes = [_]std.posix.winsize{
        .{ .col = 38, .row = 9, .xpixel = 0, .ypixel = 0 },
        .{ .col = 58, .row = 17, .xpixel = 0, .ypixel = 0 },
        .{ .col = 58, .row = 17, .xpixel = 580, .ypixel = 340 },
        .{ .col = 28, .row = 6, .xpixel = 0, .ypixel = 0 },
    };
    for (sizes, expected_sizes) |outer, expected| {
        try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, outer);
        var observed: std.posix.winsize = undefined;
        const result = os.ioctl(slave, os.T.IOCGWINSZ, @intFromPtr(&observed));
        try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
        try std.testing.expectEqualDeep(expected, observed);
        const pane = session.pane(popup).?;
        try std.testing.expectEqual(@as(usize, expected.col), pane.screen.cols);
        try std.testing.expectEqual(@as(usize, expected.row), pane.screen.rows);
        try std.testing.expectEqual(@as(usize, expected.col), pane.inactive_screen.cols);
        try std.testing.expectEqual(@as(usize, expected.row), pane.inactive_screen.rows);
        try std.testing.expectEqual(expected.col, runtimes.items[0].pty_cols);
        try std.testing.expectEqual(expected.row, runtimes.items[0].pty_rows);
    }
    // Geometry saved on a larger terminal must be clamped when the next
    // attachment is smaller, and the PTY must use that actual visible frame.
    try std.testing.expect(session.setActivePopupRect(popup, .{
        .x = 90,
        .y = 25,
        .width = 28,
        .height = 10,
    }));
    const smaller = sizes[sizes.len - 1];
    try applyPaneLayout(&session, session.activeLayout(), &compositor, &runtimes, smaller);
    const frame = compositor.popupFrame(session.activePopups(), session.activePopupGeometries(), session.activePopup(), compositor.screen.cols, compositor.screen.rows);
    const rect = frame.placement(popup).?.rect;
    try std.testing.expectEqual(@as(usize, 32), rect.x);
    try std.testing.expectEqual(@as(usize, 7), rect.y);
    try std.testing.expect(rect.x + rect.width <= smaller.col);
    try std.testing.expect(rect.y + rect.height <= smaller.row - 1);
    var observed: std.posix.winsize = undefined;
    const result = os.ioctl(slave, os.T.IOCGWINSZ, @intFromPtr(&observed));
    try std.testing.expectEqual(os.E.SUCCESS, os.errno(result));
    try std.testing.expectEqual(@as(u16, 26), observed.col);
    try std.testing.expectEqual(@as(u16, 8), observed.row);
}

test "popup layout sizes its PTY to the stepped frame interior" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(1, 1);
    const popup = try session.createPane(1, 1);
    session.initActiveTab(tiled);
    try session.addPopup(popup);
    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        2,
        1,
        .full,
    );
    defer compositor.deinit();
    var runtimes: std.ArrayList(PaneRuntime) = .empty;
    defer runtimes.deinit(std.testing.allocator);

    try applyPaneLayout(
        &session,
        session.activeLayout(),
        &compositor,
        &runtimes,
        .{ .col = 60, .row = 21, .xpixel = 0, .ypixel = 0 },
    );
    try std.testing.expectEqual(@as(usize, 28), session.pane(popup).?.screen.cols);
    try std.testing.expectEqual(@as(usize, 8), session.pane(popup).?.screen.rows);
    try std.testing.expectEqual(popup, session.focusedPane().?);
}

test "last tiled shell ends a workspace even while popups remain" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(1, 1);
    const popup = try session.createPane(1, 1);
    session.initActiveTab(tiled);
    try session.addPopup(popup);

    try std.testing.expect(isOnlyTiledPaneOfLastTab(&session, tiled));
    try std.testing.expect(!isOnlyTiledPaneOfLastTab(&session, popup));

    const second_tiled = try session.createPane(1, 1);
    try session.activeLayout().split(tiled, second_tiled, .vertical);
    try std.testing.expect(!isOnlyTiledPaneOfLastTab(&session, tiled));
    try std.testing.expect(!isOnlyTiledPaneOfLastTab(&session, second_tiled));
}

test "horizontal focus crosses tabs only after reaching the pane edge" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const left = try session.createPane(1, 1);
    session.initActiveTab(left);
    const right = try session.createPane(1, 1);
    try session.activeLayout().split(left, right, .vertical);
    const other_tab = try session.createPane(1, 1);
    try session.addTab(other_tab);
    try std.testing.expect(session.activateTab(0));

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        80,
        20,
        .full,
    );
    defer compositor.deinit();

    try std.testing.expectEqual(right, session.activeLayout().focused().?);
    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .left,
        .previous,
    ));
    try std.testing.expectEqual(@as(u8, 0), session.activeTabIndex());
    try std.testing.expectEqual(left, session.activeLayout().focused().?);

    try std.testing.expect(focusDirectionWithTabEdge(
        &session,
        &compositor,
        .left,
        .previous,
    ));
    try std.testing.expectEqual(@as(u8, 1), session.activeTabIndex());

    try std.testing.expect(session.activateTab(0));
    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .right,
        .next,
    ));
    try std.testing.expectEqual(right, session.activeLayout().focused().?);
    try std.testing.expect(focusDirectionWithTabEdge(
        &session,
        &compositor,
        .right,
        .next,
    ));
    try std.testing.expectEqual(@as(u8, 1), session.activeTabIndex());

    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .left,
        null,
    ));
    try std.testing.expectEqual(@as(u8, 1), session.activeTabIndex());
}

test "vertical focus pages popup layers without reaching tiled panes" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(1, 1);
    const first_popup = try session.createPane(1, 1);
    const second_popup = try session.createPane(1, 1);
    session.initActiveTab(tiled);
    try session.addPopup(first_popup);
    try session.addPopup(second_popup);

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        80,
        20,
        .full,
    );
    defer compositor.deinit();
    compositor.compose(&session, session.activeLayout());

    try std.testing.expectEqual(second_popup, session.focusedPane().?);
    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .up,
        null,
    ));
    try std.testing.expectEqual(first_popup, session.focusedPane().?);
    try std.testing.expectEqual(tiled, session.activeLayout().focused().?);
    try std.testing.expect(compositor.layout_dirty);

    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .left,
        .previous,
    ));
    try std.testing.expectEqual(first_popup, session.focusedPane().?);
    try std.testing.expect(!focusDirectionWithTabEdge(
        &session,
        &compositor,
        .down,
        null,
    ));
    try std.testing.expectEqual(second_popup, session.focusedPane().?);
    try std.testing.expectEqual(tiled, session.activeLayout().focused().?);
}

test "automatic split chooses the visually balanced available axis" {
    try std.testing.expectEqual(
        model.Axis.vertical,
        automaticSplitAxis(.{ .x = 0, .y = 0, .width = 80, .height = 24 }, 6).?,
    );
    try std.testing.expectEqual(
        model.Axis.horizontal,
        automaticSplitAxis(.{ .x = 0, .y = 0, .width = 38, .height = 24 }, 6).?,
    );
    try std.testing.expectEqual(
        model.Axis.horizontal,
        automaticSplitAxis(.{ .x = 0, .y = 0, .width = 5, .height = 24 }, 6).?,
    );
    try std.testing.expectEqual(
        model.Axis.vertical,
        automaticSplitAxis(.{ .x = 0, .y = 0, .width = 40, .height = 5 }, 6).?,
    );
    try std.testing.expectEqual(
        @as(?model.Axis, null),
        automaticSplitAxis(.{ .x = 0, .y = 0, .width = 5, .height = 5 }, 6),
    );
}

test "unmarked redraw bursts coalesce without starving continuous output" {
    var batch: OutputBatch = .{};
    try std.testing.expectEqual(@as(?u64, null), batch.pending(0));
    batch.note(100);
    const end = batch.deadline.?;
    batch.note(end - 1);
    try std.testing.expectEqual(end, batch.pending(end - 1).?);
    try std.testing.expectEqual(@as(?u64, null), batch.pending(end));
    batch.note(end);
    try std.testing.expectEqual(end + output_batch_interval_ns, batch.deadline.?);
}

test "application synchronized redraws wait for completion or an idle deadline" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(18, 8);
    session.initActiveTab(pane_id);
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 20, 10, .full);
    defer compositor.deinit();
    const pane = session.pane(pane_id).?;
    pane.feed("OLD");
    compositor.compose(&session, session.activeLayout());
    pane.feed("\x1b[?2026h\x1b[2J\x1b[H");
    const started: u64 = 100;
    const end = synchronizedPresentationDeadline(&session, &compositor, started).?;
    try std.testing.expectEqual(started + synchronized_output_timeout_ns, end);
    try std.testing.expectEqual(@as(u32, 'O'), compositor.screen.row(1)[1].codepoint);
    pane.feed("NEW");
    try std.testing.expectEqual(end, synchronizedPresentationDeadline(&session, &compositor, started + 10).?);
    pane.feed("\x1b[?2026l");
    try std.testing.expectEqual(@as(?u64, null), synchronizedPresentationDeadline(&session, &compositor, started + 20));
    compositor.compose(&session, session.activeLayout());
    try std.testing.expectEqual(@as(u32, 'N'), compositor.screen.row(1)[1].codepoint);
    pane.feed("\x1b[?2026h");
    const next_end = synchronizedPresentationDeadline(&session, &compositor, end).?;
    try std.testing.expectEqual(next_end, synchronizedPresentationDeadline(&session, &compositor, next_end - 1).?);
    try std.testing.expectEqual(@as(?u64, null), synchronizedPresentationDeadline(&session, &compositor, next_end));
    try std.testing.expect(!pane.parser.synchronized_output);
    // A deadline wakes epoll even with no file-descriptor activity.
    const epoll_fd = try createEpoll();
    defer closeFd(epoll_fd);
    var events: [1]os.epoll_event = undefined;
    try std.testing.expectEqual(@as(usize, 0), try waitEpollUntil(epoll_fd, &events, monotonicNanoseconds().? + std.time.ns_per_ms));
}

test "notifications from background panes cross the client socket once despite backpressure" {
    var sockets: [2]i32 = undefined;
    const result = os.socketpair(os.AF.UNIX, os.SOCK.SEQPACKET | os.SOCK.NONBLOCK | os.SOCK.CLOEXEC, 0, &sockets);
    if (os.errno(result) != .SUCCESS) return std.posix.unexpectedErrno(os.errno(result));
    defer closeFd(sockets[1]);
    const send_buffer: c_int = 4096;
    try std.posix.setsockopt(sockets[0], os.SOL.SOCKET, os.SO.SNDBUF, std.mem.asBytes(&send_buffer));
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const first = try session.createPane(6, 2);
    session.initActiveTab(first);
    const background = try session.createPane(6, 2);
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 8, 4, .full);
    defer compositor.deinit();
    compositor.compose(&session, session.activeLayout());
    var client: ?AttachedClient = .{
        .fd = sockets[0],
        .view = try render.ClientView.init(std.testing.allocator, 4),
        .hello_received = true,
        .ready_sent = true,
        .ui_extensions_v2 = true,
        .terminal_notifications = true,
    };
    defer client.?.deinit();
    const pane = session.pane(background).?;
    pane.feed("\x1b]9;Approval requested\x07\x07\x1b]9;Turn complete\x1b\\");
    collectPaneNotifications(pane, &client);
    try std.testing.expectEqual(@as(usize, 3), client.?.notifications.len);
    try std.testing.expectEqual(@as(usize, 0), pane.parser.notifications.len);
    _ = session.removePane(background); // Events survive the originating pane's exit.

    var dimensions_buffer: [4]u8 = undefined;
    const dimensions = protocol.dimensionsPayload(&dimensions_buffer, 8, 5);
    while (try sendMessage(sockets[0], .ready, dimensions) == .sent) {}
    try std.testing.expectEqual(FlushResult.blocked, try flushClient(&client.?, &compositor, 0, &session, false, 0));
    try std.testing.expectEqual(@as(usize, 3), client.?.notifications.len);

    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var styles = ClientStyles.init();
    var input_state: ClientInputState = .{ .prefix_byte = 0x02, .tab_prefix_byte = 0x14, .pane_prefix_byte = 0x10 };
    var capabilities: u8 = 0;
    var modes: u16 = 0;
    var tabs: protocol.TabState = .{ .count = 1, .active = 0 };
    var graphics = false;
    var geometry: ?std.posix.winsize = null;
    var presentation: ClientPresentation = .{};
    var completed = false;
    for (0..32) |_| {
        _ = try drainServerMessages(sockets[1], &output.writer, &styles, &theme_config.builtin, &capabilities, &modes, &tabs, .{ .col = 8, .row = 5, .xpixel = 0, .ypixel = 0 }, "test", &input_state, false, &graphics, &geometry, &presentation);
        const flushed = try flushClient(&client.?, &compositor, 0, &session, false, 0);
        try std.testing.expect(flushed == .complete or flushed == .blocked);
        if (flushed == .complete) {
            _ = try drainServerMessages(sockets[1], &output.writer, &styles, &theme_config.builtin, &capabilities, &modes, &tabs, .{ .col = 8, .row = 5, .xpixel = 0, .ypixel = 0 }, "test", &input_state, false, &graphics, &geometry, &presentation);
            completed = true;
            break;
        }
    }
    try std.testing.expect(completed);
    try std.testing.expect(input_state.terminal_notifications_supported);
    try std.testing.expectEqual(@as(usize, 0), client.?.notifications.len);
    const expected = "\x1b]9;Approval requested\x1b\\\x07\x1b]9;Turn complete\x1b\\";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, output.writer.buffered(), expected));
}

test "detached and legacy attachments discard notifications" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(4, 2);
    const pane = session.pane(pane_id).?;
    var client: ?AttachedClient = null;
    pane.feed("\x1b]9;detached\x07\x07");
    collectPaneNotifications(pane, &client);
    try std.testing.expectEqual(@as(usize, 0), pane.parser.notifications.len);
    client = .{ .fd = -1 };
    pane.feed("\x1b]9;legacy\x07\x07");
    collectPaneNotifications(pane, &client);
    try std.testing.expectEqual(@as(usize, 0), client.?.notifications.len);
    try std.testing.expectEqual(@as(usize, 0), pane.parser.notifications.len);
    client.?.terminal_notifications = true;
    pane.feed("\x1b]9;new\x07");
    collectPaneNotifications(pane, &client);
    try std.testing.expectEqualStrings("new", client.?.notifications.pending().?.text);
}

test "text and graphics remain one presentation across socket backpressure" {
    var sockets: [2]i32 = undefined;
    const result = os.socketpair(os.AF.UNIX, os.SOCK.SEQPACKET | os.SOCK.NONBLOCK | os.SOCK.CLOEXEC, 0, &sockets);
    if (os.errno(result) != .SUCCESS) return std.posix.unexpectedErrno(os.errno(result));
    defer closeFd(sockets[1]);
    const send_buffer: c_int = 8192;
    try std.posix.setsockopt(sockets[0], os.SOL.SOCKET, os.SO.SNDBUF, std.mem.asBytes(&send_buffer));
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(78, 78);
    session.initActiveTab(pane_id);
    session.pane(pane_id).?.feed("TEXT\x1b_Ga=T,f=32,s=9,v=18,c=1,r=1,o=z,m=0;AAAA\x1b\\");
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 80, 80, .full);
    defer compositor.deinit();
    compositor.compose(&session, session.activeLayout());
    var client: AttachedClient = .{
        .fd = sockets[0],
        .view = try render.ClientView.init(std.testing.allocator, 80),
        .hello_received = true,
        .ready_sent = true,
        .styled_cells = true,
        .scrollback = true,
        .terminal_modes = true,
        .kitty_graphics = true,
    };
    defer client.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var styles = ClientStyles.init();
    var input_state: ClientInputState = .{ .prefix_byte = 0x02, .tab_prefix_byte = 0x14, .pane_prefix_byte = 0x10 };
    var capabilities: u8 = 0;
    var modes: u16 = 0;
    var tabs: protocol.TabState = .{ .count = 1, .active = 0 };
    var graphics = true;
    var geometry: ?std.posix.winsize = null;
    var presentation: ClientPresentation = .{};
    var blocked_batches: usize = 0;
    var completed = false;
    for (0..128) |_| {
        const flushed = try flushClient(&client, &compositor, 0, &session, false, 0);
        try std.testing.expect(flushed == .complete or flushed == .blocked);
        try std.testing.expectEqual(@as(?u8, null), try drainServerMessages(sockets[1], &output.writer, &styles, &theme_config.builtin, &capabilities, &modes, &tabs, .{ .col = 80, .row = 81, .xpixel = 0, .ypixel = 0 }, "test", &input_state, true, &graphics, &geometry, &presentation));
        try presentation.finishBatch(&output.writer);
        if (flushed == .blocked) {
            blocked_batches += 1;
            try std.testing.expect(presentation.active);
            try std.testing.expect(presentation.frame_open);
            try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, output.writer.buffered(), "\x1b[?2026l"));
        } else {
            completed = true;
            break;
        }
    }
    try std.testing.expect(completed);
    try std.testing.expect(blocked_batches != 0);
    try std.testing.expect(!presentation.active);
    const bytes = output.writer.buffered();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?2026h"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "\x1b[?2026l"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "TEXT") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\x1b_Ga=T") != null);
    // Completed, idle sessions do not emit another presentation.
    const length = bytes.len;
    try std.testing.expectEqual(FlushResult.complete, try flushClient(&client, &compositor, 0, &session, false, 0));
    _ = try drainServerMessages(sockets[1], &output.writer, &styles, &theme_config.builtin, &capabilities, &modes, &tabs, .{ .col = 80, .row = 81, .xpixel = 0, .ypixel = 0 }, "test", &input_state, true, &graphics, &geometry, &presentation);
    try presentation.finishBatch(&output.writer);
    try std.testing.expectEqual(length, output.writer.buffered().len);
}

test "outer synchronized presentation releases an unfinished graphics frame" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    var presentation: ClientPresentation = .{};
    try presentation.begin(&output.writer);
    presentation.graphics_open = true;
    const end = presentation.deadline.?;
    try presentation.finishBatch(&output.writer);
    try presentation.expire(&output.writer, end - 1);
    try std.testing.expect(presentation.active);
    try presentation.expire(&output.writer, end);
    try std.testing.expect(!presentation.active);
    try std.testing.expectEqualStrings("\x1b[?2026h\x1b[?2026l", output.writer.buffered());
}

test "popups preserve uncovered graphics and suppress complete overlapping images" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const tiled = try session.createPane(78, 28);
    const popup = try session.createPane(18, 8);
    session.initActiveTab(tiled);
    try session.addPopup(popup);
    try std.testing.expect(session.setActivePopupRect(popup, .{ .x = 20, .y = 8, .width = 20, .height = 10 }));
    const pane = session.pane(tiled).?;
    pane.feed("\x1b_Ga=T,f=32,s=9,v=18,c=2,r=2,o=z,m=0;AAAA\x1b\\");
    pane.screen.setCursor(8, 22);
    pane.feed("\x1b_Ga=T,f=32,s=9,v=18,c=2,r=2,o=z,m=1;BBBB\x1b\\\x1b_Gm=0;CCCC\x1b\\");
    session.pane(popup).?.feed("\x1b_Ga=T,f=32,s=9,v=18,c=1,r=1,o=z,m=0;DDDD\x1b\\");
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 80, 30, .full);
    defer compositor.deinit();
    var scratch: [terminal_types.graphics.max_control_string_bytes]u8 = undefined;
    const frame = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 2), graphicsCommandCount(&session, &frame));
    try std.testing.expect(std.mem.endsWith(u8, graphicsCommandAt(&session, &frame, 0, &scratch).?.body, "AAAA"));
    try std.testing.expect(std.mem.endsWith(u8, graphicsCommandAt(&session, &frame, 1, &scratch).?.body, "DDDD"));
    const revision = graphicsCompositionRevision(&session, &compositor);
    try std.testing.expect(session.setActivePopupRect(popup, .{ .x = 1, .y = 1, .width = 10, .height = 5 }));
    try std.testing.expect(revision != graphicsCompositionRevision(&session, &compositor));
    const moved = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 3), graphicsCommandCount(&session, &moved));
    try std.testing.expect(std.mem.endsWith(u8, graphicsCommandAt(&session, &moved, 0, &scratch).?.body, "BBBB"));
    try std.testing.expect(!graphicsCommandAt(&session, &moved, 1, &scratch).?.first);
    try std.testing.expect(std.mem.endsWith(u8, graphicsCommandAt(&session, &moved, 1, &scratch).?.body, "CCCC"));
    try std.testing.expect(session.togglePopupLayer());
    const hidden = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 3), graphicsCommandCount(&session, &hidden));
    try std.testing.expect(std.mem.endsWith(u8, graphicsCommandAt(&session, &hidden, 0, &scratch).?.body, "AAAA"));
}

test "Kitty graphics composition translates pane-local cursor anchors" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const pane_id = try session.createPane(18, 8);
    session.initActiveTab(pane_id);
    const pane = session.pane(pane_id).?;
    pane.screen.setCursor(2, 3);
    pane.feed("\x1b_Ga=T,f=32,s=9,v=18,c=1,r=1,o=z,m=0;AAAA\x1b\\");

    var compositor = try compositor_module.Compositor.init(
        std.testing.allocator,
        20,
        10,
        .full,
    );
    defer compositor.deinit();
    var scratch: [terminal_types.graphics.max_control_string_bytes]u8 = undefined;
    const frame = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 1), graphicsCommandCount(&session, &frame));
    const command = graphicsCommandAt(&session, &frame, 0, &scratch).?;
    try std.testing.expect(command.first);
    try std.testing.expectEqual(@as(u16, 3), command.row);
    try std.testing.expectEqual(@as(u16, 4), command.col);
    try std.testing.expectEqualStrings(
        "Ga=T,f=32,s=9,v=18,c=1,r=1,o=z,m=0;AAAA",
        command.body,
    );
}

test "Codex PNG placements move and delete within their originating pane" {
    var session = model.Session.init(std.testing.allocator);
    defer session.deinit();
    const left = try session.createPane(38, 18);
    const right = try session.createPane(38, 18);
    session.initActiveTab(left);
    try session.activeLayout().split(left, right, .vertical);
    const composer_image = "\x1b_Ga=T,t=d,f=100,c=6,r=3,q=2,i=49408,m=1,C=1;AAAA\x1b\\";
    const final_chunk = "\x1b_Gm=0;BBBB\x1b\\";
    const pane = session.pane(left).?;
    pane.feed("\x1b[3;5H" ++ composer_image ++ final_chunk);
    session.pane(right).?.feed(composer_image ++ final_chunk);
    var compositor = try compositor_module.Compositor.init(std.testing.allocator, 80, 20, .full);
    defer compositor.deinit();
    var scratch: [terminal_types.graphics.max_control_string_bytes]u8 = undefined;

    const both = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 4), graphicsCommandCount(&session, &both));
    const first = graphicsCommandAt(&session, &both, 0, &scratch).?;
    try std.testing.expectEqual(@as(u16, 3), first.row);
    try std.testing.expectEqual(@as(u16, 5), first.col);
    try std.testing.expect(std.mem.indexOf(u8, first.body, "i=49408") == null);
    pane.feed("\x1b_Ga=d,d=i,i=49408,q=2;\x1b\\");
    const hidden = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 2), graphicsCommandCount(&session, &hidden));
    try std.testing.expect(graphicsCommandAt(&session, &hidden, 0, &scratch).?.col >= 40);

    try pane.resize(37, 17);
    pane.feed("\x1b[6;8H\x1b_Ga=p,i=49408,c=5,r=2,C=1,q=2;\x1b\\");
    const moved = activeGraphicsFrame(&session, &compositor);
    const replacement = graphicsCommandAt(&session, &moved, 0, &scratch).?;
    try std.testing.expectEqual(@as(u16, 6), replacement.row);
    try std.testing.expectEqual(@as(u16, 8), replacement.col);
    try std.testing.expectEqualStrings("Ga=T,t=d,f=100,c=5,r=2,C=1,q=2,m=1;AAAA", replacement.body);
    pane.feed("\x1b_Ga=d,d=I,i=49408,q=2;\x1b\\");
    const removed = activeGraphicsFrame(&session, &compositor);
    try std.testing.expectEqual(@as(usize, 2), graphicsCommandCount(&session, &removed));
    try std.testing.expect(graphicsCommandAt(&session, &removed, 0, &scratch).?.col >= 40);
}

test "pane pixel geometry preserves the outer terminal cell pitch" {
    const size = paneWinsize(
        .{ .col = 100, .row = 40, .xpixel = 900, .ypixel = 800 },
        30,
        12,
    );
    try std.testing.expectEqual(@as(u16, 270), size.xpixel);
    try std.testing.expectEqual(@as(u16, 240), size.ypixel);
    try std.testing.expectEqual(@as(u16, 9), cellPixelWidth(size));
    try std.testing.expectEqual(@as(u16, 20), cellPixelHeight(size));
}

test "outer terminal probe consumes replies and preserves concurrent input" {
    var probe: OuterTerminalProbe = .{};
    const replies = "x" ++
        "\x1b_Gi=31;EINVAL:dummy image rejected\x1b\\" ++
        "\x1b[6;18;9t" ++
        "\x1b[?1;2c" ++
        "y";
    @memcpy(probe.input_bytes[0..replies.len], replies);
    probe.input_len = replies.len;

    try std.testing.expect(consumeOuterProbeResponses(&probe));
    try std.testing.expect(probe.kitty_graphics);
    try std.testing.expectEqual(
        TerminalCellSize{ .width = 9, .height = 18 },
        probe.cell_size.?,
    );
    try std.testing.expectEqualStrings("xy", probe.input());
}

test "outer terminal probe waits for fragmented replies" {
    var probe: OuterTerminalProbe = .{};
    const first = "typed\x1b_Gi=31;O";
    @memcpy(probe.input_bytes[0..first.len], first);
    probe.input_len = first.len;
    try std.testing.expect(!consumeOuterProbeResponses(&probe));
    try std.testing.expect(!probe.kitty_graphics);

    const second = "K\x1b\\\x1b[?62;4;6c";
    @memcpy(probe.input_bytes[probe.input_len..][0..second.len], second);
    probe.input_len += second.len;
    try std.testing.expect(consumeOuterProbeResponses(&probe));
    try std.testing.expect(probe.kitty_graphics);
    try std.testing.expectEqualStrings("typed", probe.input());
}

test "device attributes complete an unsupported outer terminal probe" {
    var probe: OuterTerminalProbe = .{};
    const reply = "key\x1b[?1;0c";
    @memcpy(probe.input_bytes[0..reply.len], reply);
    probe.input_len = reply.len;

    try std.testing.expect(consumeOuterProbeResponses(&probe));
    try std.testing.expect(!probe.kitty_graphics);
    try std.testing.expect(probe.cell_size == null);
    try std.testing.expectEqualStrings("key", probe.input());
}

test "queried cell size restores missing terminal pixel geometry" {
    const size = winsizeWithCellSize(
        .{ .col = 100, .row = 40, .xpixel = 0, .ypixel = 0 },
        .{ .width = 9, .height = 20 },
    );
    try std.testing.expectEqual(@as(u16, 900), size.xpixel);
    try std.testing.expectEqual(@as(u16, 800), size.ypixel);
    try std.testing.expectEqual(
        TerminalCellSize{ .width = 9, .height = 20 },
        terminalCellSize(size).?,
    );
}
