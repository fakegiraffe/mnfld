const std = @import("std");
const graphics = @import("graphics.zig");
const notifications = @import("notifications.zig");
const Screen = @import("screen.zig").Screen;
const modes = @import("modes.zig");
const style = @import("style.zig");
const Attribute = style.Attribute;
const Color = style.Color;
const Style = style.Style;

const KeyboardMode = struct {
    const stack_capacity = 8;

    flags: u8 = 0,
    stack: [stack_capacity]u8 = @as([stack_capacity]u8, @splat(0)),
    stack_len: u8 = 0,

    fn push(self: *KeyboardMode, flags: u8) void {
        if (self.stack_len == self.stack.len) {
            std.mem.copyForwards(u8, self.stack[0 .. self.stack.len - 1], self.stack[1..]);
            self.stack_len -= 1;
        }
        self.stack[self.stack_len] = self.flags;
        self.stack_len += 1;
        self.flags = flags & 0x1f;
    }

    fn pop(self: *KeyboardMode, count: usize) void {
        if (count == 0) return;
        if (count > self.stack_len) {
            self.flags = 0;
            self.stack_len = 0;
            return;
        }
        self.stack_len -= @intCast(count);
        self.flags = self.stack[self.stack_len];
    }

    fn set(self: *KeyboardMode, flags: u8, operation: usize) void {
        const value = flags & 0x1f;
        self.flags = switch (operation) {
            2 => self.flags | value,
            3 => self.flags & ~value,
            else => value,
        };
    }
};

pub const Parser = struct {
    pub const max_title_bytes: usize = 128;

    pub const TerminalQuery = enum(u1) {
        default_foreground,
        default_background,

        pub fn sequence(self: TerminalQuery) []const u8 {
            return switch (self) {
                .default_foreground => "\x1b]10;?\x1b\\",
                .default_background => "\x1b]11;?\x1b\\",
            };
        }
    };

    pub const Action = enum(u3) {
        use_alternate,
        use_alternate_clear_save,
        use_primary,
        use_primary_clear_alternate,
        use_primary_clear_alternate_restore,
    };

    state: State = .ground,
    params: [16]u16 = @as([16]u16, @splat(0)),
    param_count: u8 = 1,
    csi_prefix: u8 = 0,
    csi_intermediate: u8 = 0,
    string_accepts_bel: bool = false,
    string_kind: StringKind = .ignored,
    string_bytes: [graphics.max_control_string_bytes]u8 = undefined,
    string_len: u16 = 0,
    string_overflow: bool = false,
    kitty_len: u16 = 0,
    kitty_ready: bool = false,
    kitty_graphics_supported: bool = false,
    cell_pixel_width: u16 = 0,
    cell_pixel_height: u16 = 0,
    title_bytes: [max_title_bytes]u8 = @as([max_title_bytes]u8, @splat(0)),
    title_len: u8 = 0,
    title_revision: u64 = 0,
    terminal_query_flags: u2 = 0,
    notifications: notifications.Queue = .{},
    saved_cursor_col: usize = 0,
    saved_cursor_row: usize = 0,
    saved_style: Style = .default,
    saved_auto_wrap: bool = true,
    utf8_value: u32 = 0,
    utf8_minimum: u32 = 0,
    utf8_remaining: u3 = 0,
    response: [64]u8 = undefined,
    response_len: u8 = 0,
    current_style: Style = .default,
    cursor_visible: bool = true,
    auto_wrap: bool = true,
    application_cursor_keys: bool = false,
    application_keypad: bool = false,
    bracketed_paste: bool = false,
    mouse_button: bool = false,
    mouse_button_motion: bool = false,
    mouse_any_motion: bool = false,
    sgr_mouse: bool = false,
    synchronized_output: bool = false,
    keyboard_modes: [2]KeyboardMode = @as([2]KeyboardMode, @splat(.{})),
    alternate_active: bool = false,
    actions: [16]Action = undefined,
    action_head: u8 = 0,
    action_len: u8 = 0,

    const State = enum(u3) { ground, escape, csi, string, string_escape, charset };
    const StringKind = enum(u2) { ignored, osc, kitty };

    pub fn title(self: *const Parser) []const u8 {
        return self.title_bytes[0..self.title_len];
    }

    pub fn titleRevision(self: *const Parser) u64 {
        return self.title_revision;
    }

    pub fn pendingResponse(self: *const Parser) []const u8 {
        return self.response[0..self.response_len];
    }

    pub fn consumeResponse(self: *Parser, amount: usize) void {
        std.debug.assert(amount <= self.response_len);
        const remaining = self.response_len - amount;
        std.mem.copyForwards(u8, self.response[0..remaining], self.response[amount..self.response_len]);
        self.response_len = @intCast(remaining);
    }

    pub fn takeAction(self: *Parser) ?Action {
        if (self.action_len == 0) return null;
        const result = self.actions[self.action_head];
        self.action_head = @intCast((self.action_head + 1) % self.actions.len);
        self.action_len -= 1;
        return result;
    }

    pub fn takeKittyCommand(self: *Parser) ?[]const u8 {
        if (!self.kitty_ready) return null;
        self.kitty_ready = false;
        return self.string_bytes[0..self.kitty_len];
    }

    pub fn pendingTerminalQuery(self: *const Parser) ?TerminalQuery {
        if (self.terminal_query_flags & 1 != 0) return .default_foreground;
        if (self.terminal_query_flags & 2 != 0) return .default_background;
        return null;
    }

    pub fn consumeTerminalQuery(self: *Parser, query: TerminalQuery) void {
        self.terminal_query_flags &= ~(@as(u2, 1) << @backingInt(query));
    }

    pub fn setKittyGraphicsSupported(self: *Parser, supported: bool) void {
        self.kitty_graphics_supported = supported;
    }

    pub fn setCellSizePixels(self: *Parser, width: u16, height: u16) void {
        self.cell_pixel_width = width;
        self.cell_pixel_height = height;
    }

    pub fn modeFlags(self: *const Parser) u16 {
        var result: u16 = 0;
        if (self.application_cursor_keys) result |= modes.application_cursor_keys;
        if (self.application_keypad) result |= modes.application_keypad;
        if (self.bracketed_paste) result |= modes.bracketed_paste;
        if (self.mouse_button) result |= modes.mouse_button;
        if (self.mouse_button_motion) result |= modes.mouse_button_motion;
        if (self.mouse_any_motion) result |= modes.mouse_any_motion;
        if (self.sgr_mouse) result |= modes.sgr_mouse;
        result |= @as(u16, self.keyboardModeConst().flags) << modes.keyboard_shift;
        return result;
    }

    pub fn setAlternateScreen(self: *Parser, active: bool) void {
        self.alternate_active = active;
    }

    pub fn activateScreen(self: *const Parser, screen: *Screen) void {
        screen.setStyle(self.current_style);
        screen.setCursorVisible(self.cursor_visible);
        screen.setAutoWrap(self.auto_wrap);
    }

    pub fn saveCursor(self: *Parser, screen: *const Screen) void {
        self.saved_cursor_row = screen.cursor_row;
        self.saved_cursor_col = screen.cursor_col;
        self.saved_style = self.current_style;
        self.saved_auto_wrap = self.auto_wrap;
    }

    pub fn restoreCursor(self: *Parser, screen: *Screen) void {
        self.current_style = self.saved_style;
        self.auto_wrap = self.saved_auto_wrap;
        screen.setCursor(self.saved_cursor_row, self.saved_cursor_col);
        screen.setStyle(self.current_style);
        screen.setAutoWrap(self.auto_wrap);
    }

    pub fn feed(self: *Parser, screen: *Screen, bytes: []const u8) void {
        for (bytes) |byte| self.feedByte(screen, byte);
    }

    pub fn feedOne(self: *Parser, screen: *Screen, byte: u8) void {
        self.feedByte(screen, byte);
    }

    fn feedByte(self: *Parser, screen: *Screen, byte: u8) void {
        if (self.utf8_remaining != 0) {
            if (byte >= 0x80 and byte <= 0xbf) {
                self.utf8_value = (self.utf8_value << 6) | @as(u32, byte & 0x3f);
                self.utf8_remaining -= 1;
                if (self.utf8_remaining == 0) {
                    const value = self.utf8_value;
                    const valid = value >= self.utf8_minimum and value <= 0x10ffff and
                        !(value >= 0xd800 and value <= 0xdfff);
                    screen.putCodepoint(if (valid) value else 0xfffd);
                }
                return;
            }

            self.utf8_remaining = 0;
            screen.putCodepoint(0xfffd);
        }

        switch (self.state) {
            .ground => self.feedGround(screen, byte),
            .escape => {
                self.state = .ground;
                switch (byte) {
                    '[' => self.beginCsi(),
                    ']' => self.beginString(true, .osc),
                    '_' => self.beginString(false, .kitty),
                    'P', 'X', '^' => self.beginString(false, .ignored),
                    '(', ')', '*', '+', '-', '.', '/' => self.state = .charset,
                    '7' => self.saveCursor(screen),
                    '8' => self.restoreCursor(screen),
                    '=' => self.application_keypad = true,
                    '>' => self.application_keypad = false,
                    'D' => screen.lineFeed(),
                    'M' => screen.reverseIndex(),
                    'E' => {
                        screen.carriageReturn();
                        screen.lineFeed();
                    },
                    'c' => {
                        self.current_style = .default;
                        self.resetModes(screen);
                        screen.resetStyle();
                        screen.resetScrollRegion();
                        screen.clear();
                        screen.setCursor(0, 0);
                    },
                    else => {},
                }
            },
            .csi => self.feedCsi(screen, byte),
            .string => {
                if (byte == 0x1b) {
                    self.state = .string_escape;
                } else if (byte == 0x07 and self.string_accepts_bel) {
                    self.finishString();
                } else {
                    self.appendStringByte(byte);
                }
            },
            .string_escape => {
                if (byte == '\\') {
                    self.finishString();
                } else if (byte != 0x1b) {
                    // ESC is not valid title data. Continue suppressing the
                    // control string, but do not commit a partially spoofed
                    // title when it eventually terminates.
                    self.string_overflow = true;
                    self.state = .string;
                }
            },
            .charset => self.state = .ground,
        }
    }

    fn feedGround(self: *Parser, screen: *Screen, byte: u8) void {
        switch (byte) {
            0x1b => self.state = .escape,
            '\r' => screen.carriageReturn(),
            '\n', 0x0b, 0x0c => screen.lineFeed(),
            0x08 => screen.backspace(),
            '\t' => screen.tab(),
            0x07 => _ = self.notifications.push(.bell, ""),
            0x00...0x06, 0x0e...0x1a, 0x1c...0x1f, 0x7f => {},
            0x20...0x7e => screen.putCodepoint(byte),
            0xc2...0xdf => self.beginUtf8(byte & 0x1f, 1, 0x80),
            0xe0...0xef => self.beginUtf8(byte & 0x0f, 2, 0x800),
            0xf0...0xf4 => self.beginUtf8(byte & 0x07, 3, 0x10000),
            else => screen.putCodepoint(0xfffd),
        }
    }

    fn beginUtf8(self: *Parser, value: u8, remaining: u3, minimum: u32) void {
        self.utf8_value = value;
        self.utf8_remaining = remaining;
        self.utf8_minimum = minimum;
    }

    fn beginCsi(self: *Parser) void {
        self.state = .csi;
        self.params = @as([16]u16, @splat(0));
        self.param_count = 1;
        self.csi_prefix = 0;
        self.csi_intermediate = 0;
    }

    fn beginString(self: *Parser, accepts_bel: bool, kind: StringKind) void {
        self.state = .string;
        self.string_accepts_bel = accepts_bel;
        self.string_kind = kind;
        self.string_len = 0;
        self.string_overflow = false;
        if (kind == .kitty) self.kitty_ready = false;
    }

    fn appendStringByte(self: *Parser, byte: u8) void {
        if (self.string_kind == .ignored) return;
        if (self.string_len == self.string_bytes.len) {
            self.string_overflow = true;
            return;
        }
        self.string_bytes[self.string_len] = byte;
        self.string_len += 1;
    }

    fn finishString(self: *Parser) void {
        self.state = .ground;
        switch (self.string_kind) {
            .osc => if (!self.string_overflow) self.commitOsc(),
            .kitty => self.commitKittyCommand(),
            .ignored => {},
        }
        self.string_kind = .ignored;
        self.string_len = 0;
        self.string_overflow = false;
    }

    fn commitKittyCommand(self: *Parser) void {
        const command = self.string_bytes[0..self.string_len];
        if (command.len < 2 or command[0] != 'G') return;
        // Deliver an invalid (empty) chunk on overflow so the pane rolls back
        // the pending transfer instead of committing a PNG with missing bytes.
        self.kitty_len = if (self.string_overflow) 0 else self.string_len;
        self.kitty_ready = true;
        if (!self.string_overflow and self.kitty_graphics_supported and kittyQueryId31(command))
            self.queueResponse("\x1b_Gi=31;OK\x1b\\");
    }

    fn commitOsc(self: *Parser) void {
        const payload = self.string_bytes[0..self.string_len];
        if (std.mem.startsWith(u8, payload, "9;")) {
            _ = self.notifications.push(.osc9, payload[2..]);
            return;
        }
        if (std.mem.eql(u8, payload, "10;?")) {
            self.terminal_query_flags |= 1;
            return;
        }
        if (std.mem.eql(u8, payload, "11;?")) {
            self.terminal_query_flags |= 2;
            return;
        }
        const separator = std.mem.indexOfScalar(u8, payload, ';') orelse return;
        const command = payload[0..separator];
        if (!std.mem.eql(u8, command, "0") and !std.mem.eql(u8, command, "2")) return;

        var normalized: [max_title_bytes]u8 = undefined;
        var source_index: usize = separator + 1;
        var title_length: usize = 0;
        while (source_index < payload.len and title_length < normalized.len) {
            const first = payload[source_index];
            if (first < 0x80) {
                source_index += 1;
                if (first < 0x20 or first == 0x7f) continue;
                normalized[title_length] = first;
                title_length += 1;
                continue;
            }

            const sequence_length: usize = std.unicode.utf8ByteSequenceLength(first) catch {
                normalized[title_length] = '?';
                title_length += 1;
                source_index += 1;
                continue;
            };
            if (source_index + sequence_length > payload.len) break;
            const encoded = payload[source_index..][0..sequence_length];
            const codepoint = std.unicode.utf8Decode(encoded) catch {
                normalized[title_length] = '?';
                title_length += 1;
                source_index += 1;
                continue;
            };
            source_index += sequence_length;
            if (codepoint >= 0x80 and codepoint <= 0x9f) continue;
            if (title_length + sequence_length > normalized.len) break;
            @memcpy(normalized[title_length..][0..sequence_length], encoded);
            title_length += sequence_length;
        }

        const previous = self.title();
        if (std.mem.eql(u8, previous, normalized[0..title_length])) return;
        @memset(&self.title_bytes, 0);
        @memcpy(self.title_bytes[0..title_length], normalized[0..title_length]);
        self.title_len = @intCast(title_length);
        self.title_revision +%= 1;
    }

    fn feedCsi(self: *Parser, screen: *Screen, byte: u8) void {
        if (byte >= 0x20 and byte <= 0x2f) {
            // Only a single '$' intermediate is currently implemented.
            self.csi_intermediate = if (self.csi_intermediate == 0) byte else 0xff;
            return;
        }
        if (byte >= '0' and byte <= '9') {
            const index = @min(@as(usize, self.param_count - 1), self.params.len - 1);
            self.params[index] = self.params[index] *| 10 +| @as(u16, byte - '0');
            return;
        }
        if (byte == ';') {
            if (self.param_count < self.params.len) self.param_count += 1;
            return;
        }
        if ((byte == '?' or byte == '>' or byte == '<' or byte == '=') and
            self.param_count == 1 and self.params[0] == 0)
        {
            self.csi_prefix = byte;
            return;
        }
        if (byte >= 0x40 and byte <= 0x7e) {
            self.dispatchCsi(screen, byte);
            self.state = .ground;
            return;
        }
        if (byte < 0x20 or byte > 0x3f) self.state = .ground;
    }

    fn param(self: *const Parser, index: usize, default: usize) usize {
        if (index >= self.param_count) return default;
        const value = self.params[index];
        return if (value == 0) default else value;
    }

    fn dispatchCsi(self: *Parser, screen: *Screen, final: u8) void {
        if (self.csi_intermediate != 0) {
            if (self.csi_intermediate == '$' and self.csi_prefix == '?' and
                final == 'p' and self.param_count == 1 and self.params[0] == 2026)
                self.queueResponse(if (self.synchronized_output)
                    "\x1b[?2026;1$y"
                else
                    "\x1b[?2026;2$y");
            return;
        }
        if (self.csi_prefix != 0) {
            if (self.csi_prefix == '>' and final == 'c')
                self.queueResponse("\x1b[>0;100;0c");
            if (final == 'u') self.dispatchKeyboardMode();
            if (self.csi_prefix == '?' and (final == 'h' or final == 'l'))
                self.dispatchPrivateModes(screen, final == 'h');
            return;
        }
        switch (final) {
            'A' => screen.moveUp(self.param(0, 1)),
            'B' => screen.moveDown(self.param(0, 1)),
            'C' => screen.moveRight(self.param(0, 1)),
            'D' => screen.moveLeft(self.param(0, 1)),
            'E' => {
                screen.moveDown(self.param(0, 1));
                screen.carriageReturn();
            },
            'F' => {
                screen.moveUp(self.param(0, 1));
                screen.carriageReturn();
            },
            'G' => screen.setCursor(screen.cursor_row, self.param(0, 1) - 1),
            'd' => screen.setCursor(self.param(0, 1) - 1, screen.cursor_col),
            'H', 'f' => screen.setCursor(self.param(0, 1) - 1, self.param(1, 1) - 1),
            '@' => screen.insertCharacters(self.param(0, 1)),
            'P' => screen.deleteCharacters(self.param(0, 1)),
            'X' => screen.eraseCharacters(self.param(0, 1)),
            'L' => screen.insertLines(self.param(0, 1)),
            'M' => screen.deleteLines(self.param(0, 1)),
            'S' => screen.scrollUp(self.param(0, 1)),
            'T' => screen.scrollDown(self.param(0, 1)),
            'J' => screen.eraseDisplay(self.params[0]),
            'K' => screen.eraseLine(self.params[0]),
            'r' => screen.setScrollRegion(
                self.param(0, 1) - 1,
                self.param(1, screen.rows),
            ),
            'c' => self.queueResponse("\x1b[?1;2c"),
            'n' => switch (self.params[0]) {
                5 => self.queueResponse("\x1b[0n"),
                6 => self.queueCursorPositionResponse(screen),
                else => {},
            },
            'm' => self.dispatchSgr(screen),
            't' => if (self.params[0] == 16) self.queueCellSizeResponse(),
            else => {},
        }
    }

    fn dispatchPrivateModes(self: *Parser, screen: *Screen, enabled: bool) void {
        for (self.params[0..self.param_count]) |mode| {
            switch (mode) {
                1 => self.application_cursor_keys = enabled,
                7 => {
                    self.auto_wrap = enabled;
                    screen.setAutoWrap(enabled);
                },
                25 => {
                    self.cursor_visible = enabled;
                    screen.setCursorVisible(enabled);
                },
                47 => self.queueAction(if (enabled) .use_alternate else .use_primary),
                1000 => self.mouse_button = enabled,
                1002 => self.mouse_button_motion = enabled,
                1003 => self.mouse_any_motion = enabled,
                1006 => self.sgr_mouse = enabled,
                1047 => self.queueAction(if (enabled)
                    .use_alternate
                else
                    .use_primary_clear_alternate),
                1048 => if (enabled) self.saveCursor(screen) else self.restoreCursor(screen),
                1049 => self.queueAction(if (enabled)
                    .use_alternate_clear_save
                else
                    .use_primary_clear_alternate_restore),
                2004 => self.bracketed_paste = enabled,
                2026 => self.synchronized_output = enabled,
                else => {},
            }
        }
    }

    fn resetModes(self: *Parser, screen: *Screen) void {
        self.cursor_visible = true;
        self.auto_wrap = true;
        self.application_cursor_keys = false;
        self.application_keypad = false;
        self.bracketed_paste = false;
        self.mouse_button = false;
        self.mouse_button_motion = false;
        self.mouse_any_motion = false;
        self.sgr_mouse = false;
        self.synchronized_output = false;
        self.keyboard_modes = @as([2]KeyboardMode, @splat(.{}));
        screen.setCursorVisible(true);
        screen.setAutoWrap(true);
    }

    fn keyboardMode(self: *Parser) *KeyboardMode {
        return &self.keyboard_modes[@intFromBool(self.alternate_active)];
    }

    fn keyboardModeConst(self: *const Parser) *const KeyboardMode {
        return &self.keyboard_modes[@intFromBool(self.alternate_active)];
    }

    fn dispatchKeyboardMode(self: *Parser) void {
        const keyboard = self.keyboardMode();
        switch (self.csi_prefix) {
            '?' => {
                var response: [16]u8 = undefined;
                const bytes = std.fmt.bufPrint(&response, "\x1b[?{d}u", .{keyboard.flags}) catch
                    return;
                self.queueResponse(bytes);
            },
            '>' => keyboard.push(@intCast(@min(self.params[0], 0x1f))),
            '<' => keyboard.pop(self.param(0, 1)),
            '=' => keyboard.set(
                @intCast(@min(self.params[0], 0x1f)),
                self.param(1, 1),
            ),
            else => {},
        }
    }

    fn queueAction(self: *Parser, action: Action) void {
        if (self.action_len == self.actions.len) return;
        const index = (self.action_head + self.action_len) % self.actions.len;
        self.actions[index] = action;
        self.action_len += 1;
    }

    fn dispatchSgr(self: *Parser, screen: *Screen) void {
        var index: usize = 0;
        while (index < self.param_count) {
            const code = self.params[index];
            switch (code) {
                0 => self.current_style = .default,
                1 => self.current_style.set(Attribute.bold, true),
                2 => self.current_style.set(Attribute.dim, true),
                3 => self.current_style.set(Attribute.italic, true),
                4 => {
                    self.current_style.set(Attribute.underline, true);
                    self.current_style.underline_style = 1;
                },
                5, 6 => self.current_style.set(Attribute.blink, true),
                7 => self.current_style.set(Attribute.inverse, true),
                8 => self.current_style.set(Attribute.hidden, true),
                9 => self.current_style.set(Attribute.strikethrough, true),
                21 => {
                    self.current_style.set(Attribute.underline, true);
                    self.current_style.underline_style = 2;
                },
                22 => {
                    self.current_style.set(Attribute.bold, false);
                    self.current_style.set(Attribute.dim, false);
                },
                23 => self.current_style.set(Attribute.italic, false),
                24 => {
                    self.current_style.set(Attribute.underline, false);
                    self.current_style.underline_style = 0;
                },
                25 => self.current_style.set(Attribute.blink, false),
                27 => self.current_style.set(Attribute.inverse, false),
                28 => self.current_style.set(Attribute.hidden, false),
                29 => self.current_style.set(Attribute.strikethrough, false),
                30...37 => self.current_style.foreground = Color.indexed(@intCast(code - 30)),
                38 => {
                    if (self.extendedColor(index)) |result| {
                        self.current_style.foreground = result.color;
                        index = result.last_index;
                    }
                },
                39 => self.current_style.foreground = .terminal_default,
                40...47 => self.current_style.background = Color.indexed(@intCast(code - 40)),
                48 => {
                    if (self.extendedColor(index)) |result| {
                        self.current_style.background = result.color;
                        index = result.last_index;
                    }
                },
                49 => self.current_style.background = .terminal_default,
                90...97 => self.current_style.foreground = Color.indexed(@intCast(code - 90 + 8)),
                100...107 => self.current_style.background = Color.indexed(@intCast(code - 100 + 8)),
                else => {},
            }
            index += 1;
        }
        screen.setStyle(self.current_style);
    }

    const ExtendedColor = struct {
        color: Color,
        last_index: usize,
    };

    fn extendedColor(self: *const Parser, index: usize) ?ExtendedColor {
        if (index + 2 >= self.param_count) return null;
        const mode = self.params[index + 1];
        if (mode == 5) {
            return .{
                .color = Color.indexed(@intCast(@min(self.params[index + 2], 255))),
                .last_index = index + 2,
            };
        }
        if (mode != 2 or index + 4 >= self.param_count) return null;
        return .{
            .color = Color.rgb(
                @intCast(@min(self.params[index + 2], 255)),
                @intCast(@min(self.params[index + 3], 255)),
                @intCast(@min(self.params[index + 4], 255)),
            ),
            .last_index = index + 4,
        };
    }

    fn queueResponse(self: *Parser, bytes: []const u8) void {
        const available = self.response.len - self.response_len;
        if (bytes.len > available) return;
        const start: usize = self.response_len;
        @memcpy(self.response[start..][0..bytes.len], bytes);
        self.response_len += @intCast(bytes.len);
    }

    fn queueCellSizeResponse(self: *Parser) void {
        if (self.cell_pixel_width == 0 or self.cell_pixel_height == 0) return;
        var response: [32]u8 = undefined;
        const bytes = std.fmt.bufPrint(
            &response,
            "\x1b[6;{d};{d}t",
            .{ self.cell_pixel_height, self.cell_pixel_width },
        ) catch return;
        self.queueResponse(bytes);
    }

    fn queueCursorPositionResponse(self: *Parser, screen: *const Screen) void {
        var response: [32]u8 = undefined;
        const bytes = std.fmt.bufPrint(
            &response,
            "\x1b[{d};{d}R",
            .{ screen.cursor_row + 1, screen.cursor_col + 1 },
        ) catch return;
        self.queueResponse(bytes);
    }
};

fn kittyQueryId31(command: []const u8) bool {
    const separator = std.mem.indexOfScalar(u8, command, ';') orelse command.len;
    var entries = std.mem.splitScalar(u8, command[1..separator], ',');
    var query = false;
    var id_31 = false;
    while (entries.next()) |entry| {
        if (std.mem.eql(u8, entry, "a=q")) query = true;
        if (std.mem.eql(u8, entry, "i=31")) id_31 = true;
    }
    return query and id_31;
}

test "parser handles fragmented UTF-8 and cursor addressing" {
    var screen = try Screen.init(std.testing.allocator, 8, 3);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "ab\x1b[2;3H\xe2");
    parser.feed(&screen, "\x98\x83");

    try std.testing.expectEqual(@as(u32, 'a'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 0x2603), screen.row(1)[2].codepoint);
}

test "insert line preserves inline TUI content below transient output" {
    var screen = try Screen.init(std.testing.allocator, 32, 4);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b[2;1HConfirm connected devices");
    parser.feed(&screen, "\x1b[2;1H\x1b[LWorking");

    for ("Working", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(1)[column].codepoint);
    for ("Confirm connected devices", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(2)[column].codepoint);
}

test "parser dispatches bounded VT character editing operations" {
    var screen = try Screen.init(std.testing.allocator, 6, 3);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "abcdef\x1b[1;3H\x1b[2@");
    for ("ab  cd", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(0)[column].codepoint);
    parser.feed(&screen, "\x1b[2;1Habcdef\x1b[2;3H\x1b[2P");
    for ("abef  ", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(1)[column].codepoint);
    parser.feed(&screen, "\x1b[3;1Habcdef\x1b[3;3H\x1b[2X");
    for ("ab  ef", 0..) |expected, column|
        try std.testing.expectEqual(@as(u32, expected), screen.row(2)[column].codepoint);
}

test "parser dispatches scrolling regions and reverse index" {
    var screen = try Screen.init(std.testing.allocator, 2, 5);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b[1;1HA\x1b[2;1HB\x1b[3;1HC\x1b[4;1HD\x1b[5;1HE");
    parser.feed(&screen, "\x1b[2;4r\x1b[4;1H\n\x1b[2;1H\x1bM");
    for ("A CDE", 0..) |expected, row_index|
        try std.testing.expectEqual(@as(u32, expected), screen.row(row_index)[0].codepoint);
}

test "parser suppresses control strings and queues capability responses" {
    var screen = try Screen.init(std.testing.allocator, 16, 2);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b]7;file://host/tmp\x1b");
    parser.feed(&screen, "\\ok\x1b[c\x1b[>c\x1b[?u");

    try std.testing.expectEqual(@as(u32, 'o'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'k'), screen.row(0)[1].codepoint);
    try std.testing.expectEqualStrings(
        "\x1b[?1;2c\x1b[>0;100;0c\x1b[?0u",
        parser.pendingResponse(),
    );
    parser.consumeResponse(7);
    try std.testing.expectEqualStrings("\x1b[>0;100;0c\x1b[?0u", parser.pendingResponse());
}

test "device status reports use pane-local cursor coordinates" {
    var screen = try Screen.init(std.testing.allocator, 120, 24);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "ab\x1b[5n\x1b[6n");
    try std.testing.expectEqualStrings("\x1b[0n\x1b[1;3R", parser.pendingResponse());
}

test "parser captures fragmented Kitty APC and answers Tiz probes" {
    var screen = try Screen.init(std.testing.allocator, 16, 2);
    defer screen.deinit();
    var parser: Parser = .{};
    parser.setKittyGraphicsSupported(true);
    parser.setCellSizePixels(9, 18);

    parser.feed(&screen, "\x1b_Gi=31,s=1,v=1,a=q,t=d,f=24;AA");
    try std.testing.expect(parser.takeKittyCommand() == null);
    parser.feed(&screen, "AA\x1b\\\x1b[16t");
    try std.testing.expectEqualStrings(
        "Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA",
        parser.takeKittyCommand().?,
    );
    try std.testing.expectEqualStrings(
        "\x1b_Gi=31;OK\x1b\\\x1b[6;18;9t",
        parser.pendingResponse(),
    );
}

test "parser retains OSC terminal titles without allocation" {
    var screen = try Screen.init(std.testing.allocator, 16, 2);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b]0;shell:~/src\x07");
    try std.testing.expectEqualStrings("shell:~/src", parser.title());
    const first_revision = parser.titleRevision();

    parser.feed(&screen, "\x1b]1;ignored icon name\x07");
    try std.testing.expectEqualStrings("shell:~/src", parser.title());
    try std.testing.expectEqual(first_revision, parser.titleRevision());

    parser.feed(&screen, "\x1b]2;vim — ");
    parser.feed(&screen, "main\x1b\\");
    try std.testing.expectEqualStrings("vim — main", parser.title());
    try std.testing.expect(parser.titleRevision() != first_revision);

    const second_revision = parser.titleRevision();
    parser.feed(&screen, "\x1b]2;vim — main\x07");
    try std.testing.expectEqual(second_revision, parser.titleRevision());
    parser.feed(&screen, "\x1b]2;\x07");
    try std.testing.expectEqualStrings("", parser.title());
}

test "parser retains bounded default-color queries for outer-terminal relay" {
    var screen = try Screen.init(std.testing.allocator, 4, 1);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b]10;?\x1b\\\x1b]11;?\x07");
    const foreground = parser.pendingTerminalQuery().?;
    try std.testing.expectEqual(Parser.TerminalQuery.default_foreground, foreground);
    try std.testing.expectEqualStrings("\x1b]10;?\x1b\\", foreground.sequence());
    parser.consumeTerminalQuery(foreground);
    const background = parser.pendingTerminalQuery().?;
    try std.testing.expectEqual(Parser.TerminalQuery.default_background, background);
    try std.testing.expectEqualStrings("\x1b]11;?\x1b\\", background.sequence());
    parser.consumeTerminalQuery(background);
    try std.testing.expectEqual(@as(?Parser.TerminalQuery, null), parser.pendingTerminalQuery());

    parser.feed(&screen, "\x1b]12;?\x1b\\");
    try std.testing.expectEqual(@as(?Parser.TerminalQuery, null), parser.pendingTerminalQuery());
}

test "parser interns fragmented SGR styles and resets them" {
    var screen = try Screen.init(std.testing.allocator, 8, 2);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b[1;38;2;12;34");
    parser.feed(&screen, ";56mA\x1b[22;39mB");

    const styled = screen.row(0)[0];
    const reset = screen.row(0)[1];
    try std.testing.expect(styled.style_id != 0);
    try std.testing.expect(reset.style_id == 0);
    const value = screen.style(styled.style_id);
    try std.testing.expect(value.attributes & Attribute.bold != 0);
    try std.testing.expectEqual(@as(u24, 0x0c2238), value.foreground.rgbValue());
}

test "erase uses the current background style" {
    var screen = try Screen.init(std.testing.allocator, 4, 1);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "abcd\r\x1b[44m\x1b[K");
    for (screen.row(0)) |cell| {
        try std.testing.expectEqual(@as(u32, ' '), cell.codepoint);
        try std.testing.expect(cell.style_id != 0);
    }
}

test "synchronized output supports fragmented markers and mode queries" {
    var screen = try Screen.init(std.testing.allocator, 8, 2);
    defer screen.deinit();
    var parser: Parser = .{};
    parser.feed(&screen, "\x1b[?2026$p");
    try std.testing.expectEqualStrings("\x1b[?2026;2$y", parser.pendingResponse());
    parser.consumeResponse(parser.pendingResponse().len);
    parser.feed(&screen, "\x1b[?20");
    try std.testing.expect(!parser.synchronized_output);
    parser.feed(&screen, "26h\x1b[2JHELLO\x1b[?2026$p");
    try std.testing.expect(parser.synchronized_output);
    try std.testing.expectEqual(@as(u32, 'H'), screen.row(0)[0].codepoint);
    try std.testing.expectEqualStrings("\x1b[?2026;1$y", parser.pendingResponse());
    parser.feed(&screen, "\x1b[?2026l");
    try std.testing.expect(!parser.synchronized_output);
    parser.feed(&screen, "\x1b[?2026h\x1bc");
    try std.testing.expect(!parser.synchronized_output);
    // Unsupported intermediate sequences must not execute an ordinary CSI.
    parser.feed(&screen, "X\x1b[2$J");
    try std.testing.expectEqual(@as(u32, 'X'), screen.row(0)[0].codepoint);
}

test "DEC private modes expose screen switches and input mode state" {
    var screen = try Screen.init(std.testing.allocator, 2, 2);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(
        &screen,
        "\x1b[?1h\x1b=\x1b[?2004h\x1b[?1002;1006h\x1b[?25l\x1b[?7l\x1b[?1049h",
    );
    const flags = parser.modeFlags();
    try std.testing.expect(flags & modes.application_cursor_keys != 0);
    try std.testing.expect(flags & modes.application_keypad != 0);
    try std.testing.expect(flags & modes.bracketed_paste != 0);
    try std.testing.expect(flags & modes.mouse_button_motion != 0);
    try std.testing.expect(flags & modes.sgr_mouse != 0);
    try std.testing.expect(!screen.cursor_visible);
    try std.testing.expect(!screen.auto_wrap);
    try std.testing.expectEqual(Parser.Action.use_alternate_clear_save, parser.takeAction().?);

    screen.putCodepoint('A');
    screen.putCodepoint('B');
    screen.putCodepoint('C');
    try std.testing.expectEqual(@as(u32, 'A'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(u32, 'C'), screen.row(0)[1].codepoint);

    parser.feed(&screen, "\x1b[?1049l\x1b[?1l\x1b>\x1b[?2004;1002;1006l");
    try std.testing.expectEqual(
        Parser.Action.use_primary_clear_alternate_restore,
        parser.takeAction().?,
    );
    try std.testing.expectEqual(@as(u16, 0), parser.modeFlags());
}

test "Kitty keyboard modes are stacked separately for each screen" {
    var screen = try Screen.init(std.testing.allocator, 2, 2);
    defer screen.deinit();
    var parser: Parser = .{};

    parser.feed(&screen, "\x1b[>9u\x1b[?u");
    try std.testing.expectEqual(@as(u8, 9), modes.keyboardFlags(parser.modeFlags()));
    try std.testing.expectEqualStrings("\x1b[?9u", parser.pendingResponse());
    parser.consumeResponse(parser.pendingResponse().len);

    parser.setAlternateScreen(true);
    try std.testing.expectEqual(@as(u8, 0), modes.keyboardFlags(parser.modeFlags()));
    parser.feed(&screen, "\x1b[=5u");
    try std.testing.expectEqual(@as(u8, 5), modes.keyboardFlags(parser.modeFlags()));

    parser.setAlternateScreen(false);
    parser.feed(&screen, "\x1b[<u");
    try std.testing.expectEqual(@as(u8, 0), modes.keyboardFlags(parser.modeFlags()));
    parser.setAlternateScreen(true);
    try std.testing.expectEqual(@as(u8, 5), modes.keyboardFlags(parser.modeFlags()));
}

test "fragmented OSC 9 notifications and BEL remain separate from display and title" {
    const bytes = "a\x1b]2;codex\x07\x1b]9;Approval requested ✓\x07\x1b]9;Turn complete\x1b\\\x07b";
    for (0..bytes.len + 1) |split| {
        var screen = try Screen.init(std.testing.allocator, 8, 2);
        defer screen.deinit();
        var parser: Parser = .{};
        parser.feed(&screen, bytes[0..split]);
        parser.feed(&screen, bytes[split..]);
        try std.testing.expectEqualStrings("codex", parser.title());
        try std.testing.expectEqual(@as(u32, 'a'), screen.row(0)[0].codepoint);
        try std.testing.expectEqual(@as(u32, 'b'), screen.row(0)[1].codepoint);
        try std.testing.expectEqual(@as(usize, 2), screen.cursor_col);
        try std.testing.expectEqualStrings("Approval requested ✓", parser.notifications.pending().?.text);
        parser.notifications.consume();
        try std.testing.expectEqualStrings("Turn complete", parser.notifications.pending().?.text);
        parser.notifications.consume();
        try std.testing.expectEqual(notifications.Kind.bell, parser.notifications.pending().?.kind);
        parser.notifications.consume();
        try std.testing.expect(parser.notifications.pending() == null);
    }
}

test "invalid and oversized notifications do not escape or corrupt subsequent output" {
    var screen = try Screen.init(std.testing.allocator, 8, 2);
    defer screen.deinit();
    var parser: Parser = .{};
    parser.feed(&screen, "\x1b]9;bad\ntext\x07\x1b]9;bad\xc2\x9ctext\x07\x1b]9;\xff\x07");
    parser.feed(&screen, "\x1b]9;bad\x1b[2J\x07\x1b]52;c;ignored\x07");
    parser.feed(&screen, "\x1b]9;");
    const oversized: [notifications.max_text_bytes + 1]u8 = @splat('x');
    parser.feed(&screen, &oversized);
    parser.feed(&screen, "\x07\x1b]9;OK\x07z");
    try std.testing.expectEqualStrings("OK", parser.notifications.pending().?.text);
    parser.notifications.consume();
    try std.testing.expect(parser.notifications.pending() == null);
    try std.testing.expectEqual(@as(u32, 'z'), screen.row(0)[0].codepoint);
    try std.testing.expectEqual(@as(usize, 1), screen.cursor_col);
}

test "parser tolerates arbitrary bytes" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    var screen = try Screen.init(std.testing.allocator, 16, 4);
    defer screen.deinit();
    var parser: Parser = .{};
    var bytes: [256]u8 = undefined;
    const len: usize = smith.valueRangeAtMost(u16, 0, bytes.len);
    smith.bytes(bytes[0..len]);
    parser.feed(&screen, bytes[0..len]);
    for (0..screen.rows) |row_index| {
        const cells = screen.row(row_index);
        for (cells, 0..) |cell, column| switch (cell.width) {
            0 => try std.testing.expect(column != 0 and cells[column - 1].width == 2),
            1 => {},
            2 => try std.testing.expect(column + 1 < cells.len and cells[column + 1].width == 0),
            else => return error.InvalidCellWidth,
        };
    }
}
