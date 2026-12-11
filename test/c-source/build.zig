// C sources in a test's root module and in a module it imports, which in turn
// imports a plain Zig module the root also imports. With fuzz instrumentation
// clang gives C code counters but no address table, which Zig's fuzzer
// runtime rejects at start; zig-cov compiles the C without it and must still
// measure every Zig module. The test step also builds and runs an exe that
// imports the C module, which must not be instrumented.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const plain = b.createModule(.{
        .root_source_file = b.path("src/plain.zig"),
        .target = target,
    });
    const dep = b.createModule(.{
        .root_source_file = b.path("src/dep.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{.{ .name = "plain", .module = plain }},
    });
    dep.addCSourceFile(.{ .file = b.path("src/kind.c") });
    const mod = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .link_libc = true,
        .imports = &.{
            .{ .name = "dep", .module = dep },
            .{ .name = "plain", .module = plain },
        },
    });
    mod.addCSourceFile(.{ .file = b.path("src/clamp.c") });
    const exe = b.addExecutable(.{
        .name = "c-source",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .imports = &.{.{ .name = "dep", .module = dep }},
        }),
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);
    const run_exe = b.addRunArtifact(exe);
    run_exe.expectExitCode(0);
    test_step.dependOn(&run_exe.step);
}
