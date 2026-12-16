//! A small syscall surface shared by the existing runtimes. Linux retains its
//! native syscalls; Darwin implements readiness and timers with kqueue and IPC
//! with bounded stream framing. Raw calls use negative errno return values.
const std = @import("std");
const builtin = @import("builtin");
pub const stream_ipc = builtin.os.tag == .macos;

pub const os = switch (builtin.os.tag) {
    .linux => std.os.linux,
    .macos => @import("platform/darwin.zig"),
    else => @compileError("mnfld supports Linux and macOS"),
};
pub const SignalMask = @import("signals.zig").Mask;
pub const readSignals = @import("signals.zig").read;
pub const SendResult = enum { sent, blocked, closed };

pub fn socketPending(fd: i32) bool {
    return if (stream_ipc) @import("stream_transport.zig").pending(fd) else false;
}

pub fn flushSocket(fd: i32) !SendResult {
    if (!stream_ipc) return .sent;
    const result = @import("stream_transport.zig").flush(fd);
    return switch (result) {
        1 => .sent,
        0 => .blocked,
        else => switch (std.posix.errno(-1)) {
            .PIPE, .CONNRESET, .NOTCONN => .closed,
            else => |err| std.posix.unexpectedErrno(err),
        },
    };
}

test {
    _ = @import("stream_transport.zig");
}
