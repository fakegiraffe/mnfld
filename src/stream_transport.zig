//! Bounded framing for Unix stream sockets. Each connection owns at most one
//! incomplete receive frame and one queued send frame. A successful send means
//! the exact bytes have been retained; flush() drives the remaining write.
const std = @import("std");
const protocol = @import("protocol.zig");
const c = std.c;

const State = struct {
    fd: i32 = -1,
    rx: [protocol.max_packet]u8 = undefined,
    received: usize = 0,
    tx: [protocol.max_packet]u8 = undefined,
    queued: usize = 0,
    written: usize = 0,
};

// A process has a listener, an attachment, and at most one rejected client.
// Extra slots allow socket-pair tests and leave bounded headroom.
var states: [16]State = @splat(.{});

pub fn register(fd: i32) bool {
    for (&states) |*state| {
        if (state.fd == -1) {
            state.* = .{ .fd = fd };
            return true;
        }
    }
    c._errno().* = @backingInt(c.E.NFILE);
    return false;
}

pub fn forget(fd: i32) void {
    if (find(fd)) |state| state.* = .{};
}

fn find(fd: i32) ?*State {
    for (&states) |*state| if (state.fd == fd) return state;
    return null;
}

pub fn pending(fd: i32) bool {
    const state = find(fd) orelse return false;
    return state.written < state.queued;
}

fn sendFlags() u32 {
    return if (@import("builtin").os.tag == .macos) 0 else c.MSG.NOSIGNAL;
}

/// 1: drained, 0: backpressure, -1: socket error (errno retained).
pub fn flush(fd: i32) isize {
    const state = find(fd) orelse return 1;
    while (state.written < state.queued) {
        const amount = c.sendto(fd, state.tx[state.written..].ptr, state.queued - state.written, sendFlags(), null, 0);
        if (amount > 0) {
            state.written += @intCast(amount);
        } else if (amount == 0) {
            c._errno().* = @backingInt(c.E.PIPE);
            return -1;
        } else switch (std.posix.errno(amount)) {
            .INTR => continue,
            .AGAIN => return 0,
            else => return -1,
        }
    }
    state.written = 0;
    state.queued = 0;
    return 1;
}

pub fn send(fd: i32, packet: []const u8) isize {
    const state = find(fd) orelse {
        c._errno().* = @backingInt(c.E.BADF);
        return -1;
    };
    if (packet.len > state.tx.len) {
        c._errno().* = @backingInt(c.E.MSGSIZE);
        return -1;
    }
    switch (flush(fd)) {
        -1 => return -1,
        0 => {
            c._errno().* = @backingInt(c.E.AGAIN);
            return -1;
        },
        else => {},
    }
    @memcpy(state.tx[0..packet.len], packet);
    state.queued = packet.len;
    if (flush(fd) < 0) return -1;
    return @intCast(packet.len);
}

pub fn receive(fd: i32, output: []u8) isize {
    const state = find(fd) orelse {
        c._errno().* = @backingInt(c.E.BADF);
        return -1;
    };
    while (true) {
        const wanted = if (state.received < protocol.header_len)
            protocol.header_len
        else blk: {
            const payload = std.mem.readInt(u32, state.rx[8..12], .little);
            if (payload > protocol.max_payload or
                std.mem.readInt(u32, state.rx[0..4], .little) != protocol.magic or
                std.mem.readInt(u16, state.rx[4..6], .little) != protocol.version)
            {
                c._errno().* = @backingInt(c.E.PROTO);
                return -1;
            }
            break :blk protocol.header_len + @as(usize, payload);
        };
        if (state.received == wanted) {
            if (output.len < wanted) {
                c._errno().* = @backingInt(c.E.MSGSIZE);
                return -1;
            }
            @memcpy(output[0..wanted], state.rx[0..wanted]);
            state.received = 0;
            return @intCast(wanted);
        }
        const amount = c.recvfrom(fd, state.rx[state.received..].ptr, wanted - state.received, 0, null, null);
        if (amount > 0) {
            state.received += @intCast(amount);
        } else if (amount == 0) {
            if (state.received != 0) {
                c._errno().* = @backingInt(c.E.PROTO);
                return -1;
            }
            return 0;
        } else switch (std.posix.errno(amount)) {
            .INTR => continue,
            else => return -1,
        }
    }
}

fn testPair() ![2]i32 {
    var fds: [2]i32 = undefined;
    if (c.socketpair(c.AF.UNIX, c.SOCK.STREAM, 0, &fds) < 0)
        return std.posix.unexpectedErrno(std.posix.errno(-1));
    errdefer for (fds) |fd| {
        _ = c.close(fd);
    };
    for (fds) |fd| {
        const flags = c.fcntl(fd, c.F.GETFL);
        const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
        if (flags < 0 or c.fcntl(fd, c.F.SETFL, flags | nonblock) < 0)
            return std.posix.unexpectedErrno(std.posix.errno(-1));
        if (@import("builtin").os.tag == .macos) {
            const one: c_int = 1;
            try std.posix.setsockopt(fd, c.SOL.SOCKET, c.SO.NOSIGPIPE, std.mem.asBytes(&one));
        }
        try std.testing.expect(register(fd));
    }
    return fds;
}

fn closePair(fds: [2]i32) void {
    for (fds) |fd| {
        forget(fd);
        _ = c.close(fd);
    }
}

test "stream frames survive fragmented headers, payloads, and coalesced sends" {
    const fds = try testPair();
    defer closePair(fds);
    var encoded: [protocol.max_packet]u8 = undefined;
    const packet = try protocol.encode(&encoded, .input, "fragmented input");
    var output: [protocol.max_packet]u8 = undefined;
    for (packet, 0..) |byte, index| {
        try std.testing.expectEqual(@as(isize, 1), c.write(fds[0], &.{byte}, 1));
        const amount = receive(fds[1], &output);
        if (index + 1 < packet.len) {
            try std.testing.expectEqual(@as(isize, -1), amount);
            try std.testing.expectEqual(c.E.AGAIN, std.posix.errno(amount));
        } else {
            try std.testing.expectEqual(@as(isize, @intCast(packet.len)), amount);
            try std.testing.expectEqualSlices(u8, packet, output[0..packet.len]);
        }
    }
    for (0..3) |_| try std.testing.expectEqual(@as(isize, @intCast(packet.len)), send(fds[0], packet));
    for (0..3) |_| {
        try std.testing.expectEqual(@as(isize, @intCast(packet.len)), receive(fds[1], &output));
        try std.testing.expectEqualSlices(u8, packet, output[0..packet.len]);
    }
}

test "stream backpressure retains accepted packets without duplication" {
    const fds = try testPair();
    defer closePair(fds);
    const size: c_int = 4096;
    try std.posix.setsockopt(fds[0], c.SOL.SOCKET, c.SO.SNDBUF, std.mem.asBytes(&size));
    var encoded: [protocol.max_packet]u8 = undefined;
    const payload: [protocol.max_payload]u8 = @splat('x');
    const packet = try protocol.encode(&encoded, .row, &payload);
    var sent: usize = 0;
    for (0..256) |_| {
        const amount = send(fds[0], packet);
        if (amount < 0) {
            try std.testing.expectEqual(c.E.AGAIN, std.posix.errno(amount));
            break;
        }
        sent += 1;
    } else return error.TestExpectedBackpressure;
    var received: usize = 0;
    var output: [protocol.max_packet]u8 = undefined;
    for (0..1024) |_| {
        try std.testing.expect(flush(fds[0]) >= 0);
        const amount = receive(fds[1], &output);
        if (amount > 0) {
            try std.testing.expectEqualSlices(u8, packet, output[0..@intCast(amount)]);
            received += 1;
        } else try std.testing.expectEqual(c.E.AGAIN, std.posix.errno(amount));
        if (received == sent and !pending(fds[0])) break;
    } else return error.TestExpectedDrain;
    try std.testing.expectEqual(sent, received);
}

test "stream transport rejects oversized frames and truncated EOF" {
    const fds = try testPair();
    defer closePair(fds);
    var encoded: [protocol.max_packet]u8 = undefined;
    const packet = try protocol.encode(&encoded, .input, "abc");
    std.mem.writeInt(u32, encoded[8..12], protocol.max_payload + 1, .little);
    try std.testing.expectEqual(@as(isize, protocol.header_len), c.write(fds[0], packet.ptr, protocol.header_len));
    var output: [protocol.max_packet]u8 = undefined;
    try std.testing.expectEqual(@as(isize, -1), receive(fds[1], &output));
    try std.testing.expectEqual(c.E.PROTO, std.posix.errno(-1));
    find(fds[1]).?.received = 0;
    try std.testing.expectEqual(@as(isize, 1), c.write(fds[0], "x", 1));
    try std.testing.expectEqual(@as(c_int, 0), c.shutdown(fds[0], 1));
    try std.testing.expectEqual(@as(isize, -1), receive(fds[1], &output));
    try std.testing.expectEqual(c.E.PROTO, std.posix.errno(-1));
}
