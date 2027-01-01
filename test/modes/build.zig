// A test binary of two modules, each with its own optimize mode.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const coverage = b.option(bool, "coverage", "Enable zig-cov instrumentation") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "Absolute path to zig-cov-rt.o");
    const lib = b.createModule(.{
        .root_source_file = b.path("src/lib.zig"),
        .target = target,
        .optimize = b.option(std.builtin.OptimizeMode, "lib-optimize", "Mode of lib.zig") orelse .debug,
        .fuzz = coverage,
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = b.standardOptimizeOption(.{}),
            .fuzz = coverage,
            .link_libc = true,
            .imports = &.{.{ .name = "lib", .module = lib }},
        }),
        .use_llvm = true,
    });
    if (rt_path) |p| tests.root_module.addObjectFile(.{ .cwd_relative = p });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
