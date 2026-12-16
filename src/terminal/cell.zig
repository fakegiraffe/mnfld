const std = @import("std");

/// Eight bytes per terminal cell. Styles and multi-codepoint graphemes will be
/// interned outside the grid so the hot grid remains compact and cache-friendly.
pub const Cell = extern struct {
    codepoint: u32 = ' ',
    style_id: u16 = 0,
    width: u8 = 1,
    flags: u8 = 0,

    pub const blank: Cell = .{};
    pub const Flag = struct {
        /// Most compositor-owned flags use the high nibble. Search highlighting
        /// uses low bits shared with pane-view state. Metadata cells retain an
        /// active/inactive border bit as a graceful fallback for older clients.
        pub const ui_pane_zoom: u8 = 1 << 0;
        pub const ui_selection: u8 = 1 << 1;
        pub const ui_search_current_match: u8 = 1 << 2;
        pub const ui_search_match: u8 = 1 << 3;
        pub const ui_pane_title: u8 = 1 << 4;
        pub const ui_pane_scrollback: u8 = 1 << 5;
        pub const ui_active_border: u8 = 1 << 6;
        pub const ui_inactive_border: u8 = 1 << 7;
        pub const ui_active_divider = ui_active_border;
        pub const ui_inactive_divider = ui_inactive_border;
        pub const ui_mask: u8 = ui_pane_zoom | ui_selection | ui_search_current_match |
            ui_search_match | ui_pane_title | ui_pane_scrollback |
            ui_active_border | ui_inactive_border;
    };

    pub fn eql(a: Cell, b: Cell) bool {
        return a.codepoint == b.codepoint and
            a.style_id == b.style_id and
            a.width == b.width and
            a.flags == b.flags;
    }
};

test "cell stays cache-friendly" {
    try std.testing.expectEqual(@as(usize, 8), @sizeOf(Cell));
}
