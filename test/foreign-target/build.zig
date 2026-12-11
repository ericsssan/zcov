// No zig-cov setup; the same tests built for the host and for a target that
// cannot run here, as a test matrix would. zig-cov-rt.o is built for the host,
// so only the native tests may be instrumented; the foreign ones must still
// build and are skipped when run.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const host = b.graph.host.result;
    // Another OS, so neither Rosetta nor an emulator can run it.
    const foreign_query: std.Target.Query = if (host.os.tag == .linux)
        .{ .cpu_arch = .x86_64, .os_tag = .windows }
    else
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl };

    const test_step = b.step("test", "Run tests");
    for ([_]std.Build.ResolvedTarget{ b.graph.host, b.resolveTargetQuery(foreign_query) }) |target| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/root.zig"),
                .target = target,
                .optimize = .Debug,
            }),
        });
        const run = b.addRunArtifact(t);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}
