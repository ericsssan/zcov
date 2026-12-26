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
//! build.zig directly, and uses this script only to configure it once more and
//! list the tests built for another target. Its build function has already
//! seen `-Dcoverage=true` and the runtime path and instrumented what it chose
//! to, so this script changes nothing. On Zig 0.18 a build.zig that calls
//! `b.lazyImport` cannot run under this script at all: std compares the
//! caller's `@This()` with the build script's root, which is now this file.

const std = @import("std");
const project = @import("build.zig");

pub fn build(b: *std.Build) !void {
    const result = project.build(b);
    if (@typeInfo(@TypeOf(result)) == .error_union) try result;

    // Zig 0.18 moved these from `Build` to `Build.Package`.
    const pkg = if (@hasField(std.Build, "package")) b.package else b;
    const options = &pkg.available_options_map;
    var walk: Walk = .{ .rt_path = null };
    if (options.contains("coverage-rt")) {
        // The manual setup. Only what `zig build test` runs, with `test`
        // and the steps named in the build arguments is looked at.
        var named = std.mem.tokenizeScalar(u8, b.graph.environ_map.get("ZIG_COV_STEPS") orelse "", '\n');
        if (pkg.top_level_steps.get("test")) |tls| try instrumentTests(b, &tls.step, &walk);
        while (named.next()) |name| {
            if (pkg.top_level_steps.get(name)) |tls| try instrumentTests(b, &tls.step, &walk);
        }
    } else {
        // Declare the two options ourselves so `zig build` accepts them.
        if (!options.contains("coverage")) _ = b.option(bool, "coverage", "Enable zig-cov instrumentation");
        walk.rt_path = b.option([]const u8, "coverage-rt", "Path to zig-cov-rt.o") orelse return;
        for (pkg.top_level_steps.values()) |tls| try instrumentTests(b, &tls.step, &walk);
    }

    if (walk.foreign.items.len != 0) {
        const h = b.graph.host.result;
        std.debug.print("zig-cov: not measuring {d} test compile(s) built for a target other than this machine's ({t}-{t}-{t}):\n", .{
            walk.foreign.items.len, h.cpu.arch, h.os.tag, h.abi,
        });
        for (walk.foreign.items) |line| std.debug.print("           {s}\n", .{line});
    }
    recordWalk(b, walk.foreign.items);
    // An optimised build removes, merges and moves code, so a line-table row
    // says less about its line. See README, Limitations.
    if (walk.optimised != 0) std.debug.print(
        "zig-cov: note: line figures are approximate for {d} test compile(s) built with optimisation\n",
        .{walk.optimised},
    );
}

/// Tell zig-cov that the tests were looked at, and which were for another
/// target. Without this file it takes it that nothing was checked.
fn recordWalk(b: *std.Build, foreign: []const []const u8) void {
    const dir = b.graph.environ_map.get("ZIG_COV_DIR") orelse return;
    var data: std.ArrayList(u8) = .empty;
    for (foreign) |line| data.print(b.allocator, "{s}\n", .{line}) catch @panic("OOM");
    writeWhole(b, dir, data.items) catch |e| std.debug.print("zig-cov: cannot record the test targets: {t}\n", .{e});
}

/// Written under another name and renamed: a write that fails partway must not
/// leave a short list, which would read as no test for another target.
fn writeWhole(b: *std.Build, dir: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const tmp = b.pathJoin(&.{ dir, "targets.walk.tmp" });
    try cwd.writeFile(b.graph.io, .{ .sub_path = tmp, .data = data });
    try cwd.rename(tmp, cwd, b.pathJoin(&.{ dir, "targets.walk" }), b.graph.io);
}

const Walk = struct {
    /// Null with the manual setup: list what is not measured, change nothing.
    rt_path: ?[]const u8,
    coverage_runner: ?std.Build.LazyPath = null,
    seen: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty,
    /// "name (target)" of each test compile left alone for its target.
    foreign: std.ArrayList([]const u8) = .empty,
    /// Instrumented test compiles with a module that is not a Debug build.
    optimised: usize = 0,
};

fn instrumentTests(b: *std.Build, step: *std.Build.Step, walk: *Walk) !void {
    if ((try walk.seen.getOrPut(b.allocator, step)).found_existing) return;
    try instrument(b, step, walk);
    if (walk.rt_path != null) keepCoverageEnv(b, step);
    for (step.dependencies.items) |dep| try instrumentTests(b, dep, walk);
}

/// A run step with an environment of its own (`clearEnvironment`) would leave
/// its test without the variables the runtime reads, and the .zcov would land
/// in the project directory. Only a step that uses a test binary gets them:
/// another one may depend on having exactly the environment it was given.
fn keepCoverageEnv(b: *std.Build, step: *std.Build.Step) void {
    const run = step.cast(std.Build.Step.Run) orelse return;
    const env = run.environ_map orelse return;
    if (!usesTestBinary(b.allocator, step)) return;
    for ([_][]const u8{ "ZIG_COV_DIR", "ZIG_COV_LOCK" }) |name| {
        if (b.graph.environ_map.get(name)) |value| env.put(name, value) catch @panic("OOM");
    }
}

/// Whether `step` depends on a test compile other than through another run
/// step, as it does when the binary is its program or one of its arguments
/// (`addArtifactArg`, `addFileArg(t.getEmittedBin())`), also by way of a step
/// that copies or installs it.
fn usesTestBinary(gpa: std.mem.Allocator, step: *std.Build.Step) bool {
    var graph: std.array_hash_map.Auto(*std.Build.Step, void) = .empty;
    graph.put(gpa, step, {}) catch @panic("OOM");
    var i: usize = 0;
    while (i < graph.count()) : (i += 1) {
        for (graph.keys()[i].dependencies.items) |dep| {
            if (dep.cast(std.Build.Step.Run) != null) continue;
            if (dep.cast(std.Build.Step.Compile)) |compile| {
                if (compile.kind == .@"test") return true;
                continue;
            }
            graph.put(gpa, dep, {}) catch @panic("OOM");
        }
    }
    return false;
}

fn instrument(b: *std.Build, step: *std.Build.Step, walk: *Walk) !void {
    const compile = step.cast(std.Build.Step.Compile) orelse return;
    if (compile.kind != .@"test") return;

    // zig-cov-rt.o is built for the host, and only binaries that run here
    // produce coverage. A test for another target (a cross-compiled test
    // matrix) is left as it is; it fails to link with the object otherwise.
    // That includes a test for this machine with another C ABI (musl on a
    // glibc system), which could run here: the object is built against the
    // host's libc. Each one skipped is listed, so none goes missing silently.
    const resolved = compile.root_module.resolved_target orelse return;
    const t = resolved.result;
    const host = b.graph.host.result;
    if (t.cpu.arch != host.cpu.arch or t.os.tag != host.os.tag or t.abi != host.abi) {
        // The manual setup may have instrumented it after all.
        if (walk.rt_path == null and compile.root_module.fuzz == true) return;
        const line = try std.fmt.allocPrint(b.allocator, "{s} ({t}-{t}-{t})", .{ compile.name, t.cpu.arch, t.os.tag, t.abi });
        try walk.foreign.append(b.allocator, line);
        return;
    }

    // Any Zig module of the test can be built its own way.
    const optimised = for (importGraph(b.allocator, compile.root_module).keys()) |m| {
        if (m.root_source_file != null and (m.optimize orelse .debug) != .debug) break true;
    } else false;
    const rt_path = walk.rt_path orelse {
        // The manual setup: `fuzz` says the project instrumented this one.
        if (optimised and compile.root_module.fuzz == true) walk.optimised += 1;
        return;
    };
    if (optimised) walk.optimised += 1;

    // A copy of the root module, used by this test alone. The root module is
    // often shared: in the `zig init` template the exe's tests use the exe's
    // root module, which imports the library module that is the root of the
    // library's tests. Changing a shared module would also change the exe,
    // and the runtime object would reach the exe's tests twice (once through
    // their root module, once through the imported one), which fails to link
    // with a duplicate symbol. Modules the root imports are shared, except
    // those in an import cycle with it (see `copyRoot`); they inherit `fuzz`
    // from the root module, so they are instrumented too.
    const root = copyRoot(b, compile.root_module);
    compile.root_module = root;
    // Without debug info nothing in the binary can be reported, and unless the
    // project says otherwise a release build such as ReleaseSmall strips it.
    if (root.strip == null) root.strip = false;

    // Instrumentation is only emitted by the LLVM backend.
    compile.use_llvm = true;
    // Inline 8-bit counters plus the table of block addresses they belong to,
    // which is what the runtime reads.
    root.fuzz = true;
    // The runtime writes its .zcov from a libc atexit handler.
    root.link_libc = true;
    root.addObjectFile(.{ .cwd_relative = rt_path });
    excludeCSources(b, root);

    if (compile.test_runner == null and compile.zig_lib_dir == null) {
        const runner = walk.coverage_runner orelse runner: {
            const path = try makeCoverageRunner(b);
            walk.coverage_runner = path;
            break :runner path;
        };
        compile.test_runner = .{ .path = runner, .mode = .server };
        runner.addStepDependencies(step);
    }
}

/// Retain the selected Zig's test protocol and normal fuzz smoke-test path.
/// The compiler still needs fuzz enabled to emit the inline counters, but
/// coverage runs do not enter the fuzzer or report tests for a fuzz campaign.
fn makeCoverageRunner(b: *std.Build) !std.Build.LazyPath {
    const gpa = b.allocator;
    const env = b.run(&.{ b.graph.zig_exe, "env" });
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const zig = try std.zon.parse.fromSlice(struct { lib_dir: []const u8 }, .{
        .gpa = gpa,
        .arena = gpa,
        .source = try gpa.dupeSentinel(u8, env, 0),
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });
    const path = b.pathJoin(&.{ zig.lib_dir, "compiler", "test_runner.zig" });
    b.dependOnFileContents(.{ .cwd_relative = path });
    const source = try std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, gpa, .limited(128 * 1024));
    const fuzz_guard = "if (builtin.fuzz) {";
    const mark_fuzz_test = "is_fuzz_test = true;";
    if (std.mem.count(u8, source, fuzz_guard) != 2 or std.mem.count(u8, source, mark_fuzz_test) != 1) {
        std.debug.print("zig-cov: unsupported default Zig test runner at {s}\n", .{path});
        return error.UnsupportedTestRunner;
    }
    const smoke_only = try std.mem.replaceOwned(u8, gpa, source, fuzz_guard, "if (false) {");
    const unmarked = try std.mem.replaceOwned(u8, gpa, smoke_only, mark_fuzz_test, "is_fuzz_test = false;");
    // A binary run without the build runner (by path, from another command)
    // is expected not to be built to fuzz; here fuzz only adds the counters.
    const runner = try std.mem.replaceOwned(u8, gpa, unmarked, "if (builtin.fuzz) @panic(", "if (false) @panic(");
    return b.addWriteFiles().add("zig-cov-test-runner.zig", runner);
}

/// Copy `orig` for one test compile, together with every module it imports
/// that imports it back (its import cycle, or itself for a self-import).
/// Copying the root alone would leave the original reachable through that
/// cycle, and one compile cannot hold the same file in two modules. The copies
/// import each other where the originals did, so no original in the cycle is
/// left in this compile's graph. Modules outside the cycle cannot reach it
/// (they would be in it otherwise), so they are shared as they are.
fn copyRoot(b: *std.Build, orig: *std.Build.Module) *std.Build.Module {
    const gpa = b.allocator;

    // Of the modules the root reaches, the ones that lead back to it.
    const reachable = importGraph(gpa, orig);
    var cycle: std.array_hash_map.Auto(*std.Build.Module, *std.Build.Module) = .empty;
    cycle.put(gpa, orig, undefined) catch @panic("OOM");
    var grew = true;
    while (grew) {
        grew = false;
        for (reachable.keys()) |m| {
            if (cycle.contains(m)) continue;
            for (m.import_table.values()) |dep| {
                if (!cycle.contains(dep)) continue;
                cycle.put(gpa, m, undefined) catch @panic("OOM");
                grew = true;
                break;
            }
        }
    }

    for (cycle.keys(), cycle.values()) |m, *copy| {
        const c = gpa.create(std.Build.Module) catch @panic("OOM");
        c.* = m.*;
        c.import_table = m.import_table.clone(gpa) catch @panic("OOM");
        c.link_objects = m.link_objects.clone(gpa) catch @panic("OOM");
        c.cached_graph = .{ .modules = &.{}, .names = &.{} };
        copy.* = c;
    }
    for (cycle.values()) |c| {
        for (c.import_table.values()) |*dep| {
            if (cycle.get(dep.*)) |dep_copy| dep.* = dep_copy;
        }
    }
    return cycle.get(orig).?;
}

/// Compile the C and C++ sources in a test's modules without instrumentation.
/// With `fuzz` on, clang gives C code counters but no table of the addresses
/// they belong to; Zig's fuzzer runtime then panics at start ("pc counters
/// length and pcs length do not match"), and the counters would no longer
/// line up with the table zig-cov reads. Each module that holds C sources has
/// them moved to a module of their own that it imports, with the same C
/// settings and `fuzz = false`. The original module keeps its fuzz setting,
/// preserving instrumentation for its Zig code and any imports that inherit
/// that setting.
fn excludeCSources(b: *std.Build, root: *std.Build.Module) void {
    const gpa = b.allocator;
    for (importGraph(gpa, root).keys()) |m| {
        // A module already set to `fuzz = false` is not instrumented, its C
        // sources included. That covers the C modules made here: modules
        // other than the root are shared, so a later test reaches the same
        // ones, already split.
        if (m.fuzz == false) continue;
        if (hasCSources(m)) splitCSources(gpa, m);
    }
}

/// Move `m`'s C and C++ sources to a new module, uninstrumented, that `m`
/// imports. For a module shared with an executable this changes nothing that
/// matters: the sources are compiled with the same settings and linked into
/// the same binary.
fn splitCSources(gpa: std.mem.Allocator, m: *std.Build.Module) void {
    const c_mod = gpa.create(std.Build.Module) catch @panic("OOM");
    c_mod.* = m.*;
    c_mod.root_source_file = null;
    c_mod.import_table = .empty;
    c_mod.link_objects = .empty;
    c_mod.cached_graph = .{ .modules = &.{}, .names = &.{} };
    c_mod.fuzz = false;
    var kept: std.ArrayList(std.Build.Module.LinkObject) = .empty;
    for (m.link_objects.items) |lo| switch (lo) {
        .c_source_file, .c_source_files => c_mod.link_objects.append(gpa, lo) catch @panic("OOM"),
        else => kept.append(gpa, lo) catch @panic("OOM"),
    };
    m.link_objects = kept;
    m.addImport("zig-cov: C sources", c_mod);
}

fn hasCSources(m: *std.Build.Module) bool {
    for (m.link_objects.items) |lo| switch (lo) {
        .c_source_file, .c_source_files => return true,
        else => {},
    };
    return false;
}

/// `root` and every module it imports, directly or not, `root` first.
fn importGraph(gpa: std.mem.Allocator, root: *std.Build.Module) std.array_hash_map.Auto(*std.Build.Module, void) {
    var graph: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
    graph.put(gpa, root, {}) catch @panic("OOM");
    var i: usize = 0;
    while (i < graph.count()) : (i += 1) {
        for (graph.keys()[i].import_table.values()) |dep| graph.put(gpa, dep, {}) catch @panic("OOM");
    }
    return graph;
}
