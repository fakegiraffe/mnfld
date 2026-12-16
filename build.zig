const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const strip = b.option(bool, "strip", "Strip debug symbols (safe builds retain them by default)") orelse
        (optimize == .fast or optimize == .small);
    const build_info = b.addOptions();
    build_info.addOption([]const u8, "id", b.option([]const u8, "build-id", "Source identifier shown by --version") orelse "");

    const config_defaults = b.createModule(.{
        .root_source_file = b.path("config/defaults.zig"),
        .target = target,
        .optimize = optimize,
    });
    const manifold = b.addModule("manifold", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .single_threaded = true,
        .strip = strip,
    });
    manifold.addImport("config_defaults", config_defaults);
    manifold.addOptions("build_info", build_info);

    const exe = b.addExecutable(.{
        .name = "mnfld",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .single_threaded = true,
            .strip = strip,
            .imports = &.{
                .{ .name = "manifold", .module = manifold },
            },
        }),
    });
    b.installArtifact(exe);
    b.installFile("man/mnfld.1", "share/man/man1/mnfld.1");

    const check_step = b.step("check", "Compile the executable and tests without linking or running");
    const check_exe = b.addObject(.{ .name = "mnfld-check", .root_module = exe.root_module });
    check_step.dependOn(&check_exe.step);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run Manifold");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{ .root_module = manifold });
    const check_tests = b.addTest(.{ .root_module = manifold, .emit_object = true });
    check_step.dependOn(&check_tests.step);
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run Manifold tests");
    test_step.dependOn(&run_tests.step);
}
