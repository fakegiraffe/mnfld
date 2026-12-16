//! Bounded terminal-mode state shared by the parser, session protocol, and
//! attached client. These bits are serialized only when the negotiated
//! terminal-modes capability is present.

pub const alternate_screen: u16 = 1 << 0;
pub const application_cursor_keys: u16 = 1 << 1;
pub const application_keypad: u16 = 1 << 2;
pub const bracketed_paste: u16 = 1 << 3;
pub const mouse_button: u16 = 1 << 4;
pub const mouse_button_motion: u16 = 1 << 5;
pub const mouse_any_motion: u16 = 1 << 6;
pub const sgr_mouse: u16 = 1 << 7;
pub const keyboard_shift: u4 = 8;
pub const keyboard_mask: u16 = 0x1f << keyboard_shift;

pub const mouse_tracking_mask: u16 = mouse_button | mouse_button_motion | mouse_any_motion;

pub fn hasMouseTracking(flags: u16) bool {
    return flags & mouse_tracking_mask != 0;
}

pub fn keyboardFlags(flags: u16) u8 {
    return @intCast((flags & keyboard_mask) >> keyboard_shift);
}

test "terminal mode flags remain one bounded protocol word" {
    const all = alternate_screen | application_cursor_keys | application_keypad |
        bracketed_paste | mouse_tracking_mask | sgr_mouse | keyboard_mask;
    if (all > 0xffff) return error.TestUnexpectedResult;
}
