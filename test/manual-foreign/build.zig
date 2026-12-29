// The manual setup with host coverage and an optional foreign test with
// fuzz instrumentation but without the host coverage runtime.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const coverage = b.option(bool, "coverage", "Enable zig-cov") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "zig-cov-rt path") orelse null;
    const cross = b.option(bool, "cross", "Build the foreign test") orelse true;
    const host = b.graph.host.result;
    // Use ELF for fuzz instrumentation and a different CPU so Zig skips the
    // foreign run on either Linux architecture.
    const foreign_query: std.Target.Query = if (host.os.tag == .linux)
        .{ .cpu_arch = if (host.cpu.arch == .x86_64) .aarch64 else .x86_64, .os_tag = .linux, .abi = .musl }
    else
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl };

    const test_step = b.step("test", "Run tests");
    for ([_]std.Build.ResolvedTarget{ b.graph.host, b.resolveTargetQuery(foreign_query) }, [_]bool{ false, true }) |target, foreign| {
        if (foreign and !cross) continue;
        const t = b.addTest(.{
            .name = if (foreign) "foreign-fuzz" else "test",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = .Debug,
            }),
        });
        if (coverage or foreign) {
            t.use_llvm = true;
            t.root_module.fuzz = true;
        }
        if (coverage and !foreign) {
            t.root_module.link_libc = true;
            if (rt_path) |p| t.root_module.addObjectFile(.{ .cwd_relative = p });
        }
        const run = b.addRunArtifact(t);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}
