//! Build script that `zig-cov test` runs in place of the project's build.zig,
//! so a project does not have to add anything to its build.zig to be measured.
//!
//! This file is not compiled as part of zig-cov. The orchestrator embeds it,
//! writes it next to the project's build.zig under a temporary name, and runs
//! `zig build --build-file <that name> test -Dcoverage=true -Dcoverage-rt=<path>`.
//! It has to sit in the project directory: `zig build` takes the directory of
//! the build file as the build root, and a file can only import files under its
//! own directory.
//!
//! It runs the project's own build function unchanged, then walks every step the
//! project declared and instruments each test compile step it finds, with the
//! same settings the README's manual setup uses.
//!
//! A project that already has the manual setup keeps it: when the project
//! declares the `coverage-rt` option, its build function has already seen
//! `-Dcoverage=true` and the runtime path and instrumented what it chose to, so
//! this script changes nothing.

const std = @import("std");
const project = @import("build.zig");

pub fn build(b: *std.Build) !void {
    const result = project.build(b);
    if (@typeInfo(@TypeOf(result)) == .error_union) try result;

    const options = &b.package.available_options_map;
    if (options.contains("coverage-rt")) return;

    // Declare the two options ourselves so `zig build` accepts them.
    if (!options.contains("coverage")) _ = b.option(bool, "coverage", "Enable zig-cov instrumentation");
    const rt_path = b.option([]const u8, "coverage-rt", "Path to zig-cov-rt.o") orelse return;

    var seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (b.package.top_level_steps.values()) |tls| try instrumentTests(b, &tls.step, &seen, rt_path);
}

fn instrumentTests(
    b: *std.Build,
    step: *std.Build.Step,
    seen: *std.AutoHashMapUnmanaged(*std.Build.Step, void),
    rt_path: []const u8,
) !void {
    if ((try seen.getOrPut(b.allocator, step)).found_existing) return;
    instrument(step, rt_path);
    for (step.dependencies.items) |dep| try instrumentTests(b, dep, seen, rt_path);
}

fn instrument(step: *std.Build.Step, rt_path: []const u8) void {
    if (step.cast(std.Build.Step.Compile)) |compile| {
        if (compile.kind == .@"test") {
            // Instrumentation is only emitted by the LLVM backend.
            compile.use_llvm = true;
            // Inline 8-bit counters plus the table of block addresses they
            // belong to, which is what the runtime reads.
            compile.root_module.fuzz = true;
            // The runtime writes its .zcov from a libc atexit handler.
            compile.root_module.link_libc = true;
            compile.root_module.addObjectFile(.{ .cwd_relative = rt_path });
        }
    }
}
