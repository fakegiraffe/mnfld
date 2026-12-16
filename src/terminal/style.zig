const std = @import("std");

/// A compact, stable color representation. Keeping indexed colors semantic is
/// important: the renderer can resolve ANSI colors through the user's theme
/// while retaining exact RGB colors requested by terminal applications.
pub const Color = extern struct {
    raw: u32 = default_tag,

    const tag_mask: u32 = 0xc000_0000;
    const value_mask: u32 = 0x00ff_ffff;
    const default_tag: u32 = 0x0000_0000;
    const indexed_tag: u32 = 0x4000_0000;
    const rgb_tag: u32 = 0x8000_0000;

    pub const Kind = enum { default, indexed, rgb };
    pub const terminal_default: Color = .{};

    pub fn indexed(value: u8) Color {
        return .{ .raw = indexed_tag | value };
    }

    pub fn rgb(red: u8, green: u8, blue: u8) Color {
        return .{ .raw = rgb_tag |
            (@as(u32, red) << 16) |
            (@as(u32, green) << 8) |
            blue };
    }

    pub fn kind(self: Color) Kind {
        return switch (self.raw & tag_mask) {
            indexed_tag => .indexed,
            rgb_tag => .rgb,
            else => .default,
        };
    }

    pub fn index(self: Color) u8 {
        std.debug.assert(self.kind() == .indexed);
        return @truncate(self.raw);
    }

    pub fn rgbValue(self: Color) u24 {
        std.debug.assert(self.kind() == .rgb);
        return @truncate(self.raw & value_mask);
    }

    pub fn eql(a: Color, b: Color) bool {
        return a.raw == b.raw;
    }
};

pub const Attribute = struct {
    pub const bold: u16 = 1 << 0;
    pub const dim: u16 = 1 << 1;
    pub const italic: u16 = 1 << 2;
    pub const underline: u16 = 1 << 3;
    pub const blink: u16 = 1 << 4;
    pub const inverse: u16 = 1 << 5;
    pub const hidden: u16 = 1 << 6;
    pub const strikethrough: u16 = 1 << 7;
};

/// Styles are interned outside the cell grid. The fixed-size value is also
/// suitable for explicit IPC serialization without heap ownership.
pub const Style = extern struct {
    foreground: Color = .terminal_default,
    background: Color = .terminal_default,
    attributes: u16 = 0,
    underline_style: u8 = 0,
    reserved: u8 = 0,

    pub const default: Style = .{};

    pub fn eql(a: Style, b: Style) bool {
        return Color.eql(a.foreground, b.foreground) and
            Color.eql(a.background, b.background) and
            a.attributes == b.attributes and
            a.underline_style == b.underline_style;
    }

    pub fn set(self: *Style, attribute: u16, enabled: bool) void {
        if (enabled) {
            self.attributes |= attribute;
        } else {
            self.attributes &= ~attribute;
        }
    }
};

test "style representation is compact and stable" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Color));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(Style));

    const color = Color.rgb(0x12, 0x34, 0x56);
    try std.testing.expectEqual(Color.Kind.rgb, color.kind());
    try std.testing.expectEqual(@as(u24, 0x123456), color.rgbValue());
    try std.testing.expectEqual(@as(u8, 42), Color.indexed(42).index());
}
