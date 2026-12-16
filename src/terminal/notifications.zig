const std = @import("std");

pub const max_text_bytes = 1024;
pub const queue_capacity = 8;

pub const Kind = enum(u8) { bell = 0, osc9 = 9 };

pub fn validate(kind: Kind, text: []const u8) bool {
    if (kind == .bell) return text.len == 0;
    if (text.len == 0 or text.len > max_text_bytes) return false;
    const view = std.unicode.Utf8View.init(text) catch return false;
    var iterator = view.iterator();
    while (iterator.nextCodepoint()) |codepoint| {
        if (codepoint < 0x20 or (codepoint >= 0x7f and codepoint <= 0x9f))
            return false;
    }
    return true;
}

pub fn write(writer: *std.Io.Writer, kind: Kind, text: []const u8) !void {
    if (!validate(kind, text)) return error.InvalidTerminalNotification;
    switch (kind) {
        .bell => try writer.writeByte(0x07),
        .osc9 => {
            try writer.writeAll("\x1b]9;");
            try writer.writeAll(text);
            try writer.writeAll("\x1b\\");
        },
    }
}

/// Transient events: retain order under backpressure and drop new events when
/// full. These queues never allocate and are discarded with the attachment.
pub const Queue = struct {
    const Entry = struct {
        kind: Kind,
        bytes: [max_text_bytes]u8,
        len: u16,
    };

    pub const Event = struct { kind: Kind, text: []const u8 };

    entries: [queue_capacity]Entry = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn push(self: *Queue, kind: Kind, text: []const u8) bool {
        if (self.len == self.entries.len or !validate(kind, text)) return false;
        const entry = &self.entries[(self.head + self.len) % self.entries.len];
        entry.kind = kind;
        @memcpy(entry.bytes[0..text.len], text);
        entry.len = @intCast(text.len);
        self.len += 1;
        return true;
    }

    pub fn pending(self: *const Queue) ?Event {
        if (self.len == 0) return null;
        const entry = &self.entries[self.head];
        return .{ .kind = entry.kind, .text = entry.bytes[0..entry.len] };
    }

    pub fn consume(self: *Queue) void {
        std.debug.assert(self.len != 0);
        self.head = (self.head + 1) % self.entries.len;
        self.len -= 1;
    }
};

test "notification queue is bounded and preserves events through wraparound" {
    var queue: Queue = .{};
    for (0..queue_capacity) |_| try std.testing.expect(queue.push(.osc9, "done"));
    try std.testing.expect(!queue.push(.bell, ""));
    queue.consume();
    try std.testing.expect(queue.push(.bell, ""));
    for (0..queue_capacity - 1) |_| {
        const event = queue.pending().?;
        try std.testing.expectEqual(Kind.osc9, event.kind);
        try std.testing.expectEqualStrings("done", event.text);
        queue.consume();
    }
    try std.testing.expectEqual(Kind.bell, queue.pending().?.kind);
    queue.consume();
    try std.testing.expect(queue.pending() == null);
}

test "notification relay rejects control characters invalid UTF-8 and oversized text" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    const oversized: [max_text_bytes + 1]u8 = @splat('x');
    for ([_][]const u8{ "", "bad\x1b]52;c;data", "bad\ntext", "bad\x07text", "\xc2\x9c", "\xff", &oversized }) |text| {
        try std.testing.expectError(error.InvalidTerminalNotification, write(&output.writer, .osc9, text));
        try std.testing.expectEqual(@as(usize, 0), output.writer.buffered().len);
    }
    try std.testing.expectError(error.InvalidTerminalNotification, write(&output.writer, .bell, "text"));
    try write(&output.writer, .osc9, "Codex: 完了 ✓");
    try write(&output.writer, .bell, "");
    try std.testing.expectEqualStrings("\x1b]9;Codex: 完了 ✓\x1b\\\x07", output.writer.buffered());
}
