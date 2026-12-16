//! Signals remain event-loop-owned: signalfd on Linux, a nonblocking self-pipe
//! on macOS. Install the resize handler before terminal probing starts.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const watched_signals = [_]posix.SIG{ .WINCH, .CHLD, .HUP, .INT, .QUIT, .TERM };
const use_signalfd = builtin.os.tag == .linux;

var pipe_fds: [2]i32 = .{ -1, -1 };
var pipe_users: usize = 0;
var pending: u32 = 0;

fn handler(signal: posix.SIG) callconv(.c) void {
    const saved_errno = std.c._errno().*;
    const bit: u5 = @intCast(@backingInt(signal) - 1);
    const bits: *volatile u32 = &pending;
    bits.* |= @as(u32, 1) << bit;
    // The bitmap retains every signal kind even if the wakeup pipe fills.
    const byte: [1]u8 = .{1};
    _ = std.c.write(pipe_fds[1], &byte, byte.len);
    std.c._errno().* = saved_errno;
}

pub const Mask = struct {
    watched: posix.sigset_t,
    original: posix.sigset_t = undefined,
    actions: if (use_signalfd) void else [watched_signals.len]posix.Sigaction = undefined,
    active: bool = false,

    pub fn blockResize() !Mask {
        var watched = posix.sigemptyset();
        posix.sigaddset(&watched, .WINCH);
        return install(watched);
    }

    pub fn block(winch: bool, child: bool) !Mask {
        var watched = posix.sigemptyset();
        for (watched_signals) |signal| {
            if (signal == .WINCH and !winch) continue;
            if (signal == .CHLD and !child) continue;
            posix.sigaddset(&watched, signal);
        }
        return install(watched);
    }

    fn install(watched: posix.sigset_t) !Mask {
        var self: Mask = .{ .watched = watched };
        if (use_signalfd) {
            posix.sigprocmask(posix.SIG.BLOCK, &watched, &self.original);
        } else {
            if (pipe_users == 0) {
                if (std.c.pipe(&pipe_fds) < 0) return posix.unexpectedErrno(posix.errno(-1));
                errdefer {
                    _ = std.c.close(pipe_fds[0]);
                    _ = std.c.close(pipe_fds[1]);
                }
                for (pipe_fds) |fd| {
                    if (std.c.fcntl(fd, posix.F.SETFD, @as(c_int, posix.FD_CLOEXEC)) < 0)
                        return posix.unexpectedErrno(posix.errno(-1));
                    const flags = std.c.fcntl(fd, posix.F.GETFL);
                    const nonblock: c_int = @bitCast(posix.O{ .NONBLOCK = true });
                    if (flags < 0 or std.c.fcntl(fd, posix.F.SETFL, flags | nonblock) < 0)
                        return posix.unexpectedErrno(posix.errno(-1));
                }
                pending = 0;
            }
            pipe_users += 1;
            var all = posix.sigemptyset();
            for (watched_signals) |signal| posix.sigaddset(&all, signal);
            const action: posix.Sigaction = .{
                .handler = .{ .handler = handler },
                .mask = all,
                .flags = 0,
            };
            for (watched_signals, 0..) |signal, index| {
                if (posix.sigismember(&watched, signal))
                    posix.sigaction(signal, &action, &self.actions[index]);
            }
        }
        self.active = true;
        return self;
    }

    pub fn restore(self: *Mask) void {
        if (!self.active) return;
        if (use_signalfd) {
            posix.sigprocmask(posix.SIG.SETMASK, &self.original, null);
        } else {
            for (watched_signals, 0..) |signal, index| {
                if (posix.sigismember(&self.watched, signal))
                    posix.sigaction(signal, &self.actions[index], null);
            }
            pipe_users -= 1;
            if (pipe_users == 0) {
                _ = std.c.close(pipe_fds[0]);
                _ = std.c.close(pipe_fds[1]);
                pipe_fds = .{ -1, -1 };
                pending = 0;
            }
        }
        self.active = false;
    }

    pub fn source(self: *const Mask) !i32 {
        if (use_signalfd)
            return posix.signalfd(-1, &self.watched, std.os.linux.SFD.CLOEXEC | std.os.linux.SFD.NONBLOCK);
        const fd = std.c.fcntl(pipe_fds[0], posix.F.DUPFD_CLOEXEC, @as(c_int, 0));
        if (fd < 0) return posix.unexpectedErrno(posix.errno(-1));
        return fd;
    }
};

pub fn read(fd: i32, output: *[8]posix.SIG) !usize {
    if (use_signalfd) {
        var infos: [8]std.os.linux.signalfd_siginfo = undefined;
        const count = posix.read(fd, std.mem.sliceAsBytes(&infos)) catch |err| switch (err) {
            error.WouldBlock => return 0,
            else => return err,
        };
        if (count % @sizeOf(std.os.linux.signalfd_siginfo) != 0) return error.ShortSignalRead;
        const length = count / @sizeOf(std.os.linux.signalfd_siginfo);
        for (infos[0..length], 0..) |info, index| output[index] = @fromBackingInt(@intCast(info.signo));
        return length;
    }
    var all = posix.sigemptyset();
    for (watched_signals) |signal| posix.sigaddset(&all, signal);
    var original: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &all, &original);
    defer posix.sigprocmask(posix.SIG.SETMASK, &original, null);
    var bytes: [256]u8 = undefined;
    while (true) {
        const amount = posix.read(fd, &bytes) catch |err| switch (err) {
            error.WouldBlock => break,
            else => return err,
        };
        if (amount == 0) break;
    }
    var length: usize = 0;
    for (watched_signals) |signal| {
        const bit: u5 = @intCast(@backingInt(signal) - 1);
        if (pending & (@as(u32, 1) << bit) != 0) {
            output[length] = signal;
            length += 1;
        }
    }
    pending = 0;
    return length;
}
