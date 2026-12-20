const std = @import("std");

pub fn build(b: *std.Build) void {
    const coverage = b.option(bool, "coverage", "Enable coverage instrumentation") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "Path to the coverage runtime");
    const target = b.standardTargetOptions(.{});
    const unmeasured = b.createModule(.{
        .root_source_file = b.path("src/unmeasured.zig"),
        .target = target,
        .optimize = .Debug,
        .fuzz = false,
    });
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .imports = &.{.{ .name = "unmeasured", .module = unmeasured }},
            .optimize = .Debug,
            .fuzz = coverage,
            .link_libc = coverage,
        }),
    });
    if (coverage) {
        tests.use_llvm = true;
        tests.root_module.addObjectFile(.{ .cwd_relative = rt_path.? });
    }
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
}
