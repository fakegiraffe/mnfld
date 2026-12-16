//! Compact, allocation-free representation of Manifold's default key model.

const defaults = @import("defaults.zig");

pub const Mode = defaults.Mode;

pub const Modifiers = packed struct(u8) {
    shift: bool = false,
    alt: bool = false,
    ctrl: bool = false,
    super: bool = false,
    _padding: u4 = 0,
};

pub const NamedKey = enum(u8) {
    none,
    left,
    right,
    up,
    down,
    enter,
    escape,
    tab,
    page_up,
    page_down,
};

pub const Key = struct {
    codepoint: u21 = 0,
    named: NamedKey = .none,
};

pub const Chord = struct {
    key: Key,
    modifiers: Modifiers = .{},
};

pub const Direction = enum(u8) { left, right, up, down };
pub const Split = enum(u8) { automatic, right, down };
pub const Resize = enum(u8) {
    increase,
    decrease,
    increase_left,
    increase_down,
    increase_up,
    increase_right,
    decrease_left,
    decrease_down,
    decrease_up,
    decrease_right,
};

pub const Action = union(enum) {
    switch_mode: Mode,
    move_focus: Direction,
    resize: Resize,
    new_pane: Split,
    new_popup,
    detach,
};

pub const Binding = struct {
    /// `null` applies in every mode except locked. A mode-specific binding wins.
    mode: ?Mode,
    chord: Chord,
    action: Action,
};

fn ctrl(char: u8) Chord {
    return .{ .key = .{ .codepoint = char }, .modifiers = .{ .ctrl = true } };
}

fn alt(char: u8) Chord {
    return .{ .key = .{ .codepoint = char }, .modifiers = .{ .alt = true } };
}

/// The high-frequency bindings from the current Zellij configuration. Detailed
/// mode tables will extend this array without changing the input representation.
pub const default_bindings = [_]Binding{
    .{ .mode = .locked, .chord = ctrl('g'), .action = .{ .switch_mode = .normal } },
    .{ .mode = null, .chord = ctrl('g'), .action = .{ .switch_mode = .locked } },
    .{ .mode = null, .chord = ctrl('p'), .action = .{ .switch_mode = .pane } },
    .{ .mode = null, .chord = ctrl('n'), .action = .{ .switch_mode = .resize } },
    .{ .mode = null, .chord = ctrl('s'), .action = .{ .switch_mode = .scroll } },
    .{ .mode = null, .chord = ctrl('o'), .action = .{ .switch_mode = .session } },
    .{ .mode = null, .chord = ctrl('t'), .action = .{ .switch_mode = .tab } },
    .{ .mode = null, .chord = ctrl('m'), .action = .{ .switch_mode = .move } },
    .{ .mode = null, .chord = ctrl('b'), .action = .{ .switch_mode = .tmux } },
    .{ .mode = null, .chord = alt('p'), .action = .new_popup },
    .{ .mode = null, .chord = alt('n'), .action = .{ .new_pane = .automatic } },
    .{ .mode = null, .chord = alt('h'), .action = .{ .move_focus = .left } },
    .{ .mode = null, .chord = alt('l'), .action = .{ .move_focus = .right } },
    .{ .mode = null, .chord = alt('j'), .action = .{ .move_focus = .down } },
    .{ .mode = null, .chord = alt('k'), .action = .{ .move_focus = .up } },
    .{ .mode = null, .chord = alt('+'), .action = .{ .resize = .increase } },
    .{ .mode = null, .chord = alt('='), .action = .{ .resize = .increase } },
    .{ .mode = null, .chord = alt('-'), .action = .{ .resize = .decrease } },
    .{ .mode = .tmux, .chord = .{ .key = .{ .codepoint = 'd' } }, .action = .detach },
};

test "default bindings are static and compact" {
    if (@sizeOf(Modifiers) != 1) return error.TestUnexpectedResult;
    if (default_bindings.len != 19) return error.TestUnexpectedResult;
}
