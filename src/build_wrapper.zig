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
//! A project that already has the manual setup keeps it. zig-cov runs such a
//! build.zig directly, without this script; if it gets here anyway (the option
//! is declared in a way zig-cov's text search misses), its build function has
//! already seen `-Dcoverage=true` and the runtime path and instrumented what it
//! chose to, so this script changes nothing. A build.zig that calls
//! `b.lazyImport` cannot run under this script at all: std compares the
//! caller's `@This()` with the build script's root, which is now this file.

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
    instrument(b, step, rt_path);
    for (step.dependencies.items) |dep| try instrumentTests(b, dep, seen, rt_path);
}

fn instrument(b: *std.Build, step: *std.Build.Step, rt_path: []const u8) void {
    const compile = step.cast(std.Build.Step.Compile) orelse return;
    if (compile.kind != .@"test") return;

    // zig-cov-rt.o is built for the host, and only binaries that run here
    // produce coverage. A test for another target (a cross-compiled test
    // matrix) is left as it is; it fails to link with the object otherwise.
    const resolved = compile.root_module.resolved_target orelse return;
    const t = resolved.result;
    const host = b.graph.host.result;
    if (t.cpu.arch != host.cpu.arch or t.os.tag != host.os.tag or t.abi != host.abi) return;

    // A copy of the root module, used by this test alone. The root module is
    // often shared: in the `zig init` template the exe's tests use the exe's
    // root module, which imports the library module that is the root of the
    // library's tests. Changing a shared module would also change the exe,
    // and the runtime object would reach the exe's tests twice (once through
    // their root module, once through the imported one), which fails to link
    // with a duplicate symbol. Modules the root imports are left alone; they
    // inherit `fuzz` from the root module, so they are instrumented too.
    const root = b.allocator.create(std.Build.Module) catch @panic("OOM");
    root.* = compile.root_module.*;
    root.import_table = compile.root_module.import_table.clone(b.allocator) catch @panic("OOM");
    root.link_objects = compile.root_module.link_objects.clone(b.allocator) catch @panic("OOM");
    root.cached_graph = .{ .modules = &.{}, .names = &.{} };
    compile.root_module = root;

    // Instrumentation is only emitted by the LLVM backend.
    compile.use_llvm = true;
    // Inline 8-bit counters plus the table of block addresses they belong to,
    // which is what the runtime reads.
    root.fuzz = true;
    // The runtime writes its .zcov from a libc atexit handler.
    root.link_libc = true;
    root.addObjectFile(.{ .cwd_relative = rt_path });
}
