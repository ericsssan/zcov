// Processes that stop half way through their calls. The second binary has one
// test, which an optimised build inlines into the test runner.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const coverage = b.option(bool, "coverage", "Enable zig-cov instrumentation") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "Absolute path to zig-cov-rt.o");
    const step = b.step("test", "Run tests");
    for ([_][]const u8{ "src/many.zig", "src/one.zig" }) |root| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(root),
                .target = target,
                .optimize = optimize,
                .fuzz = coverage,
                .link_libc = true,
            }),
            .use_llvm = true,
            .test_runner = if (std.mem.eql(u8, root, "src/one.zig")) .{ .path = b.path("src/runner.zig"), .mode = .simple } else null,
        });
        if (rt_path) |p| tests.root_module.addObjectFile(.{ .cwd_relative = p });
        step.dependOn(&b.addRunArtifact(tests).step);
    }
}
