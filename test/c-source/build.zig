// C sources in a test's root module and in a module it imports. With fuzz
// instrumentation clang gives C code counters but no address table, which
// Zig's fuzzer runtime rejects at start; zig-cov compiles C without it.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const dep = b.createModule(.{
        .root_source_file = b.path("src/dep.zig"),
        .target = target,
        .link_libc = true,
    });
    dep.addCSourceFile(.{ .file = b.path("src/kind.c") });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{.{ .name = "dep", .module = dep }},
    });
    mod.addCSourceFile(.{ .file = b.path("src/clamp.c") });
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
}
