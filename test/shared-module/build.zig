// Shaped like the `zig init` template, without its fuzz test: the exe's tests
// use the exe's root module, which imports the library module, and that module
// is also the root of the library's tests. The `test` step also builds and runs
// the exe itself, which shares those modules but must not be instrumented.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("shared", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    const exe = b.addExecutable(.{
        .name = "shared",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "shared", .module = mod }},
        }),
    });
    b.installArtifact(exe);

    const mod_tests = b.addTest(.{ .root_module = mod });
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    const run_exe = b.addRunArtifact(exe);
    run_exe.expectExitCode(0);
    test_step.dependOn(&run_exe.step);
}
