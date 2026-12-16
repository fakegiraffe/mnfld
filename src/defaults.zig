//! Native defaults inspired by Zellij and zjstatus.
//! They are compile-time data: reading them never allocates or performs I/O.

const std = @import("std");

pub const Rgb = packed struct(u24) {
    b: u8,
    g: u8,
    r: u8,

    pub fn hex(value: u24) Rgb {
        return .{
            .r = @truncate(value >> 16),
            .g = @truncate(value >> 8),
            .b = @truncate(value),
        };
    }
};

pub const Theme = struct {
    background: Rgb,
    foreground: Rgb,
    black: Rgb,
    red: Rgb,
    green: Rgb,
    yellow: Rgb,
    blue: Rgb,
    magenta: Rgb,
    orange: Rgb,
    cyan: Rgb,
    white: Rgb,
    frame_inactive: Rgb,
    frame_active: Rgb,
    frame_icon_active: Rgb,
    frame_icon_inactive: Rgb,
    frame_title_active: Rgb,
    frame_title_inactive: Rgb,
    frame_scrollback_active: Rgb,
    frame_scrollback_inactive: Rgb,
};

pub const theme: Theme = .{
    .background = .hex(0x080713),
    .foreground = .hex(0xead9dc),
    .black = .hex(0x11112d),
    .red = .hex(0xff416c),
    .green = .hex(0xff79c6),
    .yellow = .hex(0xffd166),
    .blue = .hex(0x68a9ff),
    .magenta = .hex(0xff3f9f),
    .orange = .hex(0xff7138),
    .cyan = .hex(0x42e8ff),
    .white = .hex(0xfff0e5),
    .frame_inactive = .hex(0x30313a),
    .frame_active = .hex(0x42e8ff),
    .frame_icon_active = .hex(0xff3f9f),
    .frame_icon_inactive = .hex(0x71304f),
    .frame_title_active = .hex(0x82f1ff),
    .frame_title_inactive = .hex(0x4d7180),
    .frame_scrollback_active = .hex(0x68a9ff),
    .frame_scrollback_inactive = .hex(0x344a66),
};

pub const Mode = enum(u8) {
    normal,
    locked,
    resize,
    pane,
    move,
    tab,
    scroll,
    enter_search,
    search,
    rename_tab,
    rename_pane,
    session,
    prompt,
    tmux,
};

pub const TiledLayout = enum(u8) {
    vertical,
    horizontal,
    stacked,
};

pub const FloatingLayout = enum(u8) {
    staggered,
    enlarged,
    spread,
};

pub const Status = struct {
    rows: u8 = 1,
    background: Rgb = .hex(0x181926),
    clock_foreground: Rgb = .hex(0x6377a5),
    clock_icon_foreground: Rgb = .hex(0xff3f9f),
    inactive_tab_background: Rgb = .hex(0x1c1c1c),
    active_tab_background: Rgb = .hex(0x1e90ff),
    clock_icon: []const u8 = " ",
    session_label: []const u8 = "MNF:",
    tab_separator: []const u8 = "  ",
    sync_indicator: []const u8 = "  ",
    fullscreen_indicator: []const u8 = "  ",
    floating_indicator: []const u8 = " ﱙ ",
};

pub const status: Status = .{};

test "Cyber theme defaults remain exact" {
    try std.testing.expectEqual(@as(u8, 0x42), theme.cyan.r);
    try std.testing.expectEqual(@as(u8, 0xe8), theme.cyan.g);
    try std.testing.expectEqual(@as(u8, 0xff), theme.cyan.b);
    try std.testing.expectEqual(@as(u8, 1), status.rows);
    try std.testing.expectEqualStrings("MNF:", status.session_label);
    try std.testing.expectEqualStrings(" ", status.clock_icon);
}
