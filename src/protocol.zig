//! Versioned, allocation-free local session protocol. Unix SOCK_SEQPACKET on
//! Linux and bounded stream framing on macOS preserve message boundaries.

const std = @import("std");

pub const magic: u32 = 0x4446_4e4d; // "MNFD" in little-endian byte order.
pub const version: u16 = 1;
pub const header_len = 12;
pub const max_cols: u16 = 2048;
pub const max_rows: u16 = 1024;
pub const max_input = 4096;
pub const max_tabs: usize = 32;
pub const max_tab_name_bytes: usize = 32;
pub const max_search_query_bytes: usize = 128;
/// Native selections are copied in one bounded packet. The limit is below the
/// general row-packet ceiling and expands to less than 22 KiB as OSC 52.
pub const max_clipboard_bytes: usize = 16 * 1024;
pub const mouse_event_argument_len: usize = 7;
pub const max_tab_state_payload: usize = 4 + max_tabs * (1 + max_tab_name_bytes);
pub const style_payload_len = 14;
pub const styled_cell_len = 8;
pub const max_payload = 4 + @as(usize, max_cols) * styled_cell_len;
pub const max_packet = header_len + max_payload;
/// Reserved styled-row coordinate used to carry a focused pane title through
/// the already-negotiated chrome-only row channel. Every cell in this packet
/// has zero display width, so clients predating the convention safely render
/// nothing.
pub const focused_title_row: u16 = std.math.maxInt(u16);
pub const capability_styled_cells: u8 = 1 << 0;
pub const capability_multiple_panes: u8 = 1 << 1;
pub const capability_scrollback: u8 = 1 << 2;
pub const capability_terminal_modes: u8 = 1 << 3;
pub const capability_tabs: u8 = 1 << 4;
pub const capability_named_tabs: u8 = 1 << 5;
pub const capability_automatic_split: u8 = 1 << 6;
pub const capability_tab_edge_navigation: u8 = 1 << 7;
/// Resize-message flag requesting additive UI-extension acknowledgement.
pub const resize_flag_ui_extensions: u8 = 1 << 0;
/// The client can render pane-owned Kitty graphics in its outer terminal.
pub const resize_flag_kitty_graphics: u8 = 1 << 1;
/// The client understands native-selection clipboard messages.
pub const resize_flag_native_clipboard: u8 = 1 << 2;
/// The client understands frame-only styled-row repaint packets.
pub const resize_flag_chrome_cells: u8 = 1 << 3;
/// The client understands background-tab activity in tab-state messages.
pub const resize_flag_tab_activity: u8 = 1 << 4;
/// The client can request and leave a server-owned full-workspace pane view.
pub const resize_flag_pane_zoom: u8 = 1 << 5;
/// The client can relay bounded default-color queries to its outer terminal.
pub const resize_flag_terminal_queries: u8 = 1 << 6;
/// The client returns outer-terminal replies as dedicated packets so the
/// daemon can route them back to the pane that issued each query.
pub const resize_flag_terminal_responses: u8 = 1 << 7;
/// With resize_flag_ui_extensions absent, bit seven selects a second feature
/// bank. Older daemons ignore these flags and process an ordinary resize.
pub const resize_flag_ui_extensions_v2: u8 = 1 << 7;
pub const resize_v2_flag_terminal_notifications: u8 = 1 << 1;
pub const ui_extension_v2_terminal_notifications: u8 = 1 << 0;
/// Failure-message flag advertising an in-place attachment takeover.
pub const failure_flag_force_attach: u8 = 1 << 0;
/// `ui_extensions` acknowledgement flag for the Kitty graphics message set.
pub const ui_extension_kitty_graphics: u8 = 1 << 0;
/// The daemon accepts the bounded scrollback-search command set.
pub const ui_extension_scrollback_search: u8 = 1 << 1;
/// The daemon supports bounded mouse selection and clipboard delivery.
pub const ui_extension_native_clipboard: u8 = 1 << 2;
/// The daemon can mark styled-row packets as compositor-chrome-only. The
/// client then repaints frame cells in place without replaying application
/// content merely because a client-local command mode changed.
pub const ui_extension_chrome_cells: u8 = 1 << 3;
/// The daemon reports background-tab activity in tab-state messages.
pub const ui_extension_tab_activity: u8 = 1 << 4;
/// The daemon accepts the pane-zoom command.
pub const ui_extension_pane_zoom: u8 = 1 << 5;
/// The daemon can forward OSC 10/11 queries from the focused pane.
pub const ui_extension_terminal_queries: u8 = 1 << 6;
/// The daemon accepts dedicated, pane-targeted outer-terminal replies.
pub const ui_extension_terminal_responses: u8 = 1 << 7;
pub const styled_row_flag_chrome_only: u8 = 1 << 0;
/// Presentation boundaries on existing cursor-visibility packets. Older
/// clients ignore these header flags and still apply the visibility payload.
pub const cursor_visibility_flag_frame_begin: u8 = 1 << 0;
pub const cursor_visibility_flag_frame_end: u8 = 1 << 1;
pub const terminal_geometry_payload_len: usize = 8;
pub const graphics_command_header_len: usize = 5;

pub const Kind = enum(u8) {
    hello = 1,
    input = 2,
    resize = 3,
    detach = 4,
    shutdown = 5,
    command = 6,
    terminal_geometry = 7,
    /// Sent after a force-capable busy response to claim the client slot.
    takeover = 8,
    /// A validated OSC 10/11 reply from the outer terminal.
    terminal_response = 9,
    ready = 16,
    row = 17,
    cursor = 18,
    exit = 19,
    failure = 20,
    /// Additive v1 extensions. A current client still accepts `row` packets
    /// from an already-running older daemon.
    style = 21,
    styled_row = 22,
    cursor_visibility = 23,
    terminal_modes = 24,
    tab_state = 25,
    ui_extensions = 26,
    graphics_begin = 27,
    graphics_command = 28,
    graphics_end = 29,
    /// Tells the displaced client why its attachment is closing.
    taken_over = 30,
    /// UTF-8 text selected by the user; the client writes it to OSC 52.
    clipboard = 31,
    /// A validated OSC 10/11 query for the client to relay to the outer terminal.
    terminal_query = 32,
    /// Second-bank acknowledgement, sent only after the matching resize.
    ui_extensions_v2 = 33,
    /// Notification kind in flags, bounded UTF-8 text (or empty BEL) in payload.
    terminal_notification = 34,
};

pub const Message = struct {
    kind: Kind,
    flags: u8,
    payload: []const u8,
};

pub fn encode(buffer: []u8, kind: Kind, payload: []const u8) ![]u8 {
    return encodeFlags(buffer, kind, 0, payload);
}

/// Header byte seven was reserved from the first protocol revision. Feature
/// bits placed there are ignored by an older daemon, allowing capability
/// negotiation without changing the version or hello payload.
pub fn encodeFlags(buffer: []u8, kind: Kind, flags: u8, payload: []const u8) ![]u8 {
    if (payload.len > max_payload) return error.PayloadTooLarge;
    const packet_len = header_len + payload.len;
    if (buffer.len < packet_len) return error.BufferTooSmall;

    std.mem.writeInt(u32, buffer[0..4], magic, .little);
    std.mem.writeInt(u16, buffer[4..6], version, .little);
    buffer[6] = @backingInt(kind);
    buffer[7] = flags;
    std.mem.writeInt(u32, buffer[8..12], @intCast(payload.len), .little);
    @memcpy(buffer[header_len..packet_len], payload);
    return buffer[0..packet_len];
}

pub fn decode(packet: []const u8) !Message {
    if (packet.len < header_len) return error.TruncatedHeader;
    if (std.mem.readInt(u32, packet[0..4], .little) != magic) return error.BadMagic;
    if (std.mem.readInt(u16, packet[4..6], .little) != version)
        return error.VersionMismatch;
    const kind: Kind = switch (packet[6]) {
        1 => .hello,
        2 => .input,
        3 => .resize,
        4 => .detach,
        5 => .shutdown,
        6 => .command,
        7 => .terminal_geometry,
        8 => .takeover,
        9 => .terminal_response,
        16 => .ready,
        17 => .row,
        18 => .cursor,
        19 => .exit,
        20 => .failure,
        21 => .style,
        22 => .styled_row,
        23 => .cursor_visibility,
        24 => .terminal_modes,
        25 => .tab_state,
        26 => .ui_extensions,
        27 => .graphics_begin,
        28 => .graphics_command,
        29 => .graphics_end,
        30 => .taken_over,
        31 => .clipboard,
        32 => .terminal_query,
        33 => .ui_extensions_v2,
        34 => .terminal_notification,
        else => return error.UnknownMessage,
    };
    const payload_len: usize = std.mem.readInt(u32, packet[8..12], .little);
    if (payload_len > max_payload) return error.PayloadTooLarge;
    if (packet.len != header_len + payload_len) return error.LengthMismatch;
    return .{ .kind = kind, .flags = packet[7], .payload = packet[header_len..] };
}

pub const TerminalColorQuery = enum(u1) {
    default_foreground,
    default_background,
};

/// Validate the complete OSC reply syntax emitted by terminals for default
/// foreground/background queries. Components may contain one through four
/// hexadecimal digits, as permitted by the X11 `rgb:` color form.
pub fn terminalColorResponse(payload: []const u8) !TerminalColorQuery {
    const terminator_len: usize = if (std.mem.endsWith(u8, payload, "\x1b\\"))
        2
    else if (std.mem.endsWith(u8, payload, "\x07"))
        1
    else
        return error.InvalidTerminalColorResponse;
    if (payload.len <= terminator_len) return error.InvalidTerminalColorResponse;

    const body = payload[0 .. payload.len - terminator_len];
    const prefix_10 = "\x1b]10;rgb:";
    const prefix_11 = "\x1b]11;rgb:";
    const query: TerminalColorQuery, const components = if (std.mem.startsWith(
        u8,
        body,
        prefix_10,
    ))
        .{ .default_foreground, body[prefix_10.len..] }
    else if (std.mem.startsWith(u8, body, prefix_11))
        .{ .default_background, body[prefix_11.len..] }
    else
        return error.InvalidTerminalColorResponse;

    var values = std.mem.splitScalar(u8, components, '/');
    var count: usize = 0;
    while (values.next()) |value| {
        if (value.len == 0 or value.len > 4) return error.InvalidTerminalColorResponse;
        for (value) |byte| switch (byte) {
            '0'...'9', 'a'...'f', 'A'...'F' => {},
            else => return error.InvalidTerminalColorResponse,
        };
        count += 1;
    }
    if (count != 3) return error.InvalidTerminalColorResponse;
    return query;
}

pub const Command = enum(u8) {
    split_vertical = 1,
    split_horizontal = 2,
    focus_left = 3,
    focus_down = 4,
    focus_up = 5,
    focus_right = 6,
    focus_next = 7,
    close_pane = 8,
    scroll_up = 9,
    scroll_down = 10,
    new_tab = 11,
    next_tab = 12,
    previous_tab = 13,
    close_tab = 14,
    select_tab = 15,
    rename_tab = 16,
    split_automatic = 17,
    focus_left_or_previous_tab = 18,
    focus_right_or_next_tab = 19,
    new_popup = 20,
    enter_tab_mode = 21,
    leave_tab_mode = 22,
    resize_increase_left = 23,
    resize_increase_down = 24,
    resize_increase_up = 25,
    resize_increase_right = 26,
    resize_decrease_left = 27,
    resize_decrease_down = 28,
    resize_decrease_up = 29,
    resize_decrease_right = 30,
    resize_increase = 31,
    resize_decrease = 32,
    mouse_event = 33,
    scroll_line_up = 34,
    scroll_line_down = 35,
    scroll_page_up = 36,
    scroll_page_down = 37,
    search_scrollback = 38,
    search_previous = 39,
    search_next = 40,
    scroll_to_live = 41,
    toggle_pane_zoom = 42,
    swap_pane_left = 43,
    swap_pane_right = 44,
};

pub fn command(payload: []const u8) !Command {
    if (payload.len != 1) return error.InvalidCommand;
    return commandTag(payload[0]);
}

pub const CommandMessage = struct {
    kind: Command,
    argument: []const u8,
};

pub fn commandMessage(payload: []const u8) !CommandMessage {
    if (payload.len == 0) return error.InvalidCommand;
    const kind = try commandTag(payload[0]);
    const argument = payload[1..];
    switch (kind) {
        .select_tab => {
            if (argument.len != 1 or argument[0] >= max_tabs)
                return error.InvalidCommand;
        },
        .rename_tab => {
            if (argument.len == 0 or argument.len > max_tab_name_bytes)
                return error.InvalidCommand;
            for (argument) |byte| {
                if (byte < 0x20 or byte > 0x7e) return error.InvalidCommand;
            }
        },
        .search_scrollback => {
            if (argument.len > max_search_query_bytes)
                return error.InvalidCommand;
            for (argument) |byte| {
                if (byte < 0x20 or byte > 0x7e) return error.InvalidCommand;
            }
        },
        .mouse_event => _ = try mouseEvent(argument),
        else => if (argument.len != 0) return error.InvalidCommand,
    }
    return .{ .kind = kind, .argument = argument };
}

fn commandTag(value: u8) !Command {
    return switch (value) {
        1 => .split_vertical,
        2 => .split_horizontal,
        3 => .focus_left,
        4 => .focus_down,
        5 => .focus_up,
        6 => .focus_right,
        7 => .focus_next,
        8 => .close_pane,
        9 => .scroll_up,
        10 => .scroll_down,
        11 => .new_tab,
        12 => .next_tab,
        13 => .previous_tab,
        14 => .close_tab,
        15 => .select_tab,
        16 => .rename_tab,
        17 => .split_automatic,
        18 => .focus_left_or_previous_tab,
        19 => .focus_right_or_next_tab,
        20 => .new_popup,
        21 => .enter_tab_mode,
        22 => .leave_tab_mode,
        23 => .resize_increase_left,
        24 => .resize_increase_down,
        25 => .resize_increase_up,
        26 => .resize_increase_right,
        27 => .resize_decrease_left,
        28 => .resize_decrease_down,
        29 => .resize_decrease_up,
        30 => .resize_decrease_right,
        31 => .resize_increase,
        32 => .resize_decrease,
        33 => .mouse_event,
        34 => .scroll_line_up,
        35 => .scroll_line_down,
        36 => .scroll_page_up,
        37 => .scroll_page_down,
        38 => .search_scrollback,
        39 => .search_previous,
        40 => .search_next,
        41 => .scroll_to_live,
        42 => .toggle_pane_zoom,
        43 => .swap_pane_left,
        44 => .swap_pane_right,
        else => error.InvalidCommand,
    };
}

pub const MouseEvent = struct {
    button: u16,
    column: u16,
    row: u16,
    release: bool,
};

pub fn mouseEventPayload(
    buffer: *[mouse_event_argument_len]u8,
    event: MouseEvent,
) []const u8 {
    std.mem.writeInt(u16, buffer[0..2], event.button, .little);
    std.mem.writeInt(u16, buffer[2..4], event.column, .little);
    std.mem.writeInt(u16, buffer[4..6], event.row, .little);
    buffer[6] = @intFromBool(event.release);
    return buffer;
}

pub fn mouseEvent(payload: []const u8) !MouseEvent {
    if (payload.len != mouse_event_argument_len) return error.InvalidCommand;
    const column = std.mem.readInt(u16, payload[2..4], .little);
    const row = std.mem.readInt(u16, payload[4..6], .little);
    // Row zero is reserved for the client's own top status row. It lets an
    // in-progress pane/application drag receive a final release without
    // making that chrome row a server hit target.
    if (column == 0 or column > max_cols or row > max_rows or
        payload[6] > 1) return error.InvalidCommand;
    return .{
        .button = std.mem.readInt(u16, payload[0..2], .little),
        .column = column,
        .row = row,
        .release = payload[6] != 0,
    };
}

pub fn dimensionsPayload(buffer: *[4]u8, cols: u16, rows: u16) []const u8 {
    std.mem.writeInt(u16, buffer[0..2], cols, .little);
    std.mem.writeInt(u16, buffer[2..4], rows, .little);
    return buffer;
}

pub fn dimensions(payload: []const u8) !struct { cols: u16, rows: u16 } {
    if (payload.len != 4) return error.InvalidDimensions;
    const cols = std.mem.readInt(u16, payload[0..2], .little);
    const rows = std.mem.readInt(u16, payload[2..4], .little);
    if (cols == 0 or cols > max_cols or rows < 2 or rows > max_rows)
        return error.InvalidDimensions;
    return .{ .cols = cols, .rows = rows };
}

pub const TerminalGeometry = struct {
    cols: u16,
    rows: u16,
    pixel_width: u16,
    pixel_height: u16,
};

pub fn terminalGeometryPayload(
    buffer: *[terminal_geometry_payload_len]u8,
    geometry: TerminalGeometry,
) []const u8 {
    std.mem.writeInt(u16, buffer[0..2], geometry.cols, .little);
    std.mem.writeInt(u16, buffer[2..4], geometry.rows, .little);
    std.mem.writeInt(u16, buffer[4..6], geometry.pixel_width, .little);
    std.mem.writeInt(u16, buffer[6..8], geometry.pixel_height, .little);
    return buffer;
}

pub fn terminalGeometry(payload: []const u8) !TerminalGeometry {
    if (payload.len != terminal_geometry_payload_len)
        return error.InvalidTerminalGeometry;
    const result: TerminalGeometry = .{
        .cols = std.mem.readInt(u16, payload[0..2], .little),
        .rows = std.mem.readInt(u16, payload[2..4], .little),
        .pixel_width = std.mem.readInt(u16, payload[4..6], .little),
        .pixel_height = std.mem.readInt(u16, payload[6..8], .little),
    };
    if (result.cols == 0 or result.cols > max_cols or result.rows < 2 or
        result.rows > max_rows or result.pixel_width == 0 or result.pixel_height == 0)
        return error.InvalidTerminalGeometry;
    return result;
}

pub const GraphicsCommand = struct {
    first: bool,
    row: u16,
    col: u16,
    body: []const u8,
};

pub fn graphicsCommandPayload(
    buffer: []u8,
    first: bool,
    row: u16,
    col: u16,
    body: []const u8,
) ![]const u8 {
    if (body.len == 0 or body.len > max_payload - graphics_command_header_len or
        buffer.len < graphics_command_header_len + body.len)
        return error.InvalidGraphicsCommand;
    buffer[0] = @intFromBool(first);
    std.mem.writeInt(u16, buffer[1..3], row, .little);
    std.mem.writeInt(u16, buffer[3..5], col, .little);
    @memcpy(buffer[graphics_command_header_len..][0..body.len], body);
    return buffer[0 .. graphics_command_header_len + body.len];
}

pub fn graphicsCommand(payload: []const u8) !GraphicsCommand {
    if (payload.len <= graphics_command_header_len or payload[0] > 1)
        return error.InvalidGraphicsCommand;
    return .{
        .first = payload[0] != 0,
        .row = std.mem.readInt(u16, payload[1..3], .little),
        .col = std.mem.readInt(u16, payload[3..5], .little),
        .body = payload[graphics_command_header_len..],
    };
}

pub const TabState = struct {
    count: u8,
    active: u8,
    hidden_popups: u8 = 0,
    activity: u8 = 0,
    names: [max_tabs]TabName = @as([max_tabs]TabName, @splat(.{})),

    pub fn name(self: *const TabState, index: u8) []const u8 {
        std.debug.assert(index < self.count);
        return self.names[index].bytes[0..self.names[index].len];
    }

    pub fn setName(self: *TabState, index: u8, value: []const u8) void {
        std.debug.assert(index < self.count);
        std.debug.assert(value.len > 0 and value.len <= max_tab_name_bytes);
        self.names[index].len = @intCast(value.len);
        @memcpy(self.names[index].bytes[0..value.len], value);
    }

    pub fn hasHiddenPopups(self: *const TabState, index: u8) bool {
        std.debug.assert(index < self.count);
        return self.hidden_popups & (@as(u8, 1) << @intCast(index)) != 0;
    }

    pub fn setHiddenPopups(self: *TabState, index: u8, hidden: bool) void {
        std.debug.assert(index < self.count);
        const bit = @as(u8, 1) << @intCast(index);
        if (hidden) self.hidden_popups |= bit else self.hidden_popups &= ~bit;
    }

    pub fn hasActivity(self: *const TabState, index: u8) bool {
        std.debug.assert(index < self.count);
        return self.activity & (@as(u8, 1) << @intCast(index)) != 0;
    }

    pub fn setActivity(self: *TabState, index: u8, active: bool) void {
        std.debug.assert(index < self.count);
        const bit = @as(u8, 1) << @intCast(index);
        if (active) self.activity |= bit else self.activity &= ~bit;
    }
};

pub const TabName = struct {
    bytes: [max_tab_name_bytes]u8 = @as([max_tab_name_bytes]u8, @splat(0)),
    len: u8 = 0,
};

pub fn tabStatePayload(buffer: *[max_tab_state_payload]u8, state: *const TabState) []const u8 {
    std.debug.assert(state.count > 0);
    std.debug.assert(state.count <= max_tabs);
    std.debug.assert(state.active < state.count);
    buffer[0] = state.count;
    buffer[1] = state.active;
    var offset: usize = 2;
    for (state.names[0..state.count]) |name| {
        std.debug.assert(name.len > 0);
        buffer[offset] = name.len;
        offset += 1;
        @memcpy(buffer[offset..][0..name.len], name.bytes[0..name.len]);
        offset += name.len;
    }
    return buffer[0..offset];
}

pub fn extendedTabStatePayload(
    buffer: *[max_tab_state_payload]u8,
    state: *const TabState,
) []const u8 {
    const base = tabStatePayload(buffer, state);
    buffer[base.len] = state.hidden_popups;
    return buffer[0 .. base.len + 1];
}

pub fn activityTabStatePayload(
    buffer: *[max_tab_state_payload]u8,
    state: *const TabState,
) []const u8 {
    const extended = extendedTabStatePayload(buffer, state);
    buffer[extended.len] = state.activity;
    return buffer[0 .. extended.len + 1];
}

pub fn basicTabStatePayload(state: *const TabState) [2]u8 {
    std.debug.assert(state.count > 0);
    std.debug.assert(state.count <= max_tabs);
    std.debug.assert(state.active < state.count);
    return .{ state.count, state.active };
}

pub fn tabState(payload: []const u8) !TabState {
    if (payload.len < 2 or payload[0] == 0 or payload[0] > max_tabs or
        payload[1] >= payload[0])
        return error.InvalidTabState;
    var result: TabState = .{ .count = payload[0], .active = payload[1] };
    if (payload.len == 2) {
        var legacy_index: u8 = 0;
        while (legacy_index < result.count) : (legacy_index += 1)
            result.setName(legacy_index, "shell");
        return result;
    }
    var offset: usize = 2;
    var index: u8 = 0;
    while (index < result.count) : (index += 1) {
        if (offset >= payload.len) return error.InvalidTabState;
        const name_len: usize = payload[offset];
        offset += 1;
        if (name_len == 0 or name_len > max_tab_name_bytes or
            name_len > payload.len - offset)
            return error.InvalidTabState;
        for (payload[offset..][0..name_len]) |byte| {
            if (byte < 0x20 or byte > 0x7e) return error.InvalidTabState;
        }
        result.setName(index, payload[offset..][0..name_len]);
        offset += name_len;
    }
    if (offset == payload.len) return result;
    if (payload.len - offset > 2) return error.InvalidTabState;
    result.hidden_popups = payload[offset];
    const valid_mask: u8 = @intCast((@as(u16, 1) << @intCast(result.count)) - 1);
    if (result.hidden_popups & ~valid_mask != 0) return error.InvalidTabState;
    offset += 1;
    if (offset == payload.len) return result;
    result.activity = payload[offset];
    if (result.activity & ~valid_mask != 0) return error.InvalidTabState;
    return result;
}

test "protocol rejects corruption and preserves payload boundaries" {
    var packet_buffer: [64]u8 = undefined;
    const packet = try encode(&packet_buffer, .input, "mnfld");
    const message = try decode(packet);
    try std.testing.expectEqual(Kind.input, message.kind);
    try std.testing.expectEqualStrings("mnfld", message.payload);

    const takeover_packet = try encode(&packet_buffer, .takeover, "");
    try std.testing.expectEqual(Kind.takeover, (try decode(takeover_packet)).kind);
    const taken_over_packet = try encode(&packet_buffer, .taken_over, "");
    try std.testing.expectEqual(Kind.taken_over, (try decode(taken_over_packet)).kind);
    const clipboard_packet = try encode(&packet_buffer, .clipboard, "copy");
    try std.testing.expectEqual(Kind.clipboard, (try decode(clipboard_packet)).kind);
    const query_packet = try encode(&packet_buffer, .terminal_query, "\x1b]11;?\x1b\\");
    try std.testing.expectEqual(Kind.terminal_query, (try decode(query_packet)).kind);

    packet_buffer[0] = 0;
    try std.testing.expectError(error.BadMagic, decode(taken_over_packet));
}

test "header capabilities preserve the v1 hello payload" {
    var packet_buffer: [64]u8 = undefined;
    const packet = try encodeFlags(
        &packet_buffer,
        .hello,
        capability_styled_cells,
        &.{ 80, 0, 24, 0 },
    );
    const message = try decode(packet);
    try std.testing.expectEqual(capability_styled_cells, message.flags);
    try std.testing.expectEqual(@as(usize, 4), message.payload.len);
}

test "outer terminal color responses are bounded protocol input" {
    try std.testing.expectEqual(
        TerminalColorQuery.default_foreground,
        try terminalColorResponse("\x1b]10;rgb:ffff/eeee/dddd\x1b\\"),
    );
    try std.testing.expectEqual(
        TerminalColorQuery.default_background,
        try terminalColorResponse("\x1b]11;rgb:00/11/22\x07"),
    );
    try std.testing.expectError(
        error.InvalidTerminalColorResponse,
        terminalColorResponse("\x1b]12;rgb:ffff/eeee/dddd\x1b\\"),
    );
    try std.testing.expectError(
        error.InvalidTerminalColorResponse,
        terminalColorResponse("\x1b]11;rgb:ffff/eeee/xyz1\x1b\\"),
    );

    var packet_buffer: [64]u8 = undefined;
    const encoded = try encode(
        &packet_buffer,
        .terminal_response,
        "\x1b]11;rgb:0000/0000/1212\x1b\\",
    );
    const decoded = try decode(encoded);
    try std.testing.expectEqual(Kind.terminal_response, decoded.kind);
}

test "pane commands are one bounded negotiated byte" {
    try std.testing.expectEqual(Command.split_vertical, try command(&.{1}));
    try std.testing.expectEqual(Command.close_pane, try command(&.{8}));
    try std.testing.expectEqual(Command.next_tab, try command(&.{12}));
    try std.testing.expectEqual(Command.scroll_up, try command(&.{9}));
    try std.testing.expectEqual(Command.split_automatic, try command(&.{17}));
    try std.testing.expectEqual(Command.focus_left_or_previous_tab, try command(&.{18}));
    try std.testing.expectEqual(Command.focus_right_or_next_tab, try command(&.{19}));
    try std.testing.expectEqual(Command.new_popup, try command(&.{20}));
    try std.testing.expectEqual(Command.enter_tab_mode, try command(&.{21}));
    try std.testing.expectEqual(Command.leave_tab_mode, try command(&.{22}));
    try std.testing.expectEqual(Command.resize_increase_left, try command(&.{23}));
    try std.testing.expectEqual(Command.resize_decrease_right, try command(&.{30}));
    try std.testing.expectEqual(Command.resize_increase, try command(&.{31}));
    try std.testing.expectEqual(Command.resize_decrease, try command(&.{32}));
    try std.testing.expectEqual(Command.mouse_event, try command(&.{33}));
    try std.testing.expectEqual(Command.scroll_line_up, try command(&.{34}));
    try std.testing.expectEqual(Command.scroll_page_down, try command(&.{37}));
    try std.testing.expectEqual(Command.scroll_to_live, try command(&.{41}));
    try std.testing.expectEqual(Command.toggle_pane_zoom, try command(&.{42}));
    try std.testing.expectEqual(Command.swap_pane_left, try command(&.{43}));
    try std.testing.expectEqual(Command.swap_pane_right, try command(&.{44}));
    try std.testing.expectError(error.InvalidCommand, command(&.{}));
    try std.testing.expectError(error.InvalidCommand, command(&.{99}));
    const select = try commandMessage(&.{ @backingInt(Command.select_tab), 3 });
    try std.testing.expectEqual(Command.select_tab, select.kind);
    try std.testing.expectEqualSlices(u8, &.{3}, select.argument);
    const rename = try commandMessage(&.{ @backingInt(Command.rename_tab), 'd', 'e', 'v' });
    try std.testing.expectEqual(Command.rename_tab, rename.kind);
    try std.testing.expectEqualStrings("dev", rename.argument);
    try std.testing.expectError(
        error.InvalidCommand,
        commandMessage(&.{@backingInt(Command.rename_tab)}),
    );
    const search = try commandMessage(&.{
        @backingInt(Command.search_scrollback),
        'B',
        'r',
        'o',
        'k',
        'e',
        'n',
        'P',
        'i',
        'p',
        'e',
    });
    try std.testing.expectEqual(Command.search_scrollback, search.kind);
    try std.testing.expectEqualStrings("BrokenPipe", search.argument);
    const clear_search = try commandMessage(&.{@backingInt(Command.search_scrollback)});
    try std.testing.expectEqual(@as(usize, 0), clear_search.argument.len);

    var mouse_buffer: [mouse_event_argument_len]u8 = undefined;
    const mouse_payload = mouseEventPayload(&mouse_buffer, .{
        .button = 32,
        .column = 120,
        .row = 31,
        .release = false,
    });
    var mouse_command: [1 + mouse_event_argument_len]u8 = undefined;
    mouse_command[0] = @backingInt(Command.mouse_event);
    @memcpy(mouse_command[1..], mouse_payload);
    const decoded_mouse_command = try commandMessage(&mouse_command);
    const decoded_mouse = try mouseEvent(decoded_mouse_command.argument);
    try std.testing.expectEqual(@as(u16, 32), decoded_mouse.button);
    try std.testing.expectEqual(@as(u16, 120), decoded_mouse.column);
    try std.testing.expectEqual(@as(u16, 31), decoded_mouse.row);
    try std.testing.expect(!decoded_mouse.release);
    mouse_command[7] = 2;
    try std.testing.expectError(error.InvalidCommand, commandMessage(&mouse_command));
}

test "terminal mode state is an additive protocol-v1 message" {
    var packet_buffer: [64]u8 = undefined;
    var payload: [2]u8 = undefined;
    std.mem.writeInt(u16, &payload, 0x55, .little);
    const packet = try encode(&packet_buffer, .terminal_modes, &payload);
    const message = try decode(packet);
    try std.testing.expectEqual(Kind.terminal_modes, message.kind);
    try std.testing.expectEqual(@as(u16, 0x55), std.mem.readInt(u16, message.payload[0..2], .little));
}

test "tab state is a bounded additive protocol-v1 message" {
    var source: TabState = .{ .count = 3, .active = 1 };
    source.setName(0, "shell");
    source.setName(1, "editor");
    source.setName(2, "logs");
    source.setHiddenPopups(0, true);
    source.setHiddenPopups(2, true);
    source.setActivity(2, true);
    var payload_buffer: [max_tab_state_payload]u8 = undefined;
    const payload = tabStatePayload(&payload_buffer, &source);
    try std.testing.expectEqualSlices(u8, &.{ 3, 1 }, &basicTabStatePayload(&source));
    const state = try tabState(payload);
    try std.testing.expectEqual(@as(u8, 3), state.count);
    try std.testing.expectEqual(@as(u8, 1), state.active);
    try std.testing.expectEqualStrings("editor", state.name(1));
    try std.testing.expect(!state.hasHiddenPopups(0));
    const extended = try tabState(extendedTabStatePayload(&payload_buffer, &source));
    try std.testing.expect(extended.hasHiddenPopups(0));
    try std.testing.expect(!extended.hasHiddenPopups(1));
    try std.testing.expect(extended.hasHiddenPopups(2));
    try std.testing.expect(!extended.hasActivity(2));
    const with_activity = try tabState(activityTabStatePayload(&payload_buffer, &source));
    try std.testing.expect(!with_activity.hasActivity(0));
    try std.testing.expect(with_activity.hasActivity(2));
    const extended_len = extendedTabStatePayload(&payload_buffer, &source).len;
    payload_buffer[extended_len - 1] = 0x80;
    try std.testing.expectError(
        error.InvalidTabState,
        tabState(payload_buffer[0..extended_len]),
    );
    const activity_len = activityTabStatePayload(&payload_buffer, &source).len;
    payload_buffer[activity_len - 1] = 0x80;
    try std.testing.expectError(
        error.InvalidTabState,
        tabState(payload_buffer[0..activity_len]),
    );
    const legacy = try tabState(&.{ 2, 0 });
    try std.testing.expectEqualStrings("shell", legacy.name(1));
    try std.testing.expectError(error.InvalidTabState, tabState(&.{ 0, 0 }));
    try std.testing.expectError(error.InvalidTabState, tabState(&.{ 2, 2 }));
}

test "dimensions are bounded" {
    var payload: [4]u8 = undefined;
    const valid = try dimensions(dimensionsPayload(&payload, 120, 40));
    try std.testing.expectEqual(@as(u16, 120), valid.cols);
    try std.testing.expectEqual(@as(u16, 40), valid.rows);

    _ = dimensionsPayload(&payload, max_cols + 1, 40);
    try std.testing.expectError(error.InvalidDimensions, dimensions(&payload));
}

test "Kitty geometry and command messages remain bounded" {
    var geometry_buffer: [terminal_geometry_payload_len]u8 = undefined;
    const geometry = try terminalGeometry(terminalGeometryPayload(&geometry_buffer, .{
        .cols = 120,
        .rows = 40,
        .pixel_width = 1080,
        .pixel_height = 800,
    }));
    try std.testing.expectEqual(@as(u16, 1080), geometry.pixel_width);
    try std.testing.expectEqual(@as(u16, 800), geometry.pixel_height);

    var command_buffer: [64]u8 = undefined;
    const encoded = try graphicsCommandPayload(&command_buffer, true, 3, 5, "Ga=T;AAAA");
    const command_value = try graphicsCommand(encoded);
    try std.testing.expect(command_value.first);
    try std.testing.expectEqual(@as(u16, 3), command_value.row);
    try std.testing.expectEqualStrings("Ga=T;AAAA", command_value.body);
}
