// Sources that do not come from the checkout as they are: a module generated
// into the cache, which the tests in src/ and lib/ import, a test root in the
// cache's tmp directory and, with -Dupdate-source, a file the build writes back
// into the source tree. A temp root is compiled anew by every build, so only the
// test in src/ is run then, for the test run to be cached.
const std = @import("std");

pub fn build(b: *std.Build) void {
    const coverage = b.option(bool, "coverage", "Enable zig-cov instrumentation") orelse false;
    const rt_path = b.option([]const u8, "coverage-rt", "Absolute path to zig-cov-rt.o") orelse null;
    const update_source = b.option(bool, "update-source", "Write src/written.zig") orelse false;
    const target = b.standardTargetOptions(.{});

    const generate = b.addSystemCommand(&.{"cp"});
    generate.addFileArg(b.path("src/gen.in"));
    const generated = generate.addOutputFileArg("gen.zig");

    const root = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .Debug });
    root.addAnonymousImport("gen", .{ .root_source_file = generated });

    const other = b.createModule(.{ .root_source_file = b.path("lib/other.zig"), .target = target, .optimize = .Debug });
    other.addAnonymousImport("gen", .{ .root_source_file = generated });

    const temp = b.addTempFiles().add("temp_test.zig",
        \\fn three() u32 {
        \\    return 3;
        \\}
        \\test "three" {
        \\    _ = three();
        \\}
        \\
    );
    const temp_root = b.createModule(.{ .root_source_file = temp, .target = target, .optimize = .Debug });

    const test_step = b.step("test", "Run tests");
    // In turn: they share libFuzzer's files in the cache's tmp directory.
    var previous: ?*std.Build.Step = null;
    const modules = [_]*std.Build.Module{ root, other, temp_root };
    for (modules[0..if (update_source) 1 else modules.len]) |module| {
        const tests = b.addTest(.{ .root_module = module });
        if (coverage) {
            tests.use_llvm = true;
            module.fuzz = true;
            module.link_libc = true;
            if (rt_path) |p| module.addObjectFile(.{ .cwd_relative = p });
        }
        if (update_source) {
            const write = b.addUpdateSourceFiles();
            write.addBytesToSource("pub fn four() u32 {\n    return 4;\n}\n", "src/written.zig");
            tests.step.dependOn(&write.step);
        }
        if (previous) |step| tests.step.dependOn(step);
        previous = &b.addRunArtifact(tests).step;
        test_step.dependOn(previous.?);
    }
}
