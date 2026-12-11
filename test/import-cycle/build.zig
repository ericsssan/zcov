// Import shapes where a test's root module is reached again through its own
// imports: a module that imports itself, and two modules that import each
// other, each the root of a test. A third test's root imports one of the
// cyclic modules, so two instrumented tests share it.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});

    const self_mod = b.createModule(.{ .root_source_file = b.path("src/self.zig"), .target = target });
    self_mod.addImport("self", self_mod);

    const lib = b.createModule(.{ .root_source_file = b.path("src/lib.zig"), .target = target });
    const helper = b.createModule(.{ .root_source_file = b.path("src/helper.zig"), .target = target });
    lib.addImport("helper", helper);
    helper.addImport("lib", lib);

    const app = b.createModule(.{
        .root_source_file = b.path("src/app.zig"),
        .target = target,
        .imports = &.{.{ .name = "lib", .module = lib }},
    });

    const test_step = b.step("test", "Run tests");
    for ([_]*std.Build.Module{ self_mod, lib, helper, app }) |m| {
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
    }
}
