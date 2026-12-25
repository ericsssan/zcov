// The manual setup, with what it can lose without a wrapper: a run step with
// an environment of its own, and a test for another target.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const coverage = b.option(bool, "coverage", "Enable zig-cov") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "zig-cov-rt path") orelse null;
    const host = b.graph.host.result;
    const foreign_query: std.Target.Query = if (host.os.tag == .linux)
        .{ .cpu_arch = .x86_64, .os_tag = .windows }
    else
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl };
    const test_step = b.step("test", "Run tests");

    for ([_][]const u8{ "src/kept.zig", "src/cleared.zig" }, [_]bool{ false, true }) |file, clear| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(file),
                .target = b.graph.host,
                .optimize = .Debug,
            }),
        });
        if (coverage) {
            t.use_llvm = true;
            t.root_module.fuzz = true;
            t.root_module.link_libc = true;
            if (rt_path) |p| t.root_module.addObjectFile(.{ .cwd_relative = p });
        }
        const run = b.addRunArtifact(t);
        if (clear) run.clearEnvironment();
        test_step.dependOn(&run.step);
    }

    const foreign = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/kept.zig"),
            .target = b.resolveTargetQuery(foreign_query),
            .optimize = .Debug,
        }),
    }));
    foreign.skip_foreign_checks = true;
    test_step.dependOn(&foreign.step);
}
