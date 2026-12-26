// The manual setup, with the tests for a target that cannot run here in a step
// of their own, which only runs when the build arguments name it.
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
    const matrix_step = b.step("matrix", "Run the other target's tests");
    for ([_]std.Build.ResolvedTarget{ b.graph.host, b.resolveTargetQuery(foreign_query) }, [_]bool{ coverage, false }) |target, instrument| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = .Debug,
            }),
        });
        if (instrument) {
            t.use_llvm = true;
            t.root_module.fuzz = true;
            t.root_module.link_libc = true;
            if (rt_path) |p| t.root_module.addObjectFile(.{ .cwd_relative = p });
        }
        const run = b.addRunArtifact(t);
        run.skip_foreign_checks = true;
        const step = if (target.query.isNative()) test_step else matrix_step;
        step.dependOn(&run.step);
    }
}
