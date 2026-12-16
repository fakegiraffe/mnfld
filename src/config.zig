//! Strict cold-path runtime configuration. The shipped config file is the
//! authoritative default set; user files apply bounded partial overrides.

const std = @import("std");
const platform = @import("platform.zig");
const os = platform.os;
const model = @import("model.zig");
const screen = @import("terminal/screen.zig");
const graphics = @import("terminal/graphics.zig");

pub const max_source_size = 32 * 1024;
pub const max_terminal_name_len = 64;
pub const max_wheel_scroll_lines: usize = 100;
pub const default_popup_max: usize = 4;
pub const default_tab_max: usize = 16;
pub const default_source = @import("config_defaults").source;

pub const StatusPosition = enum {
    top,
    bottom,
};

pub const PaneFrames = enum {
    full,
    dividers,
};

pub const Config = struct {
    terminal_bytes: [max_terminal_name_len]u8 = @as([max_terminal_name_len]u8, @splat(0)),
    terminal_len: u8 = 0,
    colorterm_bytes: [max_terminal_name_len]u8 = @as([max_terminal_name_len]u8, @splat(0)),
    colorterm_len: u8 = 0,
    scrollback_lines: usize = 0,
    scrollback_bytes: usize = 0,
    wheel_scroll_lines: usize = 0,
    status_position: StatusPosition = .top,
    pane_frames: PaneFrames = .full,
    popup_max: usize = 0,
    tab_max: usize = 0,
    graphics_bytes: usize = 0,
    prefix: u8 = 0,
    tab_prefix: u8 = 0,
    pane_prefix: u8 = 0,
    resize_prefix: u8 = 0,

    pub fn terminal(self: *const Config) []const u8 {
        return self.terminal_bytes[0..self.terminal_len];
    }

    pub fn colorterm(self: *const Config) []const u8 {
        return self.colorterm_bytes[0..self.colorterm_len];
    }
};

const Key = enum(u4) {
    terminal_term,
    terminal_colorterm,
    scrollback_lines,
    scrollback_bytes,
    scrollback_wheel_lines,
    status_position,
    pane_frames,
    popup_max,
    session_max_tabs,
    graphics_max_bytes,
    input_prefix,
    input_tab_prefix,
    input_pane_prefix,
    input_resize_prefix,
};

const KeyEntry = struct { name: []const u8, key: Key };
const keys = [_]KeyEntry{
    .{ .name = "terminal.term", .key = .terminal_term },
    .{ .name = "terminal.colorterm", .key = .terminal_colorterm },
    .{ .name = "scrollback.lines", .key = .scrollback_lines },
    .{ .name = "scrollback.bytes", .key = .scrollback_bytes },
    .{ .name = "scrollback.wheel_lines", .key = .scrollback_wheel_lines },
    .{ .name = "status.position", .key = .status_position },
    .{ .name = "pane.frames", .key = .pane_frames },
    .{ .name = "popup.max", .key = .popup_max },
    .{ .name = "session.max_tabs", .key = .session_max_tabs },
    .{ .name = "graphics.max_bytes", .key = .graphics_max_bytes },
    .{ .name = "input.prefix", .key = .input_prefix },
    .{ .name = "input.tab_prefix", .key = .input_tab_prefix },
    .{ .name = "input.pane_prefix", .key = .input_pane_prefix },
    .{ .name = "input.resize_prefix", .key = .input_resize_prefix },
};
const all_keys_seen: u16 = (@as(u16, 1) << keys.len) - 1;

pub fn defaults() Config {
    var result: Config = .{};
    parseInto(&result, default_source, true) catch
        @panic("invalid embedded Manifold configuration");
    return result;
}

pub fn load(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !Config {
    const explicit = environment.get("MNFLD_CONFIG");
    const path = if (explicit) |value|
        value
    else if (environment.get("XDG_CONFIG_HOME")) |base|
        try std.fmt.allocPrint(allocator, "{s}/mnfld/mnfld.conf", .{base})
    else if (environment.get("HOME")) |home|
        try std.fmt.allocPrint(allocator, "{s}/.config/mnfld/mnfld.conf", .{home})
    else
        return defaults();

    return loadFile(path) catch |err| switch (err) {
        error.FileNotFound => if (explicit == null) return defaults() else return err,
        else => return err,
    };
}

pub fn loadFile(path: []const u8) !Config {
    const fd = std.posix.openat(
        std.posix.AT.FDCWD,
        path,
        .{ .ACCMODE = .RDONLY, .CLOEXEC = true },
        0,
    ) catch |err| return err;
    defer _ = os.close(fd);

    var source: [max_source_size + 1]u8 = undefined;
    var length: usize = 0;
    while (length < source.len) {
        const amount = try std.posix.read(fd, source[length..]);
        if (amount == 0) break;
        length += amount;
    }
    if (length > max_source_size) return error.ConfigFileTooLarge;
    return parse(source[0..length]);
}

pub fn parse(source: []const u8) !Config {
    if (source.len > max_source_size) return error.ConfigFileTooLarge;
    var result = defaults();
    try parseInto(&result, source, false);
    return result;
}

fn parseInto(result: *Config, source: []const u8, require_all: bool) !void {
    var seen: u16 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse
            return error.InvalidConfigLine;
        const name = std.mem.trim(u8, line[0..equals], " \t");
        const value = std.mem.trim(u8, line[equals + 1 ..], " \t");
        const key = findKey(name) orelse return error.UnknownConfigKey;
        const bit = @as(u16, 1) << @backingInt(key);
        if (seen & bit != 0) return error.DuplicateConfigKey;
        seen |= bit;
        try apply(result, key, value);
    }
    if (require_all and seen != all_keys_seen) return error.IncompleteDefaultConfig;
    try validateControlBindings(result);
}

fn findKey(name: []const u8) ?Key {
    for (keys) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.key;
    }
    return null;
}

fn apply(result: *Config, key: Key, value: []const u8) !void {
    switch (key) {
        .terminal_term => try setTerminalName(
            &result.terminal_bytes,
            &result.terminal_len,
            try quoted(value),
        ),
        .terminal_colorterm => try setTerminalName(
            &result.colorterm_bytes,
            &result.colorterm_len,
            try quoted(value),
        ),
        .scrollback_lines => result.scrollback_lines = try boundedInteger(
            value,
            0,
            screen.max_scrollback_rows,
        ),
        .scrollback_bytes => result.scrollback_bytes = try boundedInteger(
            value,
            0,
            screen.max_scrollback_bytes,
        ),
        .scrollback_wheel_lines => result.wheel_scroll_lines = try boundedInteger(
            value,
            1,
            max_wheel_scroll_lines,
        ),
        .status_position => result.status_position = try statusPosition(try quoted(value)),
        .pane_frames => result.pane_frames = try paneFrames(try quoted(value)),
        .popup_max => result.popup_max = try boundedInteger(
            value,
            0,
            model.max_popups_per_tab,
        ),
        .session_max_tabs => result.tab_max = try boundedInteger(
            value,
            1,
            model.max_tabs,
        ),
        .graphics_max_bytes => result.graphics_bytes = try boundedInteger(
            value,
            0,
            graphics.hard_max_bytes_per_pane,
        ),
        .input_prefix => result.prefix = try controlByte(try quoted(value)),
        .input_tab_prefix => result.tab_prefix = try controlByte(try quoted(value)),
        .input_pane_prefix => result.pane_prefix = try controlByte(try quoted(value)),
        .input_resize_prefix => result.resize_prefix = try controlByte(try quoted(value)),
    }
}

fn statusPosition(value: []const u8) !StatusPosition {
    if (std.mem.eql(u8, value, "top")) return .top;
    if (std.mem.eql(u8, value, "bottom")) return .bottom;
    return error.InvalidConfigValue;
}

fn paneFrames(value: []const u8) !PaneFrames {
    if (std.mem.eql(u8, value, "full")) return .full;
    if (std.mem.eql(u8, value, "dividers")) return .dividers;
    return error.InvalidConfigValue;
}

fn validateControlBindings(result: *const Config) !void {
    const bindings = [_]u8{
        result.prefix,
        result.tab_prefix,
        result.pane_prefix,
        result.resize_prefix,
    };
    for (bindings, 0..) |binding, index| {
        for (bindings[index + 1 ..]) |candidate| {
            if (binding == candidate) return error.DuplicateControlBinding;
        }
    }
}

fn quoted(value: []const u8) ![]const u8 {
    if (value.len < 2 or value[0] != '"' or value[value.len - 1] != '"')
        return error.InvalidConfigValue;
    const inner = value[1 .. value.len - 1];
    if (std.mem.indexOfAny(u8, inner, "\"\\\r\n") != null)
        return error.InvalidConfigValue;
    return inner;
}

fn setTerminalName(
    destination: *[max_terminal_name_len]u8,
    length: *u8,
    value: []const u8,
) !void {
    if (value.len == 0 or value.len > destination.len) return error.InvalidConfigValue;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and
            byte != '.' and byte != '+') return error.InvalidConfigValue;
    }
    @memset(destination, 0);
    @memcpy(destination[0..value.len], value);
    length.* = @intCast(value.len);
}

fn boundedInteger(value: []const u8, minimum: usize, maximum: usize) !usize {
    const parsed = std.fmt.parseInt(usize, value, 10) catch
        return error.InvalidConfigValue;
    if (parsed < minimum or parsed > maximum) return error.ConfigValueOutOfRange;
    return parsed;
}

fn controlByte(value: []const u8) !u8 {
    if (value.len != "Ctrl-a".len or !std.mem.eql(u8, value[0..5], "Ctrl-"))
        return error.InvalidConfigValue;
    const key = std.ascii.toLower(value[5]);
    if (key >= 'a' and key <= 'z') return key & 0x1f;
    return switch (key) {
        '@' => 0,
        '[' => 0x1b,
        '\\' => 0x1c,
        ']' => 0x1d,
        '^' => 0x1e,
        '_' => 0x1f,
        '?' => 0x7f,
        else => error.InvalidConfigValue,
    };
}

test "shipped config is the complete authoritative default" {
    const value = defaults();
    try std.testing.expectEqualStrings("screen-256color", value.terminal());
    try std.testing.expectEqualStrings("truecolor", value.colorterm());
    try std.testing.expectEqual(screen.max_scrollback_rows, value.scrollback_lines);
    try std.testing.expectEqual(screen.max_scrollback_bytes, value.scrollback_bytes);
    try std.testing.expectEqual(@as(usize, 3), value.wheel_scroll_lines);
    try std.testing.expectEqual(StatusPosition.top, value.status_position);
    try std.testing.expectEqual(PaneFrames.full, value.pane_frames);
    try std.testing.expectEqual(default_popup_max, value.popup_max);
    try std.testing.expectEqual(default_tab_max, value.tab_max);
    try std.testing.expectEqual(graphics.default_max_bytes_per_pane, value.graphics_bytes);
    try std.testing.expectEqual(@as(u8, 0x02), value.prefix);
    try std.testing.expectEqual(@as(u8, 0x14), value.tab_prefix);
    try std.testing.expectEqual(@as(u8, 0x10), value.pane_prefix);
    try std.testing.expectEqual(@as(u8, 0x0e), value.resize_prefix);
}

test "config parser applies bounded partial overrides" {
    const value = try parse(
        \\terminal.term = "mnfld-test"
        \\scrollback.lines = 2500
        \\scrollback.bytes = 1048576
        \\scrollback.wheel_lines = 5
        \\status.position = "bottom"
        \\pane.frames = "dividers"
        \\popup.max = 8
        \\session.max_tabs = 24
        \\graphics.max_bytes = 1048576
        \\input.prefix = "Ctrl-a"
        \\input.resize_prefix = "Ctrl-r"
    );
    try std.testing.expectEqualStrings("mnfld-test", value.terminal());
    try std.testing.expectEqualStrings("truecolor", value.colorterm());
    try std.testing.expectEqual(@as(usize, 2500), value.scrollback_lines);
    try std.testing.expectEqual(@as(usize, 1_048_576), value.scrollback_bytes);
    try std.testing.expectEqual(@as(usize, 5), value.wheel_scroll_lines);
    try std.testing.expectEqual(StatusPosition.bottom, value.status_position);
    try std.testing.expectEqual(PaneFrames.dividers, value.pane_frames);
    try std.testing.expectEqual(@as(usize, 8), value.popup_max);
    try std.testing.expectEqual(@as(usize, 24), value.tab_max);
    try std.testing.expectEqual(@as(usize, 1_048_576), value.graphics_bytes);
    try std.testing.expectEqual(@as(u8, 0x01), value.prefix);
    try std.testing.expectEqual(@as(u8, 0x14), value.tab_prefix);
    try std.testing.expectEqual(@as(u8, 0x10), value.pane_prefix);
    try std.testing.expectEqual(@as(u8, 0x12), value.resize_prefix);
}

test "config parser rejects unsafe values typos and duplicates" {
    try std.testing.expectError(
        error.ConfigValueOutOfRange,
        parse("scrollback.lines = 10001"),
    );
    try std.testing.expectError(
        error.UnknownConfigKey,
        parse("scrollback.line = 10"),
    );
    try std.testing.expectError(
        error.DuplicateConfigKey,
        parse("input.prefix = \"Ctrl-a\"\ninput.prefix = \"Ctrl-c\""),
    );
    try std.testing.expectError(
        error.InvalidConfigValue,
        parse("terminal.term = \"screen 256color\""),
    );
    try std.testing.expectError(
        error.DuplicateControlBinding,
        parse("input.tab_prefix = \"Ctrl-b\""),
    );
    try std.testing.expectError(
        error.DuplicateControlBinding,
        parse("input.resize_prefix = \"Ctrl-p\""),
    );
    try std.testing.expectError(
        error.InvalidConfigValue,
        parse("status.position = \"left\""),
    );
    try std.testing.expectError(
        error.InvalidConfigValue,
        parse("pane.frames = \"rounded\""),
    );
    try std.testing.expectError(
        error.ConfigValueOutOfRange,
        parse("popup.max = 16"),
    );
    try std.testing.expectError(
        error.ConfigValueOutOfRange,
        parse("session.max_tabs = 33"),
    );
    try std.testing.expectError(
        error.ConfigValueOutOfRange,
        parse("graphics.max_bytes = 16777217"),
    );
}
