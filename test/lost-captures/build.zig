// No zig-cov setup; three ways a test binary's coverage can go missing: a run
// step with an environment of its own, a binary without debug info, and a
// capture that cannot be written.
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

    const unwritable = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/unwritable.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(unwritable).step);
}
