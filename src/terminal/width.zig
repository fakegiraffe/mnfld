const std = @import("std");

const c = @import("../libc.zig");

pub fn initLocale() void {
    _ = std.c.setlocale(if (@import("builtin").os.tag == .macos) @fromBackingInt(@intCast(2)) else .CTYPE, "");
}

pub fn codepointWidth(codepoint: u32) u8 {
    if (codepoint > 0x10ffff or
        (codepoint >= 0xd800 and codepoint <= 0xdfff)) return 1;
    return switch (c.wcwidth(@intCast(codepoint))) {
        0 => 0,
        2 => 2,
        else => 1,
    };
}

test "UTF-8 locale distinguishes combining and wide codepoints" {
    initLocale();
    try std.testing.expectEqual(@as(u8, 1), codepointWidth('A'));
    try std.testing.expectEqual(@as(u8, 0), codepointWidth(0x0301));
    try std.testing.expectEqual(@as(u8, 2), codepointWidth(0x754c));
}
