// No zig-cov setup; what the wrapper must get right without being told: a
// test binary run by path under a cleared environment, a step of another kind
// that checks its own, and the same tests built in Debug and ReleaseSmall.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run tests");

    for ([_]std.builtin.OptimizeMode{ .Debug, .ReleaseSmall }) |optimize| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/modes.zig"),
                .target = b.graph.host,
                .optimize = optimize,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    const by_path = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/by_path.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const run = b.addSystemCommand(&.{ "/bin/sh", "-c", "exec \"$0\"" });
    run.addFileArg(by_path.getEmittedBin());
    run.clearEnvironment();
    test_step.dependOn(&run.step);

    const untouched = b.addSystemCommand(&.{ "/bin/sh", "-c", "test -z \"${ZIG_COV_DIR+x}${ZIG_COV_LOCK+x}\"" });
    untouched.clearEnvironment();
    test_step.dependOn(&untouched.step);
}
