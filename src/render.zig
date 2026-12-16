//! Per-client row-generation renderer. No screen-sized scratch buffer is
//! required, and one client's successful frame never clears another's damage.

const std = @import("std");
const Screen = @import("terminal/screen.zig").Screen;
const terminal_style = @import("terminal/style.zig");
const theme_config = @import("theme.zig");
const Attribute = terminal_style.Attribute;
const Color = terminal_style.Color;
const Style = terminal_style.Style;

pub const ClientView = struct {
    allocator: std.mem.Allocator,
    seen_rows: []u64,
    cursor_row: usize = std.math.maxInt(usize),
    cursor_col: usize = std.math.maxInt(usize),
    cursor_visible: bool = false,
    cursor_visibility_dirty: bool = true,

    pub fn init(allocator: std.mem.Allocator, rows: usize) !ClientView {
        const seen_rows = try allocator.alloc(u64, rows);
        @memset(seen_rows, 0);
        return .{ .allocator = allocator, .seen_rows = seen_rows };
    }

    pub fn deinit(self: *ClientView) void {
        self.allocator.free(self.seen_rows);
        self.* = undefined;
    }

    pub fn resize(self: *ClientView, rows: usize) !void {
        if (rows == self.seen_rows.len) {
            @memset(self.seen_rows, 0);
            self.invalidateCursor();
            return;
        }
        const replacement = try self.allocator.alloc(u64, rows);
        @memset(replacement, 0);
        self.allocator.free(self.seen_rows);
        self.seen_rows = replacement;
        self.invalidateCursor();
    }

    pub fn invalidateCursor(self: *ClientView) void {
        self.cursor_row = std.math.maxInt(usize);
        self.cursor_col = std.math.maxInt(usize);
        self.cursor_visibility_dirty = true;
    }

    /// Request a fresh presentation of the retained screen without changing
    /// the screen itself. This remains available for actual full-view
    /// invalidation; client-local chrome uses frame-only protocol packets so
    /// it never rewrites application cells.
    pub fn invalidateRows(self: *ClientView) void {
        @memset(self.seen_rows, 0);
        self.invalidateCursor();
    }

    pub fn draw(self: *ClientView, screen: *const Screen, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.seen_rows.len != screen.rows) return error.WriteFailed;

        var changed = self.cursor_row != screen.cursor_row or self.cursor_col != screen.cursor_col or
            self.cursor_visible != screen.cursor_visible or self.cursor_visibility_dirty;
        for (0..screen.rows) |row_index| {
            if (self.seen_rows[row_index] != screen.rowGeneration(row_index)) {
                changed = true;
                break;
            }
        }
        if (!changed) return;

        try writer.writeAll("\x1b[?25l");
        for (0..screen.rows) |row_index| {
            const generation = screen.rowGeneration(row_index);
            if (self.seen_rows[row_index] == generation) continue;

            try writer.print("\x1b[{d};1H\x1b[0m", .{row_index + 1});
            var active_style: u16 = 0;
            for (screen.row(row_index)) |cell| {
                if (cell.width == 0) continue;
                if (cell.style_id != active_style) {
                    try writeStyle(writer, screen.style(cell.style_id));
                    active_style = cell.style_id;
                }
                try writeCodepoint(writer, cell.codepoint);
            }
            try writer.writeAll("\x1b[0m");
            self.seen_rows[row_index] = generation;
        }
        try writer.print("\x1b[{d};{d}H{s}", .{
            screen.cursor_row + 1,
            screen.cursor_col + 1,
            if (screen.cursor_visible) "\x1b[?25h" else "\x1b[?25l",
        });
        self.cursor_row = screen.cursor_row;
        self.cursor_col = screen.cursor_col;
        self.cursor_visible = screen.cursor_visible;
        self.cursor_visibility_dirty = false;
    }
};

/// Emits one complete SGR sequence for a style run. Indexed colors remain
/// indexed here; the configurable palette layer can resolve indices 0-15 to
/// theme RGB values without changing the retained screen or IPC format.
pub fn writeStyle(writer: *std.Io.Writer, value: Style) std.Io.Writer.Error!void {
    return writeStyleWithTheme(writer, value, null);
}

pub fn writeStyleThemed(
    writer: *std.Io.Writer,
    value: Style,
    theme: *const theme_config.Theme,
) std.Io.Writer.Error!void {
    return writeStyleWithTheme(writer, value, theme);
}

fn writeStyleWithTheme(
    writer: *std.Io.Writer,
    value: Style,
    theme: ?*const theme_config.Theme,
) std.Io.Writer.Error!void {
    try writer.writeAll("\x1b[0");
    const attributes = value.attributes;
    if (attributes & Attribute.bold != 0) try writer.writeAll(";1");
    if (attributes & Attribute.dim != 0) try writer.writeAll(";2");
    if (attributes & Attribute.italic != 0) try writer.writeAll(";3");
    if (attributes & Attribute.underline != 0) {
        try writer.writeAll(if (value.underline_style == 2) ";21" else ";4");
    }
    if (attributes & Attribute.blink != 0) try writer.writeAll(";5");
    if (attributes & Attribute.inverse != 0) try writer.writeAll(";7");
    if (attributes & Attribute.hidden != 0) try writer.writeAll(";8");
    if (attributes & Attribute.strikethrough != 0) try writer.writeAll(";9");
    try writeColor(writer, 38, value.foreground, theme);
    try writeColor(writer, 48, value.background, theme);
    try writer.writeByte('m');
}

fn writeColor(
    writer: *std.Io.Writer,
    selector: u8,
    color: Color,
    theme: ?*const theme_config.Theme,
) std.Io.Writer.Error!void {
    switch (color.kind()) {
        .default => if (theme) |configured| {
            const override = if (selector == 38)
                configured.terminal_foreground
            else
                configured.terminal_background;
            if (override) |value| try writeRgb(writer, selector, value);
        },
        .indexed => {
            const index = color.index();
            if (theme) |configured| {
                if (index < 16) {
                    if (configured.ansiColor(index)) |override| {
                        try writeRgb(writer, selector, override);
                        return;
                    }
                }
            }
            try writer.print(";{d};5;{d}", .{ selector, index });
        },
        .rgb => try writePackedRgb(writer, selector, color.rgbValue()),
    }
}

fn writeRgb(writer: *std.Io.Writer, selector: u8, color: theme_config.Rgb) std.Io.Writer.Error!void {
    try writer.print(";{d};2;{d};{d};{d}", .{ selector, color.r, color.g, color.b });
}

fn writePackedRgb(writer: *std.Io.Writer, selector: u8, value: u24) std.Io.Writer.Error!void {
    try writer.print(";{d};2;{d};{d};{d}", .{
        selector,
        @as(u8, @truncate(value >> 16)),
        @as(u8, @truncate(value >> 8)),
        @as(u8, @truncate(value)),
    });
}

pub fn writeCodepoint(writer: *std.Io.Writer, raw: u32) std.Io.Writer.Error!void {
    const cp: u32 = if (raw <= 0x10ffff and !(raw >= 0xd800 and raw <= 0xdfff)) raw else 0xfffd;
    var encoded: [4]u8 = undefined;
    const len: usize = if (cp <= 0x7f) one: {
        encoded[0] = @intCast(cp);
        break :one 1;
    } else if (cp <= 0x7ff) two: {
        encoded[0] = @intCast(0xc0 | (cp >> 6));
        encoded[1] = @intCast(0x80 | (cp & 0x3f));
        break :two 2;
    } else if (cp <= 0xffff) three: {
        encoded[0] = @intCast(0xe0 | (cp >> 12));
        encoded[1] = @intCast(0x80 | ((cp >> 6) & 0x3f));
        encoded[2] = @intCast(0x80 | (cp & 0x3f));
        break :three 3;
    } else four: {
        encoded[0] = @intCast(0xf0 | (cp >> 18));
        encoded[1] = @intCast(0x80 | ((cp >> 12) & 0x3f));
        encoded[2] = @intCast(0x80 | ((cp >> 6) & 0x3f));
        encoded[3] = @intCast(0x80 | (cp & 0x3f));
        break :four 4;
    };
    try writer.writeAll(encoded[0..len]);
}

test "client views track damage independently" {
    var screen = try Screen.init(std.testing.allocator, 2, 1);
    defer screen.deinit();
    var first = try ClientView.init(std.testing.allocator, screen.rows);
    defer first.deinit();
    var second = try ClientView.init(std.testing.allocator, screen.rows);
    defer second.deinit();

    var first_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer first_output.deinit();
    try first.draw(&screen, &first_output.writer);
    const initial_len = first_output.writer.buffered().len;
    try first.draw(&screen, &first_output.writer);
    try std.testing.expectEqual(initial_len, first_output.writer.buffered().len);

    var second_output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer second_output.deinit();
    try second.draw(&screen, &second_output.writer);
    const second_initial_len = second_output.writer.buffered().len;

    screen.putCodepoint('x');
    try first.draw(&screen, &first_output.writer);
    try second.draw(&screen, &second_output.writer);
    try std.testing.expect(first_output.writer.buffered().len > initial_len);
    try std.testing.expect(second_output.writer.buffered().len > second_initial_len);
}

test "client view skips wide continuation cells" {
    @import("terminal/width.zig").initLocale();
    var screen = try Screen.initCompositor(std.testing.allocator, 3, 1);
    defer screen.deinit();
    screen.putCodepoint(0x754c);
    screen.putCodepoint('!');

    var view = try ClientView.init(std.testing.allocator, screen.rows);
    defer view.deinit();
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try view.draw(&screen, &output.writer);

    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "界!") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.writer.buffered(), "界 !") == null);
}

test "cursor invalidation includes physical visibility state" {
    var view = try ClientView.init(std.testing.allocator, 2);
    defer view.deinit();
    view.cursor_row = 0;
    view.cursor_col = 1;
    view.cursor_visible = true;
    view.cursor_visibility_dirty = false;

    view.invalidateCursor();
    try std.testing.expectEqual(std.math.maxInt(usize), view.cursor_row);
    try std.testing.expectEqual(std.math.maxInt(usize), view.cursor_col);
    try std.testing.expect(view.cursor_visibility_dirty);
}

test "row invalidation preserves the retained view shape" {
    var view = try ClientView.init(std.testing.allocator, 3);
    defer view.deinit();
    @memset(view.seen_rows, 42);
    view.cursor_row = 1;
    view.cursor_col = 2;
    view.cursor_visibility_dirty = false;

    view.invalidateRows();

    try std.testing.expectEqualSlices(u64, &.{ 0, 0, 0 }, view.seen_rows);
    try std.testing.expectEqual(@as(usize, 3), view.seen_rows.len);
    try std.testing.expectEqual(std.math.maxInt(usize), view.cursor_row);
    try std.testing.expect(view.cursor_visibility_dirty);
}

test "style writer emits one complete truecolor sequence" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeStyle(&output.writer, .{
        .foreground = Color.rgb(12, 34, 56),
        .background = Color.indexed(4),
        .attributes = Attribute.bold | Attribute.italic,
    });
    try std.testing.expectEqualStrings(
        "\x1b[0;1;3;38;2;12;34;56;48;5;4m",
        output.writer.buffered(),
    );
}

test "themed style resolves defaults and ANSI colors without changing truecolor" {
    var configured = theme_config.builtin;
    configured.terminal_background = .hex(0x010203);
    configured.ansi[1] = .hex(0xa0b0c0);
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeStyleThemed(&output.writer, .{
        .foreground = Color.indexed(1),
    }, &configured);
    try std.testing.expectEqualStrings(
        "\x1b[0;38;2;160;176;192;48;2;1;2;3m",
        output.writer.buffered(),
    );
}

test "builtin theme leaves terminal defaults and ANSI colors host-owned" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try writeStyleThemed(&output.writer, .{
        .foreground = Color.indexed(1),
    }, &theme_config.builtin);
    try std.testing.expectEqualStrings(
        "\x1b[0;38;5;1m",
        output.writer.buffered(),
    );
}
