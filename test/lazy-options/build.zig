// b.lazyImport here, so this file cannot run under zig-cov's wrapper, and the
// manual setup's options declared in an imported file, so nothing here says it
// has that setup. One test is for a target that cannot run here.
const std = @import("std");
const options = @import("options.zig");

pub fn build(b: *std.Build) void {
    const coverage, const rt_path = options.declare(b);
    if (b.lazyImport(@This(), "helper")) |helper| std.debug.assert(helper.answer == 42);
    const host = b.graph.host.result;
    const foreign_query: std.Target.Query = if (host.os.tag == .linux)
        .{ .cpu_arch = .x86_64, .os_tag = .windows }
    else
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl };

    const test_step = b.step("test", "Run tests");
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
        test_step.dependOn(&run.step);
    }
}
