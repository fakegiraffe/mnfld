//! Bounded pane-local storage for Tiz RGBA frames and Codex PNG previews.
//! Image data stays encoded until the attached terminal renders it.

const std = @import("std");

pub const max_control_string_bytes: usize = 4608;
pub const max_commands_per_pane: usize = 1024;
pub const default_max_bytes_per_pane: usize = 2 * 1024 * 1024;
pub const hard_max_bytes_per_pane: usize = 16 * 1024 * 1024;

pub const Command = struct {
    offset: u32,
    len: u16,
    row: u16,
    col: u16,
    first: bool,
    columns: u32 = 0,
    rows: u32 = 0,
    png_id: u32 = 0,
    more: bool = false,
    hidden: bool = false,
};

pub const Store = struct {
    allocator: std.mem.Allocator,
    max_bytes: usize,
    bytes: std.ArrayList(u8) = .empty,
    commands: std.ArrayList(Command) = .empty,
    committed_bytes: usize = 0,
    committed_commands: usize = 0,
    receiving: bool = false,
    discarding: bool = false,
    revision: u64 = 1,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) Store {
        std.debug.assert(max_bytes <= hard_max_bytes_per_pane);
        return .{ .allocator = allocator, .max_bytes = max_bytes };
    }

    pub fn deinit(self: *Store) void {
        self.commands.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn clear(self: *Store) void {
        const changed = self.committed_commands != 0 or self.receiving or self.discarding;
        self.bytes.clearRetainingCapacity();
        self.commands.clearRetainingCapacity();
        self.committed_bytes = 0;
        self.committed_commands = 0;
        self.receiving = false;
        self.discarding = false;
        if (changed) self.bumpRevision();
    }

    pub fn commandSlice(self: *const Store) []const Command {
        return self.commands.items[0..self.committed_commands];
    }

    /// Codex can relocate an existing PNG after SIGWINCH without resending
    /// its pixels. Tiz redraws its anonymous frame for the new geometry.
    pub fn resized(self: *Store) void {
        var kept_commands: usize = 0;
        var kept_bytes: usize = 0;
        var committed_commands: usize = 0;
        var committed_bytes: usize = 0;
        for (self.commands.items, 0..) |command, index| {
            if (command.png_id == 0) continue;
            const bytes = self.commandBytes(command);
            if (kept_bytes != command.offset)
                std.mem.copyForwards(u8, self.bytes.items[kept_bytes..][0..bytes.len], bytes);
            self.commands.items[kept_commands] = command;
            self.commands.items[kept_commands].offset = @intCast(kept_bytes);
            kept_bytes += bytes.len;
            kept_commands += 1;
            if (index < self.committed_commands) {
                committed_commands = kept_commands;
                committed_bytes = kept_bytes;
            }
        }
        if (kept_commands == self.commands.items.len) return;
        self.commands.shrinkRetainingCapacity(kept_commands);
        self.bytes.shrinkRetainingCapacity(kept_bytes);
        self.committed_commands = committed_commands;
        self.committed_bytes = committed_bytes;
        self.receiving = kept_commands > committed_commands;
        self.bumpRevision();
    }

    pub fn commandBytes(self: *const Store, command: Command) []const u8 {
        const start: usize = command.offset;
        return self.bytes.items[start..][0..command.len];
    }

    pub fn replayBytes(self: *const Store, command: Command, buffer: *[max_control_string_bytes]u8) []const u8 {
        const bytes = self.commandBytes(command);
        if (command.png_id == 0) return bytes;
        // The client clears and replays visible placements each frame. Omit the
        // pane-local ID so two Codex instances can use the same number in Kitty.
        const more = @intFromBool(command.more);
        if (command.first) return std.fmt.bufPrint(buffer, "Ga=T,t=d,f=100,c={d},r={d},C=1,q=2,m={d};{s}", .{
            command.columns, command.rows, more, bytes,
        }) catch unreachable;
        return std.fmt.bufPrint(buffer, "Gm={d},q=2;{s}", .{ more, bytes }) catch unreachable;
    }

    /// Accept one complete APC body, including the Kitty `G` introducer but
    /// excluding ESC _, ST. Unsupported operations are ignored safely.
    pub fn accept(self: *Store, command: []const u8, row: usize, col: usize) void {
        const parsed = parse(command) orelse {
            if (self.receiving or self.discarding) self.abortImage(false);
            return;
        };
        switch (parsed.kind) {
            .query => {},
            .delete_all => self.clear(),
            .delete_image, .hide_image, .place_image => {
                if (self.receiving or self.discarding) self.abortImage(false);
                const index = self.findImage(parsed.id) orelse return;
                const first = &self.commands.items[index];
                switch (parsed.kind) {
                    .delete_image => self.removeImage(index),
                    .hide_image => first.hidden = true,
                    .place_image => {
                        if (row > std.math.maxInt(u16) or col > std.math.maxInt(u16)) return;
                        first.row = @intCast(row);
                        first.col = @intCast(col);
                        first.rows = parsed.rows;
                        first.columns = parsed.columns;
                        first.hidden = false;
                    },
                    else => unreachable,
                }
                self.bumpRevision();
            },
            .transmit => self.beginImage(command, row, col, parsed) catch {
                self.abortImage(parsed.more);
            },
            .continuation => self.continueImage(command, parsed) catch {
                self.abortImage(parsed.more);
            },
        }
    }

    fn beginImage(
        self: *Store,
        command: []const u8,
        row: usize,
        col: usize,
        parsed: Parsed,
    ) !void {
        if (self.receiving or self.discarding) self.abortImage(false);
        if (row > std.math.maxInt(u16) or col > std.math.maxInt(u16))
            return error.InvalidAnchor;
        try self.appendCommand(if (parsed.id != 0) parsed.payload else command, @intCast(row), @intCast(col), true);
        const first = &self.commands.items[self.commands.items.len - 1];
        first.columns = parsed.columns;
        first.rows = parsed.rows;
        first.png_id = parsed.id;
        first.more = parsed.more;
        self.receiving = parsed.more;
        if (!parsed.more) self.commitImage();
    }

    fn continueImage(self: *Store, command: []const u8, parsed: Parsed) !void {
        if (self.discarding) {
            if (!parsed.more) self.discarding = false;
            return;
        }
        if (!self.receiving) return;
        const id = self.commands.items[self.committed_commands].png_id;
        try self.appendCommand(if (id != 0) parsed.payload else command, 0, 0, false);
        const chunk = &self.commands.items[self.commands.items.len - 1];
        chunk.png_id = id;
        chunk.more = parsed.more;
        self.receiving = parsed.more;
        if (!parsed.more) self.commitImage();
    }

    fn appendCommand(
        self: *Store,
        command: []const u8,
        row: u16,
        col: u16,
        first: bool,
    ) !void {
        if (command.len == 0 or command.len > max_control_string_bytes or
            command.len > std.math.maxInt(u16) or
            self.commands.items.len >= max_commands_per_pane or
            command.len > self.max_bytes -| self.bytes.items.len)
            return error.GraphicsLimitExceeded;
        try self.bytes.ensureUnusedCapacity(self.allocator, command.len);
        try self.commands.ensureUnusedCapacity(self.allocator, 1);
        const offset = self.bytes.items.len;
        self.bytes.appendSliceAssumeCapacity(command);
        self.commands.appendAssumeCapacity(.{
            .offset = @intCast(offset),
            .len = @intCast(command.len),
            .row = row,
            .col = col,
            .first = first,
        });
    }

    fn commitImage(self: *Store) void {
        const id = self.commands.items[self.committed_commands].png_id;
        if (id != 0) {
            if (self.findImage(id)) |previous| self.removeImage(previous);
        }
        self.committed_bytes = self.bytes.items.len;
        self.committed_commands = self.commands.items.len;
        self.receiving = false;
        self.discarding = false;
        self.bumpRevision();
    }

    fn findImage(self: *const Store, id: u32) ?usize {
        for (self.commandSlice(), 0..) |command, index| {
            if (command.first and command.png_id == id) return index;
        }
        return null;
    }

    fn removeImage(self: *Store, start: usize) void {
        var end = start + 1;
        while (end < self.committed_commands and !self.commands.items[end].first) end += 1;
        const begin_byte = self.commands.items[start].offset;
        const last = self.commands.items[end - 1];
        const len = last.offset + last.len - begin_byte;
        self.bytes.replaceRangeAssumeCapacity(begin_byte, len, &.{});
        self.commands.replaceRangeAssumeCapacity(start, end - start, &.{});
        for (self.commands.items[start..]) |*command| command.offset -= len;
        self.committed_commands -= end - start;
        self.committed_bytes -= len;
    }

    fn abortImage(self: *Store, discard_continuations: bool) void {
        self.bytes.shrinkRetainingCapacity(self.committed_bytes);
        self.commands.shrinkRetainingCapacity(self.committed_commands);
        self.receiving = false;
        self.discarding = discard_continuations;
    }

    fn bumpRevision(self: *Store) void {
        self.revision +%= 1;
        if (self.revision == 0) self.revision = 1;
    }
};

const Kind = enum { query, delete_all, delete_image, hide_image, place_image, transmit, continuation };
const Parsed = struct {
    kind: Kind,
    more: bool = false,
    columns: u32 = 0,
    rows: u32 = 0,
    id: u32 = 0,
    payload: []const u8 = "",
};

fn parse(command: []const u8) ?Parsed {
    if (command.len < 2 or command[0] != 'G') return null;
    const body = command[1..];
    const separator = std.mem.indexOfScalar(u8, body, ';');
    const header = if (separator) |index| body[0..index] else body;
    const payload = if (separator) |index| body[index + 1 ..] else "";
    if (!printableHeader(header)) return null;

    const action = parameter(header, "a");
    if (action) |value| {
        if (std.mem.eql(u8, value, "q")) return .{ .kind = .query };
        if (std.mem.eql(u8, value, "d")) {
            const selector = parameter(header, "d") orelse return null;
            if (payload.len != 0) return null;
            if (std.mem.eql(u8, selector, "A")) return .{ .kind = .delete_all };
            if (!onlyParameters(header, "adiq")) return null;
            const id = positiveNumber(header, "i") orelse return null;
            if (std.mem.eql(u8, selector, "I")) return .{ .kind = .delete_image, .id = id };
            if (std.mem.eql(u8, selector, "i")) return .{ .kind = .hide_image, .id = id };
            return null;
        }
        const columns = positiveNumber(header, "c") orelse return null;
        const rows = positiveNumber(header, "r") orelse return null;
        if (std.mem.eql(u8, value, "p")) {
            if (payload.len != 0 or !onlyParameters(header, "aicrCq") or
                !std.mem.eql(u8, parameter(header, "C") orelse "", "1")) return null;
            return .{ .kind = .place_image, .id = positiveNumber(header, "i") orelse return null, .columns = columns, .rows = rows };
        }
        if (!std.mem.eql(u8, value, "T") or !base64Payload(payload) or
            !std.mem.eql(u8, parameter(header, "t") orelse "d", "d")) return null;
        const format = parameter(header, "f") orelse return null;
        var id: u32 = 0;
        if (std.mem.eql(u8, format, "100")) {
            if (!onlyParameters(header, "atficrCqm") or
                !std.mem.eql(u8, parameter(header, "C") orelse "", "1")) return null;
            id = positiveNumber(header, "i") orelse return null;
        } else if (!std.mem.eql(u8, format, "32") or
            !std.mem.eql(u8, parameter(header, "o") orelse "", "z") or
            positiveNumber(header, "s") == null or positiveNumber(header, "v") == null) return null;
        return .{
            .kind = .transmit,
            .id = id,
            .payload = payload,
            .more = moreParameter(header) orelse return null,
            .columns = columns,
            .rows = rows,
        };
    }

    if (!onlyParameters(header, "mq") or !base64Payload(payload)) return null;
    return .{ .kind = .continuation, .more = moreParameter(header) orelse return null, .payload = payload };
}

fn onlyParameters(header: []const u8, allowed: []const u8) bool {
    var seen: std.StaticBitSet(128) = .empty;
    var entries = std.mem.splitScalar(u8, header, ',');
    while (entries.next()) |entry| {
        if (entry.len < 3 or entry[1] != '=' or
            std.mem.indexOfScalar(u8, allowed, entry[0]) == null or seen.isSet(entry[0])) return false;
        seen.set(entry[0]);
    }
    return true;
}

fn parameter(header: []const u8, name: []const u8) ?[]const u8 {
    var entries = std.mem.splitScalar(u8, header, ',');
    while (entries.next()) |entry| {
        const equals = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (std.mem.eql(u8, entry[0..equals], name)) return entry[equals + 1 ..];
    }
    return null;
}

fn positiveNumber(header: []const u8, name: []const u8) ?u32 {
    const value = parameter(header, name) orelse return null;
    const parsed = std.fmt.parseInt(u32, value, 10) catch return null;
    return if (parsed == 0) null else parsed;
}

fn moreParameter(header: []const u8) ?bool {
    const value = parameter(header, "m") orelse return false;
    if (std.mem.eql(u8, value, "0")) return false;
    if (std.mem.eql(u8, value, "1")) return true;
    return null;
}

fn printableHeader(header: []const u8) bool {
    if (header.len == 0 or header.len > 512) return false;
    for (header) |byte| if (byte < 0x20 or byte > 0x7e) return false;
    return true;
}

fn base64Payload(payload: []const u8) bool {
    if (payload.len == 0 or payload.len > 4096) return false;
    for (payload) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '+', '/', '=' => {},
        else => return false,
    };
    return true;
}

test "Tiz Kitty frames are retained only after their final chunk" {
    var store = Store.init(std.testing.allocator, 32 * 1024);
    defer store.deinit();

    store.accept("Ga=d,d=A,q=2", 0, 0);
    store.accept("Ga=T,f=32,s=10,v=20,c=1,r=1,o=z,m=1;AAAA", 2, 3);
    try std.testing.expectEqual(@as(usize, 0), store.commandSlice().len);
    store.accept("Gm=0,q=2;BBBB", 2, 3);
    try std.testing.expectEqual(@as(usize, 2), store.commandSlice().len);
    try std.testing.expect(store.commandSlice()[0].first);
    try std.testing.expect(!store.commandSlice()[1].first);
    try std.testing.expectEqual(@as(u16, 2), store.commandSlice()[0].row);
    try std.testing.expectEqualStrings(
        "Ga=T,f=32,s=10,v=20,c=1,r=1,o=z,m=1;AAAA",
        store.commandBytes(store.commandSlice()[0]),
    );

    store.accept("Ga=d,d=A,q=2", 0, 0);
    try std.testing.expectEqual(@as(usize, 0), store.commandSlice().len);
}

test "oversized Kitty images are discarded without losing prior images" {
    var store = Store.init(std.testing.allocator, 96);
    defer store.deinit();
    store.accept("Ga=T,f=32,s=1,v=1,c=1,r=1,o=z,m=0;AAAA", 0, 0);
    try std.testing.expectEqual(@as(usize, 1), store.commandSlice().len);
    store.accept("Ga=T,f=32,s=1,v=1,c=1,r=1,o=z,m=1;AAAAAAAAAAAAAAAAAAAA", 1, 1);
    store.accept("Gm=0;AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", 1, 1);
    try std.testing.expectEqual(@as(usize, 1), store.commandSlice().len);
}

test "Codex redraw replaces an entire PNG only after its final chunk" {
    var store = Store.init(std.testing.allocator, 20);
    defer store.deinit();
    var scratch: [max_control_string_bytes]u8 = undefined;
    const first = "Ga=T,t=d,f=100,c=6,r=3,q=2,i=49408,m=1,C=1;";
    const other = "Ga=T,t=d,f=100,c=6,r=3,q=2,i=49409,m=0,C=1;";
    store.accept(first ++ "AAAA", 2, 3);
    store.accept("Gm=0;BBBB", 0, 0);
    store.accept(other ++ "CCCC", 0, 0);
    store.accept(first ++ "DDDD", 4, 5);
    try std.testing.expectEqual(@as(usize, 3), store.commandSlice().len);
    store.accept("Gm=0;EEEE", 0, 0);
    const committed = store.commandSlice();
    try std.testing.expectEqual(@as(usize, 3), committed.len);
    try std.testing.expectEqualStrings("CCCC", store.commandBytes(committed[0]));
    try std.testing.expectEqualStrings("Ga=T,t=d,f=100,c=6,r=3,C=1,q=2,m=1;DDDD", store.replayBytes(committed[1], &scratch));
    try std.testing.expectEqualStrings("Gm=0,q=2;EEEE", store.replayBytes(committed[2], &scratch));

    const revision = store.revision;
    store.accept(first ++ "FFFF", 7, 8);
    store.accept("Gm=0;GGGGHHHH", 0, 0);
    try std.testing.expectEqual(revision, store.revision);
    try std.testing.expectEqualStrings("DDDD", store.commandBytes(store.commandSlice()[1]));
    store.accept("Ga=d,d=I,i=49408,q=2;", 0, 0);
    try std.testing.expectEqual(@as(usize, 1), store.commandSlice().len);
    try std.testing.expectEqual(@as(usize, 4), store.bytes.items.len);
    try std.testing.expectEqualStrings("CCCC", store.commandBytes(store.commandSlice()[0]));
}

test "unsupported PNG transports and placements never become replay data" {
    var store = Store.init(std.testing.allocator, 1024);
    defer store.deinit();
    for ([_][]const u8{
        "Ga=T,t=f,f=100,c=6,r=3,q=2,i=4,C=1;AAAA",
        "Ga=T,t=s,f=100,c=6,r=3,q=2,i=4,C=1;AAAA",
        "Ga=T,t=d,t=f,f=100,c=6,r=3,q=2,i=4,C=1;AAAA",
        "Ga=T,t=d,f=100,c=6,r=3,q=2,i=4,U=1,C=1;AAAA",
        "Ga=T,t=d,f=100,c=6,r=3,q=2,i=4,C=1;A!AA",
    }) |body| store.accept(body, 0, 0);
    try std.testing.expectEqual(@as(usize, 0), store.commandSlice().len);
}
