// No zig-cov setup; two ways a test binary's coverage can go missing: a run
// step with an environment of its own, and a binary without debug info.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Run tests");

    const cleared = b.addRunArtifact(b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cleared.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    }));
    cleared.clearEnvironment();
    test_step.dependOn(&cleared.step);

    const stripped = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/stripped.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .strip = true,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(stripped).step);
}
