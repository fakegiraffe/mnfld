//! Darwin implementation of the runtimes' narrow raw-syscall interface.
//! The EPOLL-shaped flags are private readiness bits, translated to kqueue.
const std = @import("std");
const c = std.c;
const transport = @import("../stream_transport.zig");

pub const E = c.E;
pub const AF = c.AF;
pub const F = c.F;
pub const O = c.O;
pub const T = struct {
    pub const IOCGWINSZ: u32 = @intCast(c.T.IOCGWINSZ);
    // _IOW('t', 103, struct winsize), from Darwin sys/ttycom.h.
    pub const IOCSWINSZ: u32 = 0x80087467;
};
pub const W = c.W;
pub const POLL = c.POLL;
pub const SO = c.SO;
pub const SOL = c.SOL;
pub const sockaddr = c.sockaddr;
pub const socklen_t = c.socklen_t;
pub const timespec = c.timespec;
pub const SOCK = struct {
    pub const SEQPACKET = c.SOCK.STREAM;
    pub const CLOEXEC: u32 = 0x10000000;
    pub const NONBLOCK: u32 = 0x20000000;
};
pub const MSG = struct {
    pub const NOSIGNAL: u32 = 0;
};
pub const EPOLL = struct {
    pub const IN: u32 = 1;
    pub const OUT: u32 = 4;
    pub const ERR: u32 = 8;
    pub const HUP: u32 = 16;
    pub const RDHUP: u32 = 0x2000;
    pub const CLOEXEC: u32 = 0;
    pub const CTL_ADD: u32 = 1;
    pub const CTL_DEL: u32 = 2;
    pub const CTL_MOD: u32 = 3;
};
pub const epoll_event = struct {
    events: u32,
    data: extern union { fd: i32, u64: u64 },
};
pub const itimerspec = extern struct {
    it_interval: timespec,
    it_value: timespec,
};
const Timer = struct {
    fd: i32 = -1,
    clock: c.clockid_t = .MONOTONIC,
    interval: u64 = 0,
    deadline: u64 = 0,
    first: bool = false,
};
var timers: [8]Timer = @splat(.{});

fn raw(result: anytype) usize {
    return if (result < 0) failure(std.posix.errno(-1)) else @intCast(result);
}

fn failure(err: E) usize {
    return @bitCast(-@as(isize, @intCast(@backingInt(err))));
}

pub fn errno(result: usize) E {
    const signed: isize = @bitCast(result);
    return if (signed < 0 and signed >= -4095) @fromBackingInt(@intCast(-signed)) else .SUCCESS;
}

pub fn close(fd: i32) usize {
    transport.forget(fd);
    for (&timers) |*timer| if (timer.fd == fd) {
        timer.* = .{};
    };
    return raw(c.close(fd));
}
pub fn write(fd: i32, bytes: [*]const u8, length: usize) usize {
    return raw(c.write(fd, bytes, length));
}
pub fn read(fd: i32, bytes: [*]u8, length: usize) usize {
    for (&timers) |*timer| {
        if (timer.fd != fd) continue;
        if (length != @sizeOf(u64)) return failure(.INVAL);
        var event: [1]c.Kevent = undefined;
        const zero: timespec = .{ .sec = 0, .nsec = 0 };
        const count = c.kevent(fd, undefined, 0, &event, 1, &zero);
        if (count < 0) return raw(count);
        if (count == 0) return failure(.AGAIN);
        const expirations: u64 = @intCast(@max(1, event[0].data));
        @memcpy(bytes[0..length], std.mem.asBytes(&expirations));
        if (timer.first) {
            timer.first = false;
            if (timer.interval != 0) {
                const result = armTimer(fd, timer.interval, false);
                if (errno(result) != .SUCCESS) return result;
            }
        }
        timer.deadline = if (timer.interval == 0) 0 else now(timer.clock) + timer.interval;
        return length;
    }
    return raw(c.read(fd, bytes, length));
}
const native = struct {
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
};
pub fn ioctl(fd: i32, request: u32, arg: usize) usize {
    return raw(native.ioctl(fd, request, arg));
}
pub fn fcntl(fd: i32, command: i32, arg: usize) usize {
    return raw(c.fcntl(fd, command, arg));
}
pub fn waitpid(pid: i32, status: *i32, flags: u32) usize {
    return raw(c.waitpid(pid, status, @intCast(flags)));
}
pub const getuid = c.getuid;
pub const getpid = c.getpid;
pub fn setsid() usize {
    return raw(c.setsid());
}
pub fn clock_gettime(clock: c.clockid_t, value: *timespec) usize {
    return raw(c.clock_gettime(clock, value));
}
pub fn open(path: [*:0]const u8, flags: O, mode: u32) usize {
    return raw(c.open(path, flags, mode));
}
pub fn flock(fd: i32, operation: i32) usize {
    return raw(c.flock(fd, operation));
}
pub fn mkdir(path: [*:0]const u8, mode: u32) usize {
    return raw(c.mkdir(path, @intCast(mode)));
}
pub fn chmod(path: [*:0]const u8, mode: u32) usize {
    return raw(c.chmod(path, @intCast(mode)));
}
pub fn unlink(path: [*:0]const u8) usize {
    return raw(c.unlink(path));
}
pub fn bind(fd: i32, address: *const sockaddr, length: socklen_t) usize {
    return raw(c.bind(fd, address, length));
}
pub fn listen(fd: i32, backlog: u32) usize {
    return raw(c.listen(fd, @intCast(backlog)));
}
pub fn connect(fd: i32, address: *const sockaddr, length: socklen_t) usize {
    return raw(c.connect(fd, address, length));
}

fn configureFd(fd: i32, nonblocking: bool) usize {
    if (c.fcntl(fd, F.SETFD, @as(c_int, std.posix.FD_CLOEXEC)) < 0) return raw(@as(c_int, -1));
    if (nonblocking) {
        const flags = c.fcntl(fd, F.GETFL);
        const nonblock: c_int = @bitCast(O{ .NONBLOCK = true });
        if (flags < 0 or c.fcntl(fd, F.SETFL, flags | nonblock) < 0) return raw(@as(c_int, -1));
    }
    return 0;
}

fn configureSocket(fd: i32, nonblocking: bool) usize {
    const result = configureFd(fd, nonblocking);
    if (errno(result) != .SUCCESS) return result;
    const one: c_int = 1;
    if (c.setsockopt(fd, SOL.SOCKET, SO.NOSIGPIPE, &one, @sizeOf(c_int)) < 0) return raw(@as(c_int, -1));
    if (!transport.register(fd)) return raw(@as(c_int, -1));
    return 0;
}

pub fn pipe2(fds: *[2]i32, flags: O) usize {
    const result = raw(c.pipe(fds));
    if (errno(result) != .SUCCESS) return result;
    for (fds.*) |fd| {
        const configured = configureFd(fd, flags.NONBLOCK);
        if (errno(configured) != .SUCCESS) {
            _ = close(fds[0]);
            _ = close(fds[1]);
            return configured;
        }
    }
    return 0;
}

pub fn socket(domain: u32, socket_type: u32, protocol: u32) usize {
    const fd = c.socket(domain, socket_type & ~(SOCK.CLOEXEC | SOCK.NONBLOCK), protocol);
    if (fd < 0) return raw(fd);
    const result = configureSocket(fd, socket_type & SOCK.NONBLOCK != 0);
    if (errno(result) != .SUCCESS) {
        _ = close(fd);
        return result;
    }
    return @intCast(fd);
}

pub fn socketpair(domain: u32, socket_type: u32, protocol: u32, fds: *[2]i32) usize {
    if (c.socketpair(domain, socket_type & ~(SOCK.CLOEXEC | SOCK.NONBLOCK), protocol, fds) < 0)
        return raw(@as(c_int, -1));
    for (fds.*) |fd| {
        const result = configureSocket(fd, socket_type & SOCK.NONBLOCK != 0);
        if (errno(result) != .SUCCESS) {
            _ = close(fds[0]);
            _ = close(fds[1]);
            return result;
        }
    }
    return 0;
}

pub fn accept4(fd: i32, address: ?*sockaddr, length: ?*socklen_t, flags: u32) usize {
    const accepted = c.accept(fd, address, length);
    if (accepted < 0) return raw(accepted);
    const result = configureSocket(accepted, flags & SOCK.NONBLOCK != 0);
    if (errno(result) != .SUCCESS) {
        _ = close(accepted);
        return result;
    }
    return @intCast(accepted);
}

pub fn sendto(fd: i32, bytes: [*]const u8, length: usize, _: u32, _: ?*const sockaddr, _: socklen_t) usize {
    return raw(transport.send(fd, bytes[0..length]));
}
pub fn recvfrom(fd: i32, bytes: [*]u8, length: usize, _: u32, _: ?*sockaddr, _: ?*socklen_t) usize {
    return raw(transport.receive(fd, bytes[0..length]));
}

pub fn epoll_create1(_: u32) usize {
    const fd = c.kqueue();
    if (fd < 0) return raw(fd);
    const result = configureFd(fd, false);
    if (errno(result) != .SUCCESS) {
        _ = close(fd);
        return result;
    }
    return @intCast(fd);
}

fn change(fd: i32, ident: usize, filter: i16, flags: u16, fflags: u32, data: isize, tag: u64) usize {
    const changes: [1]c.Kevent = .{.{
        .ident = ident,
        .filter = filter,
        .flags = flags,
        .fflags = fflags,
        .data = data,
        .udata = @intCast(tag),
    }};
    return raw(c.kevent(fd, &changes, 1, undefined, 0, null));
}

pub fn epoll_ctl(queue: i32, operation: u32, fd: i32, event: ?*const epoll_event) usize {
    const ident: usize = @intCast(fd);
    if (operation == EPOLL.CTL_DEL) {
        _ = change(queue, ident, c.EVFILT.READ, c.EV.DELETE, 0, 0, 0);
        _ = change(queue, ident, c.EVFILT.WRITE, c.EV.DELETE, 0, 0, 0);
        return 0;
    }
    const interest = event.?;
    // Do not enable read notifications while the consumer is backpressured.
    const flags: u16 = c.EV.ADD | (if (interest.events & EPOLL.IN != 0) @as(u16, c.EV.ENABLE) else @as(u16, c.EV.DISABLE));
    var result = change(queue, ident, c.EVFILT.READ, flags, 0, 0, interest.data.u64);
    if (errno(result) != .SUCCESS) return result;
    if (interest.events & EPOLL.OUT != 0) {
        result = change(queue, ident, c.EVFILT.WRITE, c.EV.ADD | c.EV.ENABLE, 0, 0, interest.data.u64);
        if (errno(result) != .SUCCESS) return result;
    } else _ = change(queue, ident, c.EVFILT.WRITE, c.EV.DELETE, 0, 0, 0);
    return 0;
}

pub fn epoll_wait(queue: i32, output: [*]epoll_event, capacity: u32, timeout_ms: i32) usize {
    var events: [32]c.Kevent = undefined;
    const timeout: timespec = .{ .sec = @divTrunc(timeout_ms, 1000), .nsec = @as(isize, @mod(timeout_ms, 1000)) * std.time.ns_per_ms };
    const result = c.kevent(queue, undefined, 0, &events, @intCast(@min(capacity, events.len)), if (timeout_ms < 0) null else &timeout);
    if (result < 0) return raw(result);
    var count: usize = 0;
    for (events[0..@intCast(result)]) |event| {
        var flags: u32 = if (event.filter == c.EVFILT.READ) EPOLL.IN else EPOLL.OUT;
        if (event.flags & c.EV.EOF != 0) flags |= EPOLL.HUP | EPOLL.RDHUP;
        if (event.flags & c.EV.ERROR != 0) flags |= EPOLL.ERR;
        // kqueue can report read and write separately. Match epoll's one event
        // per descriptor so closing a client cannot leave a second stale event.
        for (output[0..count]) |*previous| {
            if (previous.data.u64 == event.udata) {
                previous.events |= flags;
                break;
            }
        } else {
            output[count] = .{ .events = flags, .data = .{ .u64 = event.udata } };
            count += 1;
        }
    }
    return count;
}

fn now(clock: c.clockid_t) u64 {
    var value: timespec = undefined;
    if (c.clock_gettime(clock, &value) < 0) return 0;
    return @as(u64, @intCast(value.sec)) * std.time.ns_per_s + @as(u64, @intCast(value.nsec));
}
fn nanos(value: timespec) u64 {
    return @as(u64, @intCast(value.sec)) * std.time.ns_per_s + @as(u64, @intCast(value.nsec));
}
fn fromNanos(value: u64) timespec {
    return .{ .sec = @intCast(value / std.time.ns_per_s), .nsec = @intCast(value % std.time.ns_per_s) };
}
fn findTimer(fd: i32) ?*Timer {
    for (&timers) |*timer| if (timer.fd == fd) return timer;
    return null;
}

pub fn timerfd_create(clock: c.clockid_t, _: O) usize {
    for (&timers) |*timer| {
        if (timer.fd != -1) continue;
        const result = epoll_create1(0);
        if (errno(result) != .SUCCESS) return result;
        timer.* = .{ .fd = @intCast(result), .clock = clock };
        return result;
    }
    return failure(.NFILE);
}

fn armTimer(fd: i32, delay_ns: u64, once: bool) usize {
    return change(fd, 1, c.EVFILT.TIMER, c.EV.ADD | c.EV.ENABLE | (if (once) @as(u16, c.EV.ONESHOT) else 0), c.NOTE.NSECONDS, @intCast(@max(delay_ns, 1)), 0);
}

pub fn timerfd_settime(fd: i32, flags: packed struct(u32) { ABSTIME: bool = false, _: u31 = 0 }, value: *const itimerspec, old: ?*itimerspec) usize {
    const timer = findTimer(fd) orelse return failure(.BADF);
    if (old) |previous| _ = timerfd_gettime(fd, previous);
    timer.interval = nanos(value.it_interval);
    const start = nanos(value.it_value);
    if (start == 0) {
        timer.deadline = 0;
        timer.first = false;
        const result = change(fd, 1, c.EVFILT.TIMER, c.EV.DELETE, 0, 0, 0);
        return if (errno(result) == .NOENT) 0 else result;
    }
    const current = now(timer.clock);
    const delay = if (flags.ABSTIME) start -| current else start;
    timer.deadline = current + @max(delay, 1);
    timer.first = timer.interval != 0 and delay != timer.interval;
    return armTimer(fd, delay, timer.first or timer.interval == 0);
}

pub fn timerfd_gettime(fd: i32, value: *itimerspec) usize {
    const timer = findTimer(fd) orelse return failure(.BADF);
    value.* = .{ .it_interval = fromNanos(timer.interval), .it_value = fromNanos(timer.deadline -| now(timer.clock)) };
    return 0;
}

test "Darwin readiness can pause and resume a descriptor without spinning" {
    var pipe: [2]i32 = undefined;
    try std.testing.expectEqual(E.SUCCESS, errno(pipe2(&pipe, .{ .CLOEXEC = true, .NONBLOCK = true })));
    defer _ = close(pipe[0]);
    defer _ = close(pipe[1]);
    const created = epoll_create1(0);
    try std.testing.expectEqual(E.SUCCESS, errno(created));
    const queue: i32 = @intCast(created);
    defer _ = close(queue);
    var interest: epoll_event = .{ .events = EPOLL.IN, .data = .{ .u64 = @intCast(pipe[0]) } };
    try std.testing.expectEqual(E.SUCCESS, errno(epoll_ctl(queue, EPOLL.CTL_ADD, pipe[0], &interest)));
    try std.testing.expectEqual(@as(usize, 1), write(pipe[1], "x", 1));
    var events: [2]epoll_event = undefined;
    try std.testing.expectEqual(@as(usize, 1), epoll_wait(queue, &events, events.len, 100));
    try std.testing.expect(events[0].events & EPOLL.IN != 0);
    try std.testing.expectEqual(pipe[0], events[0].data.fd);
    interest.events = 0;
    try std.testing.expectEqual(E.SUCCESS, errno(epoll_ctl(queue, EPOLL.CTL_MOD, pipe[0], &interest)));
    try std.testing.expectEqual(@as(usize, 0), epoll_wait(queue, &events, events.len, 0));
    interest.events = EPOLL.IN;
    try std.testing.expectEqual(E.SUCCESS, errno(epoll_ctl(queue, EPOLL.CTL_MOD, pipe[0], &interest)));
    try std.testing.expectEqual(@as(usize, 1), epoll_wait(queue, &events, events.len, 0));
    try std.testing.expectEqual(E.SUCCESS, errno(epoll_ctl(queue, EPOLL.CTL_DEL, pipe[0], null)));
    try std.testing.expectEqual(@as(usize, 0), epoll_wait(queue, &events, events.len, 0));
}

test "Darwin timer wakes its parent queue and disarms cleanly" {
    const created_timer = timerfd_create(.MONOTONIC, .{ .CLOEXEC = true, .NONBLOCK = true });
    try std.testing.expectEqual(E.SUCCESS, errno(created_timer));
    const timer: i32 = @intCast(created_timer);
    defer _ = close(timer);
    const created_queue = epoll_create1(0);
    try std.testing.expectEqual(E.SUCCESS, errno(created_queue));
    const queue: i32 = @intCast(created_queue);
    defer _ = close(queue);
    const interest: epoll_event = .{ .events = EPOLL.IN, .data = .{ .u64 = @intCast(timer) } };
    try std.testing.expectEqual(E.SUCCESS, errno(epoll_ctl(queue, EPOLL.CTL_ADD, timer, &interest)));
    var events: [2]epoll_event = undefined;
    try std.testing.expectEqual(@as(usize, 0), epoll_wait(queue, &events, events.len, 0));
    var value: itimerspec = .{
        .it_interval = .{ .sec = 0, .nsec = std.time.ns_per_ms },
        .it_value = .{ .sec = 0, .nsec = std.time.ns_per_ms },
    };
    try std.testing.expectEqual(E.SUCCESS, errno(timerfd_settime(timer, .{}, &value, null)));
    try std.testing.expectEqual(@as(usize, 1), epoll_wait(queue, &events, events.len, 1000));
    var expirations: u64 = 0;
    const bytes = std.mem.asBytes(&expirations);
    try std.testing.expectEqual(@as(usize, 8), read(timer, bytes.ptr, bytes.len));
    try std.testing.expect(expirations > 0);
    value = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = 0, .nsec = 0 } };
    try std.testing.expectEqual(E.SUCCESS, errno(timerfd_settime(timer, .{}, &value, null)));
    try std.testing.expectEqual(@as(usize, 0), epoll_wait(queue, &events, events.len, 0));
}
