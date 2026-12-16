//! Cold-path theme loading. A theme is parsed once by the attaching client;
//! render-time color lookup is a fixed array access with no allocation or I/O.

const std = @import("std");
const defaults = @import("defaults.zig");
const platform = @import("platform.zig");
const os = platform.os;

pub const Rgb = defaults.Rgb;
pub const max_source_size = 32 * 1024;

pub const Theme = struct {
    /// Null terminal colors remain owned by the host terminal. An explicit
    /// theme entry replaces only that exact default or ANSI palette slot.
    terminal_background: ?Rgb,
    terminal_foreground: ?Rgb,
    ansi: [16]?Rgb,
    status_background: Rgb,
    status_foreground: Rgb,
    status_accent: Rgb,
    status_clock_foreground: Rgb,
    status_clock_icon_foreground: Rgb,
    status_inactive_background: Rgb,
    status_active_background: Rgb,
    status_active_foreground: Rgb,
    status_active_number_foreground: Rgb,
    status_active_name_foreground: Rgb,
    status_normal_mode_background: Rgb,
    status_locked_mode_background: Rgb,
    status_tab_mode_background: Rgb,
    status_pane_mode_background: Rgb,
    status_resize_mode_background: Rgb,
    status_rename_mode_background: Rgb,
    status_search_mode_background: Rgb,
    status_tmux_mode_background: Rgb,
    search_match_background: Rgb,
    search_match_foreground: Rgb,
    search_current_match_background: Rgb,
    search_current_match_foreground: Rgb,
    selection_background: Rgb,
    selection_foreground: Rgb,
    pane_active_border: Rgb,
    pane_zoom_border: Rgb,
    pane_tab_mode_border: Rgb,
    pane_pane_mode_border: Rgb,
    pane_search_mode_border: Rgb,
    pane_inactive_border: Rgb,
    pane_active_icon: Rgb,
    pane_inactive_icon: Rgb,
    pane_active_title: Rgb,
    pane_inactive_title: Rgb,
    pane_active_scrollback: Rgb,
    pane_inactive_scrollback: Rgb,

    pub fn ansiColor(self: *const Theme, index: u8) ?Rgb {
        std.debug.assert(index < self.ansi.len);
        return self.ansi[index];
    }
};

pub const builtin: Theme = .{
    .terminal_background = null,
    .terminal_foreground = null,
    .ansi = @splat(null),
    .status_background = defaults.status.background,
    .status_foreground = defaults.status.clock_foreground,
    .status_accent = defaults.theme.cyan,
    .status_clock_foreground = defaults.status.clock_foreground,
    .status_clock_icon_foreground = defaults.status.clock_icon_foreground,
    .status_inactive_background = defaults.status.inactive_tab_background,
    .status_active_background = defaults.status.active_tab_background,
    .status_active_foreground = defaults.theme.background,
    .status_active_number_foreground = defaults.theme.background,
    .status_active_name_foreground = defaults.theme.white,
    .status_normal_mode_background = defaults.status.active_tab_background,
    .status_locked_mode_background = defaults.theme.magenta,
    .status_tab_mode_background = defaults.theme.orange,
    .status_pane_mode_background = defaults.theme.cyan,
    .status_resize_mode_background = defaults.theme.yellow,
    .status_rename_mode_background = defaults.theme.yellow,
    .status_search_mode_background = .hex(0xffff00),
    .status_tmux_mode_background = defaults.theme.magenta,
    .search_match_background = defaults.theme.yellow,
    .search_match_foreground = defaults.theme.background,
    .search_current_match_background = defaults.theme.magenta,
    .search_current_match_foreground = defaults.theme.background,
    .selection_background = .hex(0x4a4a4a),
    .selection_foreground = defaults.theme.white,
    .pane_active_border = defaults.theme.frame_active,
    .pane_zoom_border = defaults.theme.magenta,
    .pane_tab_mode_border = defaults.theme.orange,
    .pane_pane_mode_border = defaults.theme.magenta,
    .pane_search_mode_border = .hex(0xffff00),
    .pane_inactive_border = defaults.theme.frame_inactive,
    .pane_active_icon = defaults.theme.frame_icon_active,
    .pane_inactive_icon = defaults.theme.frame_icon_inactive,
    .pane_active_title = defaults.theme.frame_title_active,
    .pane_inactive_title = defaults.theme.frame_title_inactive,
    .pane_active_scrollback = defaults.theme.frame_scrollback_active,
    .pane_inactive_scrollback = defaults.theme.frame_scrollback_inactive,
};

const Key = enum(u6) {
    terminal_background,
    terminal_foreground,
    ansi_black,
    ansi_red,
    ansi_green,
    ansi_yellow,
    ansi_blue,
    ansi_magenta,
    ansi_cyan,
    ansi_white,
    ansi_bright_black,
    ansi_bright_red,
    ansi_bright_green,
    ansi_bright_yellow,
    ansi_bright_blue,
    ansi_bright_magenta,
    ansi_bright_cyan,
    ansi_bright_white,
    status_background,
    status_foreground,
    status_accent,
    status_clock_foreground,
    status_clock_icon_foreground,
    status_inactive_background,
    status_active_background,
    status_active_foreground,
    status_active_number_foreground,
    status_active_name_foreground,
    status_normal_mode_background,
    status_locked_mode_background,
    status_tab_mode_background,
    status_pane_mode_background,
    status_resize_mode_background,
    status_rename_mode_background,
    status_search_mode_background,
    status_tmux_mode_background,
    search_match_background,
    search_match_foreground,
    search_current_match_background,
    search_current_match_foreground,
    selection_background,
    selection_foreground,
    pane_active_border,
    pane_zoom_border,
    pane_tab_mode_border,
    pane_pane_mode_border,
    pane_search_mode_border,
    pane_inactive_border,
    pane_active_icon,
    pane_inactive_icon,
    pane_active_title,
    pane_inactive_title,
    pane_active_scrollback,
    pane_inactive_scrollback,
};

const KeyEntry = struct { name: []const u8, key: Key };
const keys = [_]KeyEntry{
    .{ .name = "terminal.background", .key = .terminal_background },
    .{ .name = "terminal.foreground", .key = .terminal_foreground },
    .{ .name = "ansi.black", .key = .ansi_black },
    .{ .name = "ansi.red", .key = .ansi_red },
    .{ .name = "ansi.green", .key = .ansi_green },
    .{ .name = "ansi.yellow", .key = .ansi_yellow },
    .{ .name = "ansi.blue", .key = .ansi_blue },
    .{ .name = "ansi.magenta", .key = .ansi_magenta },
    .{ .name = "ansi.cyan", .key = .ansi_cyan },
    .{ .name = "ansi.white", .key = .ansi_white },
    .{ .name = "ansi.bright_black", .key = .ansi_bright_black },
    .{ .name = "ansi.bright_red", .key = .ansi_bright_red },
    .{ .name = "ansi.bright_green", .key = .ansi_bright_green },
    .{ .name = "ansi.bright_yellow", .key = .ansi_bright_yellow },
    .{ .name = "ansi.bright_blue", .key = .ansi_bright_blue },
    .{ .name = "ansi.bright_magenta", .key = .ansi_bright_magenta },
    .{ .name = "ansi.bright_cyan", .key = .ansi_bright_cyan },
    .{ .name = "ansi.bright_white", .key = .ansi_bright_white },
    .{ .name = "status.background", .key = .status_background },
    .{ .name = "status.foreground", .key = .status_foreground },
    .{ .name = "status.accent", .key = .status_accent },
    .{ .name = "status.clock_foreground", .key = .status_clock_foreground },
    .{ .name = "status.clock_icon_foreground", .key = .status_clock_icon_foreground },
    .{ .name = "status.inactive_background", .key = .status_inactive_background },
    .{ .name = "status.active_background", .key = .status_active_background },
    .{ .name = "status.active_foreground", .key = .status_active_foreground },
    .{ .name = "status.active_number_foreground", .key = .status_active_number_foreground },
    .{ .name = "status.active_name_foreground", .key = .status_active_name_foreground },
    .{ .name = "status.normal_mode_background", .key = .status_normal_mode_background },
    .{ .name = "status.locked_mode_background", .key = .status_locked_mode_background },
    .{ .name = "status.tab_mode_background", .key = .status_tab_mode_background },
    .{ .name = "status.pane_mode_background", .key = .status_pane_mode_background },
    .{ .name = "status.resize_mode_background", .key = .status_resize_mode_background },
    .{ .name = "status.rename_mode_background", .key = .status_rename_mode_background },
    .{ .name = "status.search_mode_background", .key = .status_search_mode_background },
    .{ .name = "status.tmux_mode_background", .key = .status_tmux_mode_background },
    .{ .name = "search.match_background", .key = .search_match_background },
    .{ .name = "search.match_foreground", .key = .search_match_foreground },
    .{ .name = "search.current_match_background", .key = .search_current_match_background },
    .{ .name = "search.current_match_foreground", .key = .search_current_match_foreground },
    .{ .name = "selection.background", .key = .selection_background },
    .{ .name = "selection.foreground", .key = .selection_foreground },
    .{ .name = "pane.active_border", .key = .pane_active_border },
    .{ .name = "pane.zoom_border", .key = .pane_zoom_border },
    .{ .name = "pane.tab_mode_border", .key = .pane_tab_mode_border },
    .{ .name = "pane.pane_mode_border", .key = .pane_pane_mode_border },
    .{ .name = "pane.search_mode_border", .key = .pane_search_mode_border },
    .{ .name = "pane.inactive_border", .key = .pane_inactive_border },
    .{ .name = "pane.active_icon", .key = .pane_active_icon },
    .{ .name = "pane.inactive_icon", .key = .pane_inactive_icon },
    .{ .name = "pane.active_title", .key = .pane_active_title },
    .{ .name = "pane.inactive_title", .key = .pane_inactive_title },
    .{ .name = "pane.active_scrollback", .key = .pane_active_scrollback },
    .{ .name = "pane.inactive_scrollback", .key = .pane_inactive_scrollback },
};

pub fn load(
    allocator: std.mem.Allocator,
    environment: *const std.process.Environ.Map,
) !Theme {
    const explicit = environment.get("MNFLD_THEME");
    const path = if (explicit) |value|
        value
    else if (environment.get("XDG_CONFIG_HOME")) |base|
        try std.fmt.allocPrint(allocator, "{s}/mnfld/theme.conf", .{base})
    else if (environment.get("HOME")) |home|
        try std.fmt.allocPrint(allocator, "{s}/.config/mnfld/theme.conf", .{home})
    else
        return builtin;

    return loadFile(path) catch |err| switch (err) {
        error.FileNotFound => if (explicit == null) return builtin else return err,
        else => return err,
    };
}

pub fn loadFile(path: []const u8) !Theme {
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
    if (length > max_source_size) return error.ThemeFileTooLarge;
    return parse(source[0..length]);
}

pub fn parse(source: []const u8) !Theme {
    if (source.len > max_source_size) return error.ThemeFileTooLarge;
    var result = builtin;
    var seen: u64 = 0;
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, line, '=') orelse
            return error.InvalidThemeLine;
        const name = std.mem.trim(u8, line[0..equals], " \t");
        const value_text = std.mem.trim(u8, line[equals + 1 ..], " \t");
        const key = findKey(name) orelse return error.UnknownThemeKey;
        const bit = @as(u64, 1) << @backingInt(key);
        if (seen & bit != 0) return error.DuplicateThemeKey;
        seen |= bit;
        apply(&result, key, try parseColor(value_text));
    }
    return result;
}

fn findKey(name: []const u8) ?Key {
    for (keys) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.key;
    }
    return null;
}

fn parseColor(text: []const u8) !Rgb {
    const value = if (text.len == 9 and text[0] == '"' and text[8] == '"')
        text[1..8]
    else if (text.len == 7)
        text
    else
        return error.InvalidThemeColor;
    if (value[0] != '#') return error.InvalidThemeColor;
    return .hex(std.fmt.parseInt(u24, value[1..], 16) catch
        return error.InvalidThemeColor);
}

fn apply(result: *Theme, key: Key, color: Rgb) void {
    switch (key) {
        .terminal_background => result.terminal_background = color,
        .terminal_foreground => result.terminal_foreground = color,
        .ansi_black => result.ansi[0] = color,
        .ansi_red => result.ansi[1] = color,
        .ansi_green => result.ansi[2] = color,
        .ansi_yellow => result.ansi[3] = color,
        .ansi_blue => result.ansi[4] = color,
        .ansi_magenta => result.ansi[5] = color,
        .ansi_cyan => result.ansi[6] = color,
        .ansi_white => result.ansi[7] = color,
        .ansi_bright_black => result.ansi[8] = color,
        .ansi_bright_red => result.ansi[9] = color,
        .ansi_bright_green => result.ansi[10] = color,
        .ansi_bright_yellow => result.ansi[11] = color,
        .ansi_bright_blue => result.ansi[12] = color,
        .ansi_bright_magenta => result.ansi[13] = color,
        .ansi_bright_cyan => result.ansi[14] = color,
        .ansi_bright_white => result.ansi[15] = color,
        .status_background => result.status_background = color,
        .status_foreground => result.status_foreground = color,
        .status_accent => result.status_accent = color,
        .status_clock_foreground => result.status_clock_foreground = color,
        .status_clock_icon_foreground => result.status_clock_icon_foreground = color,
        .status_inactive_background => result.status_inactive_background = color,
        .status_active_background => result.status_active_background = color,
        .status_active_foreground => result.status_active_foreground = color,
        .status_active_number_foreground => result.status_active_number_foreground = color,
        .status_active_name_foreground => result.status_active_name_foreground = color,
        .status_normal_mode_background => result.status_normal_mode_background = color,
        .status_locked_mode_background => result.status_locked_mode_background = color,
        .status_tab_mode_background => result.status_tab_mode_background = color,
        .status_pane_mode_background => result.status_pane_mode_background = color,
        .status_resize_mode_background => result.status_resize_mode_background = color,
        .status_rename_mode_background => result.status_rename_mode_background = color,
        .status_search_mode_background => result.status_search_mode_background = color,
        .status_tmux_mode_background => result.status_tmux_mode_background = color,
        .search_match_background => result.search_match_background = color,
        .search_match_foreground => result.search_match_foreground = color,
        .search_current_match_background => result.search_current_match_background = color,
        .search_current_match_foreground => result.search_current_match_foreground = color,
        .selection_background => result.selection_background = color,
        .selection_foreground => result.selection_foreground = color,
        .pane_active_border => result.pane_active_border = color,
        .pane_zoom_border => result.pane_zoom_border = color,
        .pane_tab_mode_border => result.pane_tab_mode_border = color,
        .pane_pane_mode_border => result.pane_pane_mode_border = color,
        .pane_search_mode_border => result.pane_search_mode_border = color,
        .pane_inactive_border => result.pane_inactive_border = color,
        .pane_active_icon => result.pane_active_icon = color,
        .pane_inactive_icon => result.pane_inactive_icon = color,
        .pane_active_title => result.pane_active_title = color,
        .pane_inactive_title => result.pane_inactive_title = color,
        .pane_active_scrollback => result.pane_active_scrollback = color,
        .pane_inactive_scrollback => result.pane_inactive_scrollback = color,
    }
}

test "theme parser supports partial overrides" {
    const value = try parse(
        \\# only changed colors differ from the builtin
        \\terminal.background = "#010203"
        \\ansi.bright_cyan = "#a0b0c0"
        \\status.accent = #112233
        \\status.clock_foreground = #223344
        \\status.clock_icon_foreground = #334455
        \\status.locked_mode_background = #3f4f5f
        \\status.pane_mode_background = #445566
        \\status.resize_mode_background = #506070
        \\status.search_mode_background = #607080
        \\status.active_number_foreground = #708090
        \\status.active_name_foreground = #8090a0
        \\search.match_background = #90a0b0
        \\search.match_foreground = #a0b0c0
        \\search.current_match_background = #b0c0d0
        \\search.current_match_foreground = #c0d0e0
        \\selection.background = #4a4b4c
        \\selection.foreground = #d0e0f0
        \\pane.active_icon = #556677
        \\pane.zoom_border = #68798a
        \\pane.inactive_scrollback = #667788
        \\pane.tab_mode_border = #778899
        \\pane.pane_mode_border = #8899aa
        \\pane.search_mode_border = #99aabb
    );
    try std.testing.expectEqual(@as(u8, 1), value.terminal_background.?.r);
    try std.testing.expectEqual(@as(u8, 0xb0), value.ansi[14].?.g);
    try std.testing.expectEqual(@as(u8, 0x33), value.status_accent.b);
    try std.testing.expectEqual(@as(u8, 0x44), value.status_clock_foreground.b);
    try std.testing.expectEqual(@as(u8, 0x55), value.status_clock_icon_foreground.b);
    try std.testing.expectEqual(@as(u8, 0x4f), value.status_locked_mode_background.g);
    try std.testing.expectEqual(@as(u8, 0x55), value.status_pane_mode_background.g);
    try std.testing.expectEqual(@as(u8, 0x60), value.status_resize_mode_background.g);
    try std.testing.expectEqual(@as(u8, 0x70), value.status_search_mode_background.g);
    try std.testing.expectEqual(@as(u8, 0x80), value.status_active_number_foreground.g);
    try std.testing.expectEqual(@as(u8, 0x90), value.status_active_name_foreground.g);
    try std.testing.expectEqual(@as(u8, 0xa0), value.search_match_background.g);
    try std.testing.expectEqual(@as(u8, 0xb0), value.search_match_foreground.g);
    try std.testing.expectEqual(@as(u8, 0xc0), value.search_current_match_background.g);
    try std.testing.expectEqual(@as(u8, 0xd0), value.search_current_match_foreground.g);
    try std.testing.expectEqual(@as(u8, 0x4b), value.selection_background.g);
    try std.testing.expectEqual(@as(u8, 0xe0), value.selection_foreground.g);
    try std.testing.expectEqual(@as(u8, 0x66), value.pane_active_icon.g);
    try std.testing.expectEqual(@as(u8, 0x79), value.pane_zoom_border.g);
    try std.testing.expectEqual(@as(u8, 0x88), value.pane_inactive_scrollback.b);
    try std.testing.expectEqual(@as(u8, 0x99), value.pane_tab_mode_border.b);
    try std.testing.expectEqual(@as(u8, 0xaa), value.pane_pane_mode_border.b);
    try std.testing.expectEqual(@as(u8, 0xbb), value.pane_search_mode_border.b);
    try std.testing.expectEqual(builtin.ansi[1], value.ansi[1]);
    try std.testing.expectEqual(null, value.terminal_foreground);
}

test "builtin terminal palette is inherited from the host" {
    try std.testing.expectEqual(null, builtin.terminal_background);
    try std.testing.expectEqual(null, builtin.terminal_foreground);
    for (builtin.ansi) |color| try std.testing.expectEqual(null, color);
}

test "theme parser rejects typos duplicates and malformed colors" {
    try std.testing.expectError(error.UnknownThemeKey, parse("ansi.reed = \"#ffffff\""));
    try std.testing.expectError(
        error.DuplicateThemeKey,
        parse("ansi.red = \"#ffffff\"\nansi.red = \"#000000\""),
    );
    try std.testing.expectError(error.InvalidThemeColor, parse("ansi.red = \"red\""));
}
