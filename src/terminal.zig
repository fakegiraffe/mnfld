pub const Cell = @import("terminal/cell.zig").Cell;
pub const Color = @import("terminal/style.zig").Color;
pub const Attribute = @import("terminal/style.zig").Attribute;
pub const Style = @import("terminal/style.zig").Style;
pub const modes = @import("terminal/modes.zig");
pub const graphics = @import("terminal/graphics.zig");
pub const notifications = @import("terminal/notifications.zig");
pub const width = @import("terminal/width.zig");
pub const Screen = @import("terminal/screen.zig").Screen;
pub const Parser = @import("terminal/parser.zig").Parser;

test {
    _ = @import("terminal/cell.zig");
    _ = @import("terminal/style.zig");
    _ = @import("terminal/modes.zig");
    _ = @import("terminal/graphics.zig");
    _ = notifications;
    _ = @import("terminal/width.zig");
    _ = @import("terminal/screen.zig");
    _ = @import("terminal/parser.zig");
}
