//! C library interfaces not currently exposed by std.c. The tm layout is
//! shared by the supported Linux and Darwin LP64 ABIs.
const std = @import("std");
const builtin = @import("builtin");

/// Linux libc uses 32 control characters, while the kernel termios type
/// exposed by Zig 0.17 has 19. Never pass that smaller buffer to libc or
/// forkpty: tcgetattr writes past its end and corrupts the caller's stack.
pub const Termios = switch (builtin.os.tag) {
    .linux => switch (builtin.cpu.arch) {
        .x86_64, .aarch64 => extern struct {
            iflag: @FieldType(std.posix.termios, "iflag"),
            oflag: @FieldType(std.posix.termios, "oflag"),
            cflag: @FieldType(std.posix.termios, "cflag"),
            lflag: @FieldType(std.posix.termios, "lflag"),
            line: u8,
            cc: [32]u8,
            ispeed: u32,
            ospeed: u32,
        },
        else => @compileError("Linux libc termios ABI supports x86_64 and aarch64"),
    },
    .macos => std.posix.termios,
    else => @compileError("mnfld supports Linux and macOS"),
};

const terminal = struct {
    extern "c" fn tcgetattr(fd: c_int, term: *Termios) c_int;
    extern "c" fn tcsetattr(fd: c_int, action: c_int, term: *const Termios) c_int;
};

pub fn getTermios(fd: c_int) std.posix.TermiosGetError!Termios {
    while (true) {
        var term: Termios = std.mem.zeroes(Termios);
        switch (std.posix.errno(terminal.tcgetattr(fd, &term))) {
            .SUCCESS => return term,
            .INTR => continue,
            .NOTTY => return error.NotATerminal,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub fn setTermios(fd: c_int, action: std.posix.TCSA, term: Termios) std.posix.TermiosSetError!void {
    while (true) {
        switch (std.posix.errno(terminal.tcsetattr(fd, @intCast(@backingInt(action)), &term))) {
            .SUCCESS => return,
            .INTR => continue,
            .NOTTY => return error.NotATerminal,
            .IO => return error.ProcessOrphaned,
            else => |err| return std.posix.unexpectedErrno(err),
        }
    }
}

pub const Tm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};

pub extern "c" fn time(timer: ?*std.c.time_t) std.c.time_t;
pub extern "c" fn localtime_r(timer: *const std.c.time_t, result: *Tm) ?*Tm;
pub extern "c" fn wcwidth(codepoint: std.c.wchar_t) c_int;

test "libc terminal attributes fit their buffer and round-trip through a PTY" {
    const pty = struct {
        extern "c" fn openpty(master: *c_int, slave: *c_int, name: ?[*]u8, term: ?*const Termios, size: ?*const std.posix.winsize) c_int;
    };
    var master: c_int = undefined;
    var slave: c_int = undefined;
    if (pty.openpty(&master, &slave, null, null, null) != 0)
        return std.posix.unexpectedErrno(std.posix.errno(-1));
    defer _ = std.c.close(master);
    defer _ = std.c.close(slave);

    var guarded: extern struct { term: Termios, sentinel: [32]u8 } = .{
        .term = std.mem.zeroes(Termios),
        .sentinel = @splat(0xa5),
    };
    try std.testing.expectEqual(@as(c_int, 0), terminal.tcgetattr(slave, &guarded.term));
    for (guarded.sentinel) |byte| try std.testing.expectEqual(@as(u8, 0xa5), byte);

    const original = try getTermios(slave);
    var raw = original;
    raw.lflag.ECHO = false;
    raw.lflag.ICANON = false;
    raw.cc[@backingInt(std.posix.V.MIN)] = 1;
    raw.cc[@backingInt(std.posix.V.TIME)] = 0;
    try setTermios(slave, .NOW, raw);
    const result = try getTermios(slave);
    try std.testing.expect(!result.lflag.ECHO and !result.lflag.ICANON);
    try std.testing.expectEqual(@as(u8, 1), result.cc[@backingInt(std.posix.V.MIN)]);
    try std.testing.expectEqual(@as(u8, 0), result.cc[@backingInt(std.posix.V.TIME)]);
    try std.testing.expectEqual(original.ispeed, result.ispeed);
    try std.testing.expectEqual(original.ospeed, result.ospeed);
    try setTermios(slave, .NOW, original);
    const restored = try getTermios(slave);
    try std.testing.expectEqual(original.lflag, restored.lflag);
}
