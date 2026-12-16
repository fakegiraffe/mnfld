//! POSIX PTY runtime. The hot path is one epoll thread, fixed-size I/O
//! buffers, and a bounded ring between client input and the pane PTY.

const std = @import("std");
const c = @import("libc.zig");
const platform = @import("platform.zig");
const os = platform.os;
const model = @import("model.zig");
const render = @import("render.zig");

const stdin_fd: i32 = 0;
const stdout_fd: i32 = 1;
const queue_capacity = 64 * 1024;

const EventTag = enum(u64) {
    stdin = 1,
    pty = 2,
    signal = 3,
};

extern "c" fn forkpty(
    master: *c_int,
    name: ?[*]u8,
    term: ?*const c.Termios,
    size: ?*const std.posix.winsize,
) std.posix.pid_t;

const ByteQueue = struct {
    bytes: [queue_capacity]u8 = undefined,
    head: usize = 0,
    len: usize = 0,

    fn isFull(self: *const ByteQueue) bool {
        return self.len == self.bytes.len;
    }

    fn writeSlice(self: *ByteQueue) []u8 {
        if (self.isFull()) return self.bytes[0..0];
        const tail = (self.head + self.len) % self.bytes.len;
        const available = self.bytes.len - self.len;
        return self.bytes[tail..][0..@min(available, self.bytes.len - tail)];
    }

    fn produce(self: *ByteQueue, amount: usize) void {
        std.debug.assert(amount <= self.bytes.len - self.len);
        self.len += amount;
    }

    fn readSlice(self: *const ByteQueue) []const u8 {
        if (self.len == 0) return self.bytes[0..0];
        return self.bytes[self.head..][0..@min(self.len, self.bytes.len - self.head)];
    }

    fn consume(self: *ByteQueue, amount: usize) void {
        std.debug.assert(amount <= self.len);
        self.head = (self.head + amount) % self.bytes.len;
        self.len -= amount;
    }

    fn append(self: *ByteQueue, source: []const u8) usize {
        var copied: usize = 0;
        while (copied < source.len and !self.isFull()) {
            const destination = self.writeSlice();
            const amount = @min(destination.len, source.len - copied);
            @memcpy(destination[0..amount], source[copied..][0..amount]);
            self.produce(amount);
            copied += amount;
        }
        return copied;
    }
};

const ClientTerminal = struct {
    original_termios: c.Termios,
    active: bool = false,

    fn enter() !ClientTerminal {
        if (std.c.isatty(stdin_fd) != 1 or std.c.isatty(stdout_fd) != 1)
            return error.NotATerminal;

        const original_termios = try c.getTermios(stdin_fd);

        var raw = original_termios;
        raw.iflag.BRKINT = false;
        raw.iflag.ICRNL = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        raw.iflag.IXON = false;
        raw.oflag.OPOST = false;
        raw.cflag.CSIZE = .CS8;
        raw.lflag.ECHO = false;
        raw.lflag.ICANON = false;
        raw.lflag.IEXTEN = false;
        raw.lflag.ISIG = false;
        raw.cc[@backingInt(std.posix.V.MIN)] = 1;
        raw.cc[@backingInt(std.posix.V.TIME)] = 0;

        try c.setTermios(stdin_fd, .FLUSH, raw);
        errdefer c.setTermios(stdin_fd, .FLUSH, original_termios) catch {};

        try writeAll(stdout_fd, "\x1b[?1049h\x1b[2J\x1b[H\x1b[?25l");
        return .{
            .original_termios = original_termios,
            .active = true,
        };
    }

    fn restore(self: *ClientTerminal) void {
        if (!self.active) return;
        writeAll(stdout_fd, "\x1b[0m\x1b[?25h\x1b[?1049l") catch {};
        c.setTermios(stdin_fd, .FLUSH, self.original_termios) catch {};
        self.active = false;
    }
};

const SignalMask = platform.SignalMask;

test "standalone PTY runtime can be linked" {
    std.mem.doNotOptimizeAway(&run);
}

pub fn run(
    allocator: std.mem.Allocator,
    io: std.Io,
    shell: [:0]const u8,
    environment: [*:null]const ?[*:0]const u8,
) !u8 {
    var outer_size = try terminalSize();
    if (outer_size.col == 0 or outer_size.row < 2) return error.TerminalTooSmall;

    var signal_mask = try SignalMask.block(true, true);
    defer signal_mask.restore();

    var client_terminal = try ClientTerminal.enter();
    defer client_terminal.restore();

    var child_size = paneSize(outer_size);
    var master: c_int = -1;
    const child_pid = forkpty(
        &master,
        null,
        &client_terminal.original_termios,
        &child_size,
    );
    if (child_pid < 0) return std.posix.unexpectedErrno(std.posix.errno(-1));
    if (child_pid == 0) {
        signal_mask.restore();
        const argv = [_:null]?[*:0]const u8{shell.ptr};
        _ = std.c.execve(shell.ptr, &argv, environment);
        std.c._exit(127);
    }
    defer closeFd(master);

    const master_flags = try getFileFlags(master);
    try setFileFlags(master, master_flags | nonblock_flag);

    const signal_fd = try signal_mask.source();
    defer closeFd(signal_fd);

    const epoll_fd = try createEpoll();
    defer closeFd(epoll_fd);
    try addEpoll(epoll_fd, stdin_fd, os.EPOLL.IN, .stdin);
    try addEpoll(
        epoll_fd,
        master,
        os.EPOLL.IN | os.EPOLL.RDHUP,
        .pty,
    );
    try addEpoll(epoll_fd, signal_fd, os.EPOLL.IN, .signal);

    var session = model.Session.init(allocator);
    defer session.deinit();
    const pane_id = try session.createPane(outer_size.col, outer_size.row - 1);
    const pane = session.pane(pane_id).?;
    var view = try render.ClientView.init(allocator, pane.screen.rows);
    defer view.deinit();

    var output_buffer: [128 * 1024]u8 = undefined;
    var output_file: std.Io.File.Writer = .init(.stdout(), io, &output_buffer);
    const writer = &output_file.interface;

    var input: ByteQueue = .{};
    var pty_open = true;
    var stdin_enabled = true;
    var pty_write_enabled = false;
    var child_exited = false;
    var child_status: u32 = 0;
    var termination_code: ?u8 = null;
    var status_dirty = true;

    try drawFrame(&view, &pane.screen, writer, outer_size, &status_dirty);

    var events: [8]os.epoll_event = undefined;
    event_loop: while (!child_exited or pty_open) {
        const event_count = try waitEpoll(epoll_fd, &events);
        var frame_dirty = false;

        for (events[0..event_count]) |event| {
            const tag: EventTag = @fromBackingInt(@intCast(event.data.u64));
            switch (tag) {
                .stdin => {
                    if (try fillInput(&input)) {
                        stdin_enabled = false;
                        try modifyEpoll(epoll_fd, stdin_fd, 0, .stdin);
                    }
                },
                .pty => {
                    if (try drainPty(master, pane)) |closed| pty_open = !closed;
                    if ((event.events & (os.EPOLL.HUP | os.EPOLL.ERR)) != 0)
                        pty_open = false;
                    frame_dirty = true;
                },
                .signal => {
                    var resized = false;
                    var saw_child = false;
                    var termination_signal: ?std.posix.SIG = null;
                    try drainSignals(signal_fd, &resized, &saw_child, &termination_signal);
                    if (termination_signal) |signal| {
                        termination_code = 128 + @as(u8, @intCast(@backingInt(signal)));
                        break :event_loop;
                    }
                    if (resized) {
                        const new_size = try terminalSize();
                        if (new_size.col != 0 and new_size.row >= 2 and
                            (new_size.col != outer_size.col or new_size.row != outer_size.row))
                        {
                            outer_size = new_size;
                            child_size = paneSize(outer_size);
                            try setPtySize(master, &child_size);
                            try pane.screen.resize(outer_size.col, outer_size.row - 1);
                            try view.resize(pane.screen.rows);
                            try writer.writeAll("\x1b[2J");
                            status_dirty = true;
                            frame_dirty = true;
                        }
                    }
                    if (saw_child)
                        child_exited = try reapChild(child_pid, &child_status);
                },
            }
        }

        if (pty_open) try servicePtyInput(master, pane, &input);

        const want_pty_write = pty_open and
            (input.len != 0 or pane.parser.pendingResponse().len != 0);
        if (want_pty_write != pty_write_enabled) {
            const flags: u32 = os.EPOLL.IN | os.EPOLL.RDHUP |
                (if (want_pty_write) @as(u32, os.EPOLL.OUT) else 0);
            try modifyEpoll(epoll_fd, master, flags, .pty);
            pty_write_enabled = want_pty_write;
        }
        if (!stdin_enabled and !input.isFull() and pty_open) {
            try modifyEpoll(epoll_fd, stdin_fd, os.EPOLL.IN, .stdin);
            stdin_enabled = true;
        }

        if (frame_dirty or status_dirty)
            try drawFrame(&view, &pane.screen, writer, outer_size, &status_dirty);

        // A very short-lived child can exit before signalfd is registered.
        if (!child_exited) child_exited = try reapChild(child_pid, &child_status);
        if (child_exited and pty_open) {
            if (try drainPty(master, pane)) |closed| pty_open = !closed;
        }
    }

    try writer.flush();
    return termination_code orelse childExitCode(child_status);
}

fn fillInput(queue: *ByteQueue) !bool {
    if (queue.isFull()) return true;

    // stdin deliberately remains blocking. epoll guarantees that this one
    // read has data available, and limiting the handler to one read prevents
    // a second call from blocking. Setting O_NONBLOCK here is unsafe because
    // terminal stdin/stdout are commonly dup'd from one open file description;
    // changing fd 0 can therefore make renderer writes on fd 1 fail with
    // EAGAIN as well.
    const destination = queue.writeSlice();
    const amount = std.posix.read(stdin_fd, destination) catch |err| switch (err) {
        error.WouldBlock => return false,
        else => return err,
    };
    if (amount == 0) return true;
    queue.produce(amount);
    return queue.isFull();
}

fn flushInput(master: i32, queue: *ByteQueue) !void {
    while (queue.len != 0) {
        const source = queue.readSlice();
        const result = os.write(master, source.ptr, source.len);
        switch (os.errno(result)) {
            .SUCCESS => {
                if (result == 0) return;
                queue.consume(result);
            },
            .INTR => continue,
            .AGAIN => return,
            .IO => return,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn servicePtyInput(master: i32, pane: *model.Pane, queue: *ByteQueue) !void {
    var response = pane.parser.pendingResponse();
    if (response.len != 0) {
        const copied = queue.append(response);
        pane.parser.consumeResponse(copied);
    }
    if (queue.len != 0) try flushInput(master, queue);

    // If flushing user input made room for a terminal response, enqueue it
    // immediately rather than waiting for another readiness notification.
    response = pane.parser.pendingResponse();
    if (response.len != 0 and !queue.isFull()) {
        const copied = queue.append(response);
        pane.parser.consumeResponse(copied);
        if (queue.len != 0) try flushInput(master, queue);
    }
}

fn drainPty(master: i32, pane: *model.Pane) !?bool {
    var bytes: [32 * 1024]u8 = undefined;
    while (true) {
        const amount = std.posix.read(master, &bytes) catch |err| switch (err) {
            error.WouldBlock => return null,
            error.InputOutput => return true,
            else => return err,
        };
        if (amount == 0) return true;
        pane.feed(bytes[0..amount]);
    }
}

fn drainSignals(
    signal_fd: i32,
    resized: *bool,
    saw_child: *bool,
    termination_signal: *?std.posix.SIG,
) !void {
    var signals: [8]std.posix.SIG = undefined;
    while (true) {
        const amount = try platform.readSignals(signal_fd, &signals);
        if (amount == 0) return;
        for (signals[0..amount]) |signal| {
            if (signal == .WINCH) resized.* = true;
            if (signal == .CHLD) saw_child.* = true;
            switch (signal) {
                .HUP, .INT, .QUIT, .TERM => termination_signal.* = signal,
                else => {},
            }
        }
    }
}

fn drawFrame(
    view: *render.ClientView,
    screen: *const @import("terminal/screen.zig").Screen,
    writer: *std.Io.Writer,
    outer_size: std.posix.winsize,
    status_dirty: *bool,
) !void {
    if (status_dirty.*) {
        try drawStatus(writer, outer_size.row, outer_size.col);
        status_dirty.* = false;
        view.invalidateCursor();
    }
    try view.draw(screen, writer);
    try writer.flush();
}

fn drawStatus(writer: *std.Io.Writer, row: usize, cols: usize) !void {
    const left = " MNF: local ";
    const tab = " 1 shell ";
    const mode = " NORMAL ";

    try writer.print("\x1b[{d};1H\x1b[0m\x1b[48;2;24;25;38m\x1b[38;2;66;232;255m", .{row});
    const left_len = @min(cols, left.len);
    try writer.writeAll(left[0..left_len]);

    var remaining = cols - left_len;
    if (remaining != 0) {
        try writer.writeAll("\x1b[48;2;30;144;255m\x1b[38;2;8;7;19m");
        const tab_len = @min(remaining, tab.len);
        try writer.writeAll(tab[0..tab_len]);
        remaining -= tab_len;
    }
    try writer.writeAll("\x1b[48;2;24;25;38m\x1b[38;2;234;217;220m");
    try writer.splatByteAll(' ', remaining);
    if (cols >= mode.len) {
        try writer.print("\x1b[{d};{d}H\x1b[38;2;66;232;255m{s}", .{
            row,
            cols - mode.len + 1,
            mode,
        });
    }
    try writer.writeAll("\x1b[0m");
}

fn terminalSize() !std.posix.winsize {
    var size: std.posix.winsize = undefined;
    const result = os.ioctl(stdin_fd, os.T.IOCGWINSZ, @intFromPtr(&size));
    switch (os.errno(result)) {
        .SUCCESS => return size,
        .NOTTY => return error.NotATerminal,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn paneSize(outer: std.posix.winsize) std.posix.winsize {
    var result = outer;
    result.row -= 1;
    return result;
}

fn setPtySize(master: i32, size: *const std.posix.winsize) !void {
    const result = os.ioctl(master, os.T.IOCSWINSZ, @intFromPtr(size));
    switch (os.errno(result)) {
        .SUCCESS => {},
        .IO => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

const nonblock_flag: usize = @as(u32, @bitCast(os.O{ .NONBLOCK = true }));

fn getFileFlags(fd: i32) !usize {
    const result = os.fcntl(fd, os.F.GETFL, 0);
    return switch (os.errno(result)) {
        .SUCCESS => result,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn setFileFlags(fd: i32, flags: usize) !void {
    const result = os.fcntl(fd, os.F.SETFL, flags);
    switch (os.errno(result)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn writeAll(fd: i32, bytes: []const u8) !void {
    var offset: usize = 0;
    while (offset < bytes.len) {
        const result = os.write(fd, bytes[offset..].ptr, bytes.len - offset);
        switch (os.errno(result)) {
            .SUCCESS => {
                if (result == 0) return error.ShortWrite;
                offset += result;
            },
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn createEpoll() !i32 {
    const result = os.epoll_create1(os.EPOLL.CLOEXEC);
    return switch (os.errno(result)) {
        .SUCCESS => @intCast(result),
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn addEpoll(epoll_fd: i32, fd: i32, events: u32, tag: EventTag) !void {
    return controlEpoll(epoll_fd, os.EPOLL.CTL_ADD, fd, events, tag);
}

fn modifyEpoll(epoll_fd: i32, fd: i32, events: u32, tag: EventTag) !void {
    return controlEpoll(epoll_fd, os.EPOLL.CTL_MOD, fd, events, tag);
}

fn controlEpoll(epoll_fd: i32, operation: u32, fd: i32, events: u32, tag: EventTag) !void {
    var event: os.epoll_event = .{
        .events = events,
        .data = .{ .u64 = @backingInt(tag) },
    };
    const result = os.epoll_ctl(epoll_fd, operation, fd, &event);
    switch (os.errno(result)) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn waitEpoll(epoll_fd: i32, events: []os.epoll_event) !usize {
    while (true) {
        const result = os.epoll_wait(epoll_fd, events.ptr, @intCast(events.len), -1);
        switch (os.errno(result)) {
            .SUCCESS => return result,
            .INTR => continue,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

fn reapChild(pid: std.posix.pid_t, status: *u32) !bool {
    const result = os.waitpid(pid, @ptrCast(status), os.W.NOHANG);
    return switch (os.errno(result)) {
        .SUCCESS => result != 0,
        .CHILD => true,
        else => |err| std.posix.unexpectedErrno(err),
    };
}

fn childExitCode(status: u32) u8 {
    if (os.W.IFEXITED(status)) return os.W.EXITSTATUS(status);
    if (os.W.IFSIGNALED(status))
        return 128 + @as(u8, @intCast(@backingInt(os.W.TERMSIG(status))));
    return 1;
}

fn closeFd(fd: i32) void {
    _ = os.close(fd);
}

test "bounded byte queue wraps without allocation" {
    var queue: ByteQueue = .{};
    const first = queue.writeSlice();
    @memset(first, 'a');
    queue.produce(first.len);
    try std.testing.expect(queue.isFull());

    queue.consume(queue_capacity - 7);
    const wrapped = queue.writeSlice();
    try std.testing.expectEqual(@as(usize, queue_capacity - 7), wrapped.len);
    @memset(wrapped, 'b');
    queue.produce(wrapped.len);

    try std.testing.expectEqual(@as(usize, 7), queue.readSlice().len);
    queue.consume(7);
    try std.testing.expectEqual(@as(usize, queue_capacity - 7), queue.readSlice().len);
    try std.testing.expectEqual(@as(u8, 'b'), queue.readSlice()[0]);
}
