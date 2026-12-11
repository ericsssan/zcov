// A project with the optional setup whose build.zig uses b.lazyImport. That
// call only compiles when this file is the build script `zig build` runs, so
// zig-cov must run it directly rather than through its wrapper.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const coverage = b.option(bool, "coverage", "Enable zig-cov") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "zig-cov-rt path") orelse null;

    const opts = b.addOptions();
    if (b.lazyImport(@This(), "helper")) |helper| opts.addOption(i32, "answer", helper.answer);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = b.standardTargetOptions(.{}),
            .optimize = .Debug,
        }),
    });
    tests.root_module.addOptions("config", opts);
    if (coverage) {
        tests.use_llvm = true;
        tests.root_module.fuzz = true;
        tests.root_module.link_libc = true;
        if (rt_path) |p| tests.root_module.addObjectFile(.{ .cwd_relative = p });
    }
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
}
