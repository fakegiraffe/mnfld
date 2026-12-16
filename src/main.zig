const std = @import("std");
const manifold = @import("manifold");

const usage =
    \\Manifold - a fast, stable, efficient terminal multiplexer
    \\
    \\Usage:
    \\  mnfld [-c|--config PATH] [SESSION]          Attach or create a session (default: main)
    \\  mnfld [-c|--config PATH] new [SESSION]       Create and attach a new session
    \\  mnfld [-c|--config PATH] attach [--force] [SESSION]
    \\  mnfld [-c|--config PATH] forceattach [SESSION]  Alias for attach --force
    \\  mnfld [-c|--config PATH] list                List known sessions
    \\  mnfld config check PATH                        Validate a runtime config file
    \\  mnfld theme check PATH                         Validate a theme file
    \\  mnfld [-c|--config PATH] --help|--version
    \\  mnfld --help
    \\  mnfld --version
    \\
    \\Inside a session:
    \\  Ctrl-b %        Split left/right
    \\  Ctrl-b "        Split top/bottom
    \\  Ctrl-b h/j/k/l  Focus left/down/up/right
    \\  Ctrl-b o        Focus next pane
    \\  Ctrl-b x        Close focused pane
    \\  Ctrl-b z        Zoom/unzoom focused pane
    \\  Ctrl-b c        New tab
    \\  Ctrl-b n        Next tab
    \\  Ctrl-b p        Previous tab
    \\  Ctrl-b w        Close active tab
    \\  Ctrl-b d        Detach
    \\  Ctrl-t h/l      Previous/next tab
    \\  Ctrl-t n        Create new tab
    \\  Ctrl-t 1..8     Select tab directly
    \\  Ctrl-t r        Rename active tab
    \\  Ctrl-t x        Close active tab
    \\  Enter/Escape    Commit/cancel tab preview
    \\  Ctrl-p h/v      Split pane horizontal/vertical
    \\  Ctrl-p r/d      Split pane right/down (aliases)
    \\  Ctrl-p j/k/l    Focus pane down/up/right
    \\  Ctrl-p o        Focus next pane
    \\  Ctrl-p [/]      Swap focused pane left/right
    \\  Ctrl-p x        Close focused pane
    \\  Ctrl-g          Lock/unlock input in the focused pane
    \\  Ctrl-s          Enter/leave scrollback search mode
    \\  /               Edit and submit a search query
    \\  Up/Down         Scroll a line or move between matches
    \\  PageUp/PageDown Scroll a viewport page in search mode
    \\  j/k             Scroll down/up one line in search mode
    \\  u/d             Scroll up/down one page in search mode
    \\  n/N             Next/previous search match
    \\  Alt-n           Split pane on the balanced axis
    \\  Alt-h/j/k/l     Focus pane left/down/up/right
    \\  Mouse wheel     Scroll focused pane contents
    \\  Left-drag text  Highlight and copy pane text to the clipboard
    \\
;

pub fn main(init: std.process.Init) !void {
    manifold.terminal.width.initLocale();
    const allocator = init.arena.allocator();
    const args = try init.minimal.args.toSlice(allocator);
    var stdout_buffer: [1024]u8 = undefined;
    var stdout_file: std.Io.File.Writer = .init(.stdout(), init.io, &stdout_buffer);
    const out = &stdout_file.interface;

    var config_path: ?[]const u8 = null;
    var index: usize = 1;
    while (index < args.len) {
        if (std.mem.eql(u8, args[index], "-c") or std.mem.eql(u8, args[index], "--config")) {
            if (index + 1 >= args.len) {
                try out.writeAll(usage);
                try out.flush();
                std.process.exit(1);
            }
            config_path = args[index + 1];
            index += 2;
            continue;
        }
        break;
    }

    if (index < args.len and std.mem.eql(u8, args[index], "--version")) {
        try out.print("mnfld {s}\n", .{manifold.version});
        if (manifold.build_id.len != 0)
            try out.print("build {s}\n", .{manifold.build_id});
        try out.flush();
        return;
    }
    if (index < args.len and std.mem.eql(u8, args[index], "--help")) {
        try out.writeAll(usage);
        try out.flush();
        return;
    }

    const command = args[index..];

    if (command.len > 0 and std.mem.eql(u8, command[0], "list")) {
        if (command.len != 1) {
            try out.writeAll(usage);
            try out.flush();
            std.process.exit(1);
        }
        const paths = try manifold.session_runtime.makePaths(allocator, init.environ_map, "main");
        manifold.session_runtime.list(init.io, paths, out) catch |err| {
            try printError(init, err);
            std.process.exit(1);
        };
        try out.flush();
        return;
    }

    if (command.len > 0 and std.mem.eql(u8, command[0], "theme")) {
        if (command.len != 3 or !std.mem.eql(u8, command[1], "check")) {
            try out.writeAll(usage);
            try out.flush();
            std.process.exit(1);
        }
        _ = manifold.theme.loadFile(command[2]) catch |err| {
            try printError(init, err);
            std.process.exit(1);
        };
        try out.writeAll("theme ok\n");
        try out.flush();
        return;
    }

    if (command.len > 0 and std.mem.eql(u8, command[0], "config")) {
        if (command.len != 3 or !std.mem.eql(u8, command[1], "check")) {
            try out.writeAll(usage);
            try out.flush();
            std.process.exit(1);
        }
        _ = manifold.config.loadFile(command[2]) catch |err| {
            try printError(init, err);
            std.process.exit(1);
        };
        try out.writeAll("config ok\n");
        try out.flush();
        return;
    }

    var mode: manifold.session_runtime.OpenMode = .attach_or_create;
    var session_name: []const u8 = "main";
    if (command.len > 0) {
        if (std.mem.eql(u8, command[0], "new")) {
            mode = .create;
            if (command.len > 2) {
                try out.writeAll(usage);
                try out.flush();
                std.process.exit(1);
            }
            if (command.len == 2) session_name = command[1];
        } else if (std.mem.eql(u8, command[0], "attach")) {
            mode = .attach;
            if (command.len > 3) {
                try out.writeAll(usage);
                try out.flush();
                std.process.exit(1);
            }
            if (command.len == 2) {
                if (std.mem.eql(u8, command[1], "--force"))
                    mode = .force_attach
                else
                    session_name = command[1];
            } else if (command.len == 3) {
                if (std.mem.eql(u8, command[1], "--force")) {
                    mode = .force_attach;
                    session_name = command[2];
                } else if (std.mem.eql(u8, command[2], "--force")) {
                    mode = .force_attach;
                    session_name = command[1];
                } else {
                    try out.writeAll(usage);
                    try out.flush();
                    std.process.exit(1);
                }
            }
        } else if (std.mem.eql(u8, command[0], "forceattach")) {
            mode = .force_attach;
            if (command.len > 2) {
                try out.writeAll(usage);
                try out.flush();
                std.process.exit(1);
            }
            if (command.len == 2) session_name = command[1];
        } else if (command.len == 1) {
            session_name = command[0];
        } else {
            try out.writeAll(usage);
            try out.flush();
            std.process.exit(1);
        }
    }

    const shell_value = init.environ_map.get("SHELL") orelse "/bin/sh";
    const shell = try allocator.dupeSentinel(u8, shell_value, 0);
    const configured = if (config_path) |path|
        manifold.config.loadFile(path) catch |err| {
            try printError(init, err);
            std.process.exit(1);
        }
    else
        manifold.config.load(allocator, init.environ_map) catch |err| {
            try printError(init, err);
            std.process.exit(1);
        };
    const configured_theme = manifold.theme.load(allocator, init.environ_map) catch |err| {
        try printError(init, err);
        std.process.exit(1);
    };

    var child_environment = try init.environ_map.clone(allocator);
    try child_environment.put("TERM", configured.terminal());
    try child_environment.put("COLORTERM", configured.colorterm());
    try child_environment.put("MNFLD", "1");
    const environment_block = try child_environment.createPosixBlock(allocator, .{});

    const exit_code = manifold.session_runtime.open(
        allocator,
        init.io,
        init.environ_map,
        shell,
        environment_block.slice.ptr,
        session_name,
        mode,
        &configured_theme,
        &configured,
    ) catch |err| {
        try printError(init, err);
        std.process.exit(1);
    };
    std.process.exit(exit_code);
}

fn printError(init: std.process.Init, err: anyerror) !void {
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_file: std.Io.File.Writer = .init(.stderr(), init.io, &stderr_buffer);
    const message: ?[]const u8 = switch (err) {
        error.SessionBusy => "session already has an attached client; detach it with Ctrl-b d before attaching elsewhere",
        error.SessionAttachRefused => "session refused the attach, likely because it is still attached elsewhere; detach the other client with Ctrl-b d and retry",
        error.ForceAttachUnsupported => "the running session predates forced attachment; detach it once or recreate it with the current mnfld binary",
        error.SessionTakenOver => "session attachment was taken over by another client",
        error.SessionDisconnected => "session connection closed unexpectedly while attaching",
        error.NoSession => "session not found on this host (use `mnfld list` to see available sessions)",
        error.SessionExists => "session already exists (use `mnfld attach NAME` to connect)",
        else => null,
    };
    if (message) |description|
        try stderr_file.interface.print("mnfld: {s}\n", .{description})
    else
        try stderr_file.interface.print("mnfld: {s}\n", .{@errorName(err)});
    try stderr_file.interface.flush();
}
