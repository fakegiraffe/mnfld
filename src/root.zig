//! Manifold's allocation-conscious core.

pub const version = "0.3.0-dev";
pub const build_id = @import("build_info").id;

pub const config = @import("config.zig");
pub const defaults = @import("defaults.zig");
pub const compositor = @import("compositor.zig");
pub const input = @import("input.zig");
pub const model = @import("model.zig");
pub const protocol = @import("protocol.zig");
pub const platform = @import("platform.zig");
pub const render = @import("render.zig");
pub const runtime = @import("runtime.zig");
pub const session_runtime = @import("session_runtime.zig");
pub const terminal = @import("terminal.zig");
pub const theme = @import("theme.zig");

test {
    _ = config;
    _ = defaults;
    _ = compositor;
    _ = input;
    _ = model;
    _ = protocol;
    _ = platform;
    _ = render;
    _ = runtime;
    _ = session_runtime;
    _ = terminal;
    _ = theme;
}
