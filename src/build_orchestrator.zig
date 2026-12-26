//! Build orchestrator: compiles the runtime library and invokes `zig build test`
//! with coverage instrumentation enabled.
//!
//! Workflow:
//!  1. Locate the `zig` executable.
//!  2. Determine the output directory for .zcov files (temp dir per run).
//!  3. Write a wrapper build script into the project (see build_wrapper.zig) and
//!     invoke `zig build --build-file <wrapper> test -Dcoverage=true
//!     -Dcoverage-rt=<path>`. The wrapper runs the project's build.zig and
//!     instruments its test steps, so the project needs no setup of its own.
//!  4. Collect .zcov files from the output directory, whether or not the tests
//!     passed. Failing and crashing tests still leave coverage behind (a test
//!     process killed for a timeout does not, but the rest of the run does),
//!     and the caller reports it before passing the failure on.
//!  5. Return paths to the collected data files and how the build ended.

const std = @import("std");
const builtin = @import("builtin");
const zcov_format = @import("runtime/zcov_format.zig");
const gaps = @import("gaps.zig");

/// The file the wrapper records its look at the test targets in.
const walk_file = "targets.walk";

pub const OrchestratorError = error{
    ZigNotFound,
    BuildFailed,
    TempDirFailed,
    WrapperFailed,
    NoCoverageFiles,
    RuntimeNotFound,
} || std.mem.Allocator.Error || std.process.SpawnError || std.process.RunError ||
    std.Io.File.OpenError || std.Io.Dir.OpenError;

pub const RunResult = struct {
    /// Absolute path to the directory containing .zcov files.
    zcov_dir: []u8,
    /// Exit code for zig-cov to finish with on behalf of `zig build test`:
    /// 0 when the build and every test passed, otherwise the build's own exit
    /// code (1 if it was killed by a signal).
    test_exit_code: u8,
    /// Paths to all .zcov files collected (may be empty if no tests ran).
    zcov_files: [][]u8,
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn deinit(self: *RunResult) void {
        removeTmpDir(self.io, self.zcov_dir);
        // After the removal, so a signal until then still removes the dir.
        disarmCleanup();
        self.allocator.free(self.zcov_dir);
        for (self.zcov_files) |f| self.allocator.free(f);
        self.allocator.free(self.zcov_files);
        self.* = undefined;
    }
};

pub const Options = struct {
    /// Directory containing the user's build.zig.
    project_dir: []const u8,
    /// Additional args to pass to `zig build test` (e.g. "--", "-v").
    extra_args: []const []const u8 = &.{},
    /// Allocator for subprocess output.
    allocator: std.mem.Allocator,
    /// Io instance.
    io: std.Io,
    /// Parent process environment (to inherit + add ZIG_COV_DIR).
    parent_environ: *const std.process.Environ.Map,
    /// Takes what the run is missing or could not check.
    gaps: *gaps.List,
};

/// Run `zig build test` with coverage instrumentation.
/// Returns collected .zcov file paths. Caller owns the result.
pub fn run(opts: Options) OrchestratorError!RunResult {
    const allocator = opts.allocator;
    const io = opts.io;

    // Create a temporary directory for .zcov output.
    var tmp_dir_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const zcov_dir = try makeTmpDir(io, opts.parent_environ, &tmp_dir_buf);
    // Declared first so it runs last: the handlers stay armed until the dir
    // is gone. On success RunResult.deinit removes the dir and disarms.
    errdefer disarmCleanup();
    errdefer removeTmpDir(io, zcov_dir);
    // A signal from here on removes the dir (#8). Without it, zig-cov runs as
    // before and only an interrupted run leaves the dir behind.
    armCleanup(io, zcov_dir, opts.parent_environ) catch |e| std.debug.print(
        "zig-cov: cannot prepare to remove {s} if zig-cov is interrupted ({t})\n",
        .{ zcov_dir, e },
    );

    // Find the zig executable.
    const zig_path = findZig(allocator, io) catch return error.ZigNotFound;
    defer allocator.free(zig_path);

    // Build the runtime library path (next to ourselves).
    var self_path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const self_exe_len = std.process.executablePath(io, &self_path_buf) catch return error.ZigNotFound;
    const self_path = self_path_buf[0..self_exe_len];
    const self_dir = std.fs.path.dirname(self_path) orelse ".";

    const rt_path = try findRuntime(allocator, io, self_dir);
    defer allocator.free(rt_path);

    // Build argv.
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);

    const cov_rt_arg = try std.fmt.allocPrint(allocator, "-Dcoverage-rt={s}", .{rt_path});
    defer allocator.free(cov_rt_arg);

    // The wrapper build script, removed again once the build is over, or by a
    // signal handler if zig-cov is interrupted (Ctrl-C, a cancelled CI job).
    // null when the project's own build.zig is run as before instead: when it
    // has the manual setup, uses b.lazyImport, or the directory is read-only.
    var wrapper_name_buf: [64]u8 = undefined;
    var manual_setup = false;
    const wrapper_name = try setUpWrapper(allocator, io, opts.project_dir, &wrapper_name_buf, &manual_setup);
    // Declared before the removal so it runs after it: the handler stays armed
    // until the file is gone.
    defer if (wrapper_name != null) clearCleanupWrapper();
    defer if (wrapper_name) |name| removeWrapper(io, opts.project_dir, name);

    try argv.appendSlice(allocator, &.{ zig_path, "build" });
    // With the manual setup the wrapper only lists what is not measured.
    if (wrapper_name) |name| if (!manual_setup) try argv.appendSlice(allocator, &.{ "--build-file", name });
    try argv.appendSlice(allocator, &.{ "test", "-Dcoverage=true", cov_rt_arg });

    // A --cache-dir of the user's would replace the run's own cache (below), and
    // a test run cached there is skipped, leaving no coverage.
    const proj_cache = try std.fs.path.join(allocator, &.{ zcov_dir, "cache" });
    defer allocator.free(proj_cache);
    try appendWithCacheDir(allocator, &argv, opts.extra_args, proj_cache);

    // Build child environment: copy parent + add ZIG_COV_DIR.
    var child_env = try buildChildEnv(allocator, opts.parent_environ, zcov_dir);
    defer child_env.deinit();

    // Force the project's `zig build test` to actually recompile AND re-run the
    // instrumented binary by giving it a throwaway local cache. Zig caches the
    // test *run*; with a warm cache it is skipped and no coverage-<pid>.zcov is
    // written (ZIG_COV_DIR is not part of Zig's cache key), so a second
    // `zig-cov test` would otherwise report "no .zcov files found". Fresh per
    // invocation under our temp dir. ZIG_GLOBAL_CACHE_DIR is left inherited so
    // the std library and dependencies stay cached.
    try child_env.put("ZIG_LOCAL_CACHE_DIR", proj_cache);

    // Instrumented test processes take turns on this lock (see `serialize` in
    // src/runtime/sancov.zig): two starting together race in Zig's fuzzer
    // setup. The lock lives for one process, so a failing test does not stop
    // the others from running, as ordering the build steps would.
    const lock_path = try std.fs.path.join(allocator, &.{ zcov_dir, "lock" });
    defer allocator.free(lock_path);
    try child_env.put("ZIG_COV_LOCK", lock_path);

    // Steps the user names besides `test`, for the wrapper to look at with it.
    const named_steps = try namedSteps(allocator, opts.extra_args);
    defer allocator.free(named_steps);
    try child_env.put("ZIG_COV_STEPS", named_steps);

    // A test process without ZIG_COV_DIR (a run step that clears the
    // environment) writes its .zcov into its working directory.
    var captures_before = try projectCaptures(allocator, io, opts.project_dir);
    defer if (captures_before) |*names| freeNames(allocator, names);

    // Run the build.
    // Print the command as text. ({any} on [][]const u8 renders each argument as
    // a list of byte values, which is unreadable.)
    std.debug.print("zig-cov: running:", .{});
    for (argv.items) |a| std.debug.print(" {s}", .{a});
    std.debug.print("\n", .{});
    const result = std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = opts.project_dir },
        .environ_map = &child_env,
    }) catch |e| return e;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.stderr.len > 0) {
        std.debug.print("{s}", .{result.stderr});
    }
    if (result.stdout.len > 0) {
        std.debug.print("{s}", .{result.stdout});
    }

    // A failing test is not a reason to throw coverage away: the processes
    // that ran (including one that panicked, see the runtime's SIGABRT
    // handler) have written their .zcov files. Collect them either way and let
    // the caller report first and pass the failure on afterwards.
    const test_exit_code = exitCodeOf(result.term);

    var listed = true;
    if (manual_setup) if (wrapper_name) |name| {
        // A cache of its own: in the run's, 0.17 reuses the configuration of
        // the direct build and never runs the wrapper.
        const list_cache = try std.fs.path.join(allocator, &.{ zcov_dir, "list-cache" });
        defer allocator.free(list_cache);
        listed = try listForeignTests(allocator, io, opts, &child_env, zig_path, name, cov_rt_arg, list_cache);
    };
    try recordTargets(allocator, io, zcov_dir, listed, opts.gaps);

    var captures_after = try projectCaptures(allocator, io, opts.project_dir);
    defer if (captures_after) |*names| freeNames(allocator, names);
    const unwritten = try countUnwritten(io, zcov_dir);
    if (unwritten != 0) std.debug.print(
        "zig-cov: warning: {d} test process(es) could not write their coverage; it is not in the report\n",
        .{unwritten},
    );
    for (0..unwritten) |_| try opts.gaps.add(.unwritten_capture, "a test process could not write its coverage", .{});
    if (captures_before != null and captures_after != null) {
        for (captures_after.?.keys()) |name| {
            if (captures_before.?.contains(name)) continue;
            try opts.gaps.add(.stray_capture, "{s}", .{name});
            std.debug.print(
                "zig-cov: warning: a test process wrote coverage outside zig-cov's directory, to {s} in the\n" ++
                    "         project; it is not in the report (does a run step clear the environment?)\n",
                .{name},
            );
        }
    } else {
        std.debug.print(
            "zig-cov: warning: cannot list {s}, so coverage written there would go unnoticed\n",
            .{opts.project_dir},
        );
        try opts.gaps.add(.strays_unchecked, "cannot list {s}", .{opts.project_dir});
    }

    // Collect .zcov files.
    const zcov_files = try collectZcovFiles(allocator, io, zcov_dir);
    errdefer {
        for (zcov_files) |f| allocator.free(f);
        allocator.free(zcov_files);
    }

    const zcov_dir_owned = try allocator.dupe(u8, zcov_dir);
    return RunResult{
        .zcov_dir = zcov_dir_owned,
        .test_exit_code = test_exit_code,
        .zcov_files = zcov_files,
        .allocator = allocator,
        .io = io,
    };
}

/// How many processes the runtime marked as unable to write their capture.
fn countUnwritten(io: std.Io, zcov_dir: []const u8) OrchestratorError!usize {
    var dir = try std.Io.Dir.openDirAbsolute(io, zcov_dir, .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    // An error here must not read as "none lost".
    while (it.next(io) catch return error.TempDirFailed) |entry| {
        if (std.mem.endsWith(u8, entry.name, zcov_format.lost_suffix)) count += 1;
    }
    return count;
}

const Names = std.array_hash_map.String(void);

/// Append the user's arguments for `zig build`, with `--cache-dir` after them so
/// that it wins over one of theirs, and before any "--", past which `zig build`
/// does not read.
fn appendWithCacheDir(
    allocator: std.mem.Allocator,
    argv: *std.ArrayList([]const u8),
    args: []const []const u8,
    cache_dir: []const u8,
) error{OutOfMemory}!void {
    const end = for (args, 0..) |arg, i| {
        if (std.mem.eql(u8, arg, "--")) break i;
    } else args.len;
    try argv.appendSlice(allocator, args[0..end]);
    try argv.appendSlice(allocator, &.{ "--cache-dir", cache_dir });
    try argv.appendSlice(allocator, args[end..]);
}

test appendWithCacheDir {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(std.testing.allocator);
    try appendWithCacheDir(std.testing.allocator, &argv, &.{ "--cache-dir", "theirs", "--", "-v" }, "ours");
    const expected = [_][]const u8{ "--cache-dir", "theirs", "--cache-dir", "ours", "--", "-v" };
    try std.testing.expectEqual(expected.len, argv.items.len);
    for (expected, argv.items) |want, got| try std.testing.expectEqualStrings(want, got);
}

/// The options of `zig build` (0.17.1 and 0.18) that take the next argument as
/// their value.
const options_with_value = std.StaticStringMap(void).initComptime(.{
    .{"-p"},               .{"--prefix"},             .{"--prefix-lib-dir"},
    .{"--prefix-exe-dir"}, .{"--prefix-include-dir"}, .{"--build-file"},
    .{"--cache-dir"},      .{"--pkg-dir"},            .{"--system"},
    .{"--fork"},           .{"--search-prefix"},      .{"--sysroot"},
    .{"--libc"},           .{"--libc-runtimes"},      .{"--glibc-runtimes"},
    .{"--color"},          .{"--error-style"},        .{"--multiline-errors"},
    .{"--summary"},        .{"--maxrss"},             .{"--test-timeout"},
    .{"--debounce"},       .{"--error-limit"},        .{"--debug-log"},
    .{"--debug-target"},
});

/// The arguments for `zig build` that name a step, one per line: those before
/// any "--" that are neither options nor the value of one.
fn namedSteps(allocator: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var value = false;
    for (args) |arg| {
        if (value) {
            value = false;
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) break;
        if (arg.len == 0) continue;
        if (arg[0] == '-') {
            value = options_with_value.has(arg);
            continue;
        }
        try out.print(allocator, "{s}\n", .{arg});
    }
    return out.toOwnedSlice(allocator);
}

test namedSteps {
    const got = try namedSteps(std.testing.allocator, &.{ "-j4", "matrix", "--summary", "all", "--prefix=out", "-p", "dir", "check", "--", "after" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("matrix\ncheck\n", got);
}

/// Add the tests built for another target to `list`, or that they were not
/// looked for: the wrapper did not run, or the listing through it failed.
fn recordTargets(
    allocator: std.mem.Allocator,
    io: std.Io,
    zcov_dir: []const u8,
    listed: bool,
    list: *gaps.List,
) OrchestratorError!void {
    const path = try std.fs.path.join(allocator, &.{ zcov_dir, walk_file });
    defer allocator.free(path);
    const found: ?[]u8 = if (listed) std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch null else null;
    const data = found orelse {
        std.debug.print("zig-cov: could not check build.zig for tests built for another target\n", .{});
        return list.add(.targets_unchecked, "tests built for another target were not looked for", .{});
    };
    defer allocator.free(data);
    var lines = std.mem.tokenizeScalar(u8, data, '\n');
    while (lines.next()) |line| try list.add(.foreign_target, "{s}", .{line});
}

/// The names of the .zcov files in the project directory, or null if it cannot
/// be listed.
fn projectCaptures(allocator: std.mem.Allocator, io: std.Io, project_dir: []const u8) OrchestratorError!?Names {
    var names: Names = .empty;
    errdefer freeNames(allocator, &names);
    var dir = std.Io.Dir.cwd().openDir(io, project_dir, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch {
        freeNames(allocator, &names);
        return null;
    }) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "coverage-") or !std.mem.endsWith(u8, entry.name, ".zcov")) continue;
        const name = try allocator.dupe(u8, entry.name);
        errdefer allocator.free(name);
        try names.put(allocator, name, {});
    }
    return names;
}

fn freeNames(allocator: std.mem.Allocator, names: *Names) void {
    for (names.keys()) |name| allocator.free(name);
    names.deinit(allocator);
}

/// Configure the project once more, through the wrapper, to say which tests of
/// the manual setup are built for another target. `--list-steps` builds and
/// runs nothing, so the run itself stays on the project's own build.zig.
fn listForeignTests(
    allocator: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    child_env: *const std.process.Environ.Map,
    zig_path: []const u8,
    wrapper_name: []const u8,
    cov_rt_arg: []const u8,
    cache_dir: []const u8,
) OrchestratorError!bool {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.appendSlice(allocator, &.{ zig_path, "build", "--build-file", wrapper_name, "--list-steps", "-Dcoverage=true", cov_rt_arg });
    try appendWithCacheDir(allocator, &argv, opts.extra_args, cache_dir);
    const result = try std.process.run(allocator, io, .{
        .argv = argv.items,
        .cwd = .{ .path = opts.project_dir },
        .environ_map = child_env,
    });
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);
    if (exitCodeOf(result.term) != 0) return false;
    std.debug.print("{s}{s}", .{ foreignList(result.stderr), optimisedNote(result.stderr) });
    return true;
}

/// The wrapper's line about optimised builds within `output`, or empty.
fn optimisedNote(output: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, output, "zig-cov: note: line figures are approximate") orelse return "";
    const end = std.mem.indexOfScalarPos(u8, output, start, '\n') orelse return output[start..];
    return output[start .. end + 1];
}

/// The wrapper's list of tests for another target within `output`: its heading
/// and the indented lines under it. Empty when there is none.
fn foreignList(output: []const u8) []const u8 {
    const start = std.mem.indexOf(u8, output, "zig-cov: not measuring ") orelse return "";
    var end = start;
    var lines = std.mem.splitScalar(u8, output[start..], '\n');
    while (lines.next()) |line| {
        if (end != start and !std.mem.startsWith(u8, line, "           ")) break;
        end = @min(output.len, end + line.len + 1);
    }
    return output[start..end];
}

test optimisedNote {
    const note = "zig-cov: note: line figures are approximate for 1 test compile(s) built with optimisation\n";
    try std.testing.expectEqualStrings(note, optimisedNote("noise\n" ++ note ++ "Steps:\n"));
    try std.testing.expectEqualStrings("", optimisedNote("Steps:\n"));
}

test foreignList {
    const list = "zig-cov: not measuring 1 test compile(s):\n           test (x86_64-windows-gnu)\n";
    try std.testing.expectEqualStrings(list, foreignList("noise\n" ++ list ++ "Steps:\n"));
    try std.testing.expectEqualStrings(list, foreignList(list));
    try std.testing.expectEqualStrings("", foreignList("Steps:\n"));
}

/// The exit code that stands for how `zig build test` ended: its own exit
/// code, or 128+n when signal n killed it (the shell convention). Stopped or
/// unknown endings are zig-cov's own error, 125.
pub fn exitCodeOf(term: std.process.Child.Term) u8 {
    return switch (term) {
        .exited => |code| code,
        .signal => |sig| 128 +| @as(u8, @truncate(@backingInt(sig))),
        .stopped, .unknown => 125,
    };
}

test "exitCodeOf passes exit codes through and maps a signal to 128+n" {
    try std.testing.expectEqual(@as(u8, 0), exitCodeOf(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(u8, 3), exitCodeOf(.{ .exited = 3 }));
    try std.testing.expectEqual(@as(u8, 128 + 9), exitCodeOf(.{ .signal = .KILL }));
    try std.testing.expectEqual(@as(u8, 128 + 15), exitCodeOf(.{ .signal = .TERM }));
    try std.testing.expectEqual(@as(u8, 125), exitCodeOf(.{ .stopped = .STOP }));
    try std.testing.expectEqual(@as(u8, 125), exitCodeOf(.{ .unknown = 0 }));
}

/// Locate zig-cov-rt.o, the runtime object linked into instrumented binaries.
///
/// Two layouts are supported: side by side with the executable (how the README
/// tells you to install it), and the standard prefix layout that `zig build`
/// produces, where the binary lands in `bin/` and the object in `lib/`.
/// Returning a clear error beats passing a non-existent path to `zig build`,
/// which fails later with a confusing message about the option value.
fn findRuntime(
    allocator: std.mem.Allocator,
    io: std.Io,
    self_dir: []const u8,
) OrchestratorError![]u8 {
    const candidates = [_][]const []const u8{
        &.{ self_dir, "zig-cov-rt.o" },
        &.{ self_dir, "..", "lib", "zig-cov-rt.o" },
    };
    for (candidates) |parts| {
        const path = try std.fs.path.join(allocator, parts);
        if (std.Io.Dir.cwd().access(io, path, .{})) |_| return path else |_| allocator.free(path);
    }
    std.debug.print(
        "zig-cov: cannot find zig-cov-rt.o next to the executable ({s}) or in ../lib/.\n" ++
            "         Keep zig-cov and zig-cov-rt.o together, or install with `zig build`.\n",
        .{self_dir},
    );
    return error.RuntimeNotFound;
}

/// The build script `zig-cov test` runs in place of the project's build.zig.
const wrapper_source = @embedFile("build_wrapper.zig");

/// Decide whether to run the project through the wrapper and, if so, write it
/// next to the project's build.zig under a name of its own
/// (`.zig-cov-build-<random>.zig`), so two runs on one project do not remove
/// each other's file. The interrupt handler is armed before the file exists,
/// so no signal can leave it behind. Returns the file name, relative to
/// `project_dir`, or null when the project's build.zig is to be run directly:
///
///  * it mentions `coverage-rt` as a string literal, which signals manual setup
///    (the wrapper is still written, and `manual_setup` set, to list what that
///    setup cannot measure);
///  * it calls `b.lazyImport`, which only compiles when the project's own
///    build.zig is the build script `zig build` runs;
///  * the wrapper cannot be written (a read-only checkout, a full disk).
fn setUpWrapper(
    allocator: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    buf: []u8,
    manual_setup: *bool,
) OrchestratorError!?[]const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, project_dir, .{}) catch |e| {
        std.debug.print("zig-cov: cannot open the project directory {s}: {t}\n", .{ project_dir, e });
        return error.WrapperFailed;
    };
    defer dir.close(io);
    // The wrapper imports build.zig; without one the build would fail with a
    // compile error about the wrapper, which says nothing useful.
    const build_zig = dir.readFileAllocOptions(io, "build.zig", allocator, .limited(16 << 20), .of(u8), 0) catch |e| switch (e) {
        error.FileNotFound => {
            std.debug.print("zig-cov: no build.zig in {s} (use --project=<dir>)\n", .{project_dir});
            return error.WrapperFailed;
        },
        error.StreamTooLong => {
            std.debug.print(
                "zig-cov: {s}/build.zig is over 16 MiB, too large to check; running it directly,\n" ++
                    "         which only works if it declares the coverage options (README, Setup)\n",
                .{project_dir},
            );
            return null;
        },
        else => {
            std.debug.print("zig-cov: cannot read {s}/build.zig: {t}\n", .{ project_dir, e });
            return error.WrapperFailed;
        },
    };
    defer allocator.free(build_zig);
    switch (scanBuildZig(build_zig)) {
        .wrap => {},
        .manual_setup => {
            std.debug.print(
                "zig-cov: build.zig mentions coverage-rt; running it directly. This requires\n" ++
                    "         manual coverage setup in build.zig (README, Setup).\n",
                .{},
            );
            manual_setup.* = true;
        },
        .lazy_import => {
            std.debug.print(
                "zig-cov: build.zig uses b.lazyImport, which cannot run under zig-cov's wrapper build\n" ++
                    "         script; running build.zig directly, which needs the optional setup (README, Setup)\n",
                .{},
            );
            return null;
        },
    }

    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    const name = std.fmt.bufPrint(buf, ".zig-cov-build-{s}.zig", .{&hex}) catch return error.WrapperFailed;
    setCleanupWrapper(allocator, project_dir, name) catch |e| {
        std.debug.print(
            "zig-cov: cannot prepare to remove {s} if zig-cov is interrupted ({t}); running the\n" ++
                "         project's build.zig directly, which only works if it declares the coverage options\n",
            .{ name, e },
        );
        return null;
    };
    dir.writeFile(io, .{ .sub_path = name, .data = wrapper_source, .flags = .{ .exclusive = true } }) catch |e| {
        clearCleanupWrapper();
        // A partial file from a failed write (a full disk) is ours to remove;
        // one that already existed is not.
        if (e != error.PathAlreadyExists) dir.deleteFile(io, name) catch {};
        std.debug.print(
            "zig-cov: cannot write {s} in {s} ({t}); running the project's build.zig directly,\n" ++
                "         which only works if it declares the coverage options (README, Setup)\n",
            .{ name, project_dir, e },
        );
        return null;
    };
    return name;
}

const BuildZigKind = enum { wrap, manual_setup, lazy_import };

/// Decide how to run a project's build.zig from its tokens, so that comments
/// and spacing do not matter: `"coverage-rt"` as a string literal signals the
/// optional setup (README, Setup), and a call to `lazyImport` cannot
/// run under the wrapper (see build_wrapper.zig).
fn scanBuildZig(source: [:0]const u8) BuildZigKind {
    var tokenizer: std.zig.Tokenizer = .init(source);
    var lazy_import = false;
    var prev_lazy_import = false;
    while (true) {
        const token = tokenizer.next();
        const text = source[token.loc.start..token.loc.end];
        switch (token.tag) {
            .eof => break,
            .string_literal => if (std.mem.eql(u8, text, "\"coverage-rt\"")) return .manual_setup,
            .l_paren => if (prev_lazy_import) {
                lazy_import = true;
            },
            else => {},
        }
        prev_lazy_import = token.tag == .identifier and std.mem.eql(u8, text, "lazyImport");
    }
    return if (lazy_import) .lazy_import else .wrap;
}

test scanBuildZig {
    try std.testing.expectEqual(BuildZigKind.wrap, scanBuildZig("pub fn build(b: *B) void {}"));
    try std.testing.expectEqual(BuildZigKind.manual_setup, scanBuildZig(
        \\const rt = b.option([]const u8, "coverage-rt", "") orelse null;
        \\if (b.lazyImport(@This(), "dep")) |d| _ = d;
    ));
    // Mentioned only in comments: the wrapper still runs.
    try std.testing.expectEqual(BuildZigKind.wrap, scanBuildZig(
        \\// zig-cov's "coverage-rt" option is not needed any more
        \\/// b.lazyImport(@This(), "dep") was removed
    ));
    try std.testing.expectEqual(BuildZigKind.lazy_import, scanBuildZig("_ = b.lazyImport (@This(), \"dep\");"));
    try std.testing.expectEqual(BuildZigKind.lazy_import, scanBuildZig("_ = b.lazyImport\n    // why\n    (@This(), \"dep\");"));
    try std.testing.expectEqual(BuildZigKind.wrap, scanBuildZig("const lazyImport = 1; _ = .{lazyImport};"));
}

// Cleaning up when zig-cov is interrupted. A defer does not run when SIGINT,
// SIGTERM or SIGHUP kills the process, so without this a Ctrl-C or a cancelled
// CI job leaves .zig-cov-build-<hex>.zig in the user's project (#6) and the
// private zig-cov-<hex> temp dir, Zig cache included, in $TMPDIR (#8).
//
// Everything the handler needs is prepared beforehand in static memory: an
// open descriptor of the project dir and the wrapper's name, the path of rm
// (looked up in $PATH when arming; NixOS has no /bin/rm), and the argv of
// `rm -rf -- <temp dir>`. The handler then only calls unlinkat, fork, execve,
// _exit, waitpid, sigaction and raise, and saves and restores errno. All are
// async-signal-safe except glibc's fork(), which runs atfork handlers and
// takes locks that can deadlock (and hang Ctrl-C); on Linux the handler makes
// the fork system call itself instead. The cleanup signals are blocked while
// the handler runs, so a second one does not interrupt it. The temp dir
// holds a whole Zig cache tree, which no fixed-depth unlinkat walk can be
// trusted to empty, so a forked rm removes it. The handler then restores the
// disposition it replaced and re-raises the signal, so the exit status is
// still the one the signal gives (130, 143). A signal that was ignored when
// zig-cov started (nohup, `trap '' HUP`) is left ignored: the caller asked for
// the run to survive it.
var cleanup_dir_fd: std.c.fd_t = -1;
var cleanup_name: [64:0]u8 = @splat(0);
var cleanup_tmp_path: [std.Io.Dir.max_path_bytes:0]u8 = @splat(0);
/// Whether cleanup_tmp_path names a dir for the handler to remove.
var cleanup_tmp_set: bool = false;
var cleanup_rm_path: [std.Io.Dir.max_path_bytes:0]u8 = @splat(0);
var cleanup_rm_argv: [5:null]?[*:0]const u8 = .{ "rm", "-rf", "--", &cleanup_tmp_path, null };
const cleanup_rm_envp: [0:null]?[*:0]const u8 = .{};
const cleanup_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };
/// The disposition each signal had before arming, and whether we replaced it.
var cleanup_prev: [cleanup_signals.len]std.posix.Sigaction = undefined;
var cleanup_installed: [cleanup_signals.len]bool = @splat(false);

/// Record `tmp_path` for the handler and install it for each cleanup signal
/// not ignored on entry.
fn armCleanup(io: std.Io, tmp_path: []const u8, environ: *const std.process.Environ.Map) error{NameTooLong}!void {
    if (tmp_path.len >= cleanup_tmp_path.len) return error.NameTooLong;
    findRm(io, environ.get("PATH") orelse "", &cleanup_rm_path);
    @memcpy(cleanup_tmp_path[0..tmp_path.len], tmp_path);
    cleanup_tmp_path[tmp_path.len] = 0;
    cleanup_tmp_set = true;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onCleanupSignal },
        .mask = blk: {
            var m = std.posix.sigemptyset();
            for (cleanup_signals) |sig| std.posix.sigaddset(&m, sig);
            break :blk m;
        },
        .flags = 0,
    };
    for (cleanup_signals, 0..) |sig, i| {
        if (cleanup_installed[i]) continue;
        std.posix.sigaction(sig, null, &cleanup_prev[i]);
        if (cleanup_prev[i].handler.handler == std.posix.SIG.IGN) continue;
        std.posix.sigaction(sig, &act, null);
        cleanup_installed[i] = true;
    }
}

/// Write the first executable regular file named `rm` in `path_env` into `out`.
/// Fall back to /bin/rm, or /usr/bin/rm if only that one passes the checks.
fn findRm(io: std.Io, path_env: []const u8, out: *[std.Io.Dir.max_path_bytes:0]u8) void {
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (!std.fs.path.isAbsolute(dir)) continue;
        if (tryRm(io, out, dir)) return;
    }
    if (tryRm(io, out, "/bin")) return;
    if (tryRm(io, out, "/usr/bin")) return;
    @memcpy(out[0 .. "/bin/rm".len + 1], "/bin/rm\x00");
}

fn tryRm(io: std.Io, out: *[std.Io.Dir.max_path_bytes:0]u8, dir: []const u8) bool {
    const p = std.fmt.bufPrint(out[0 .. out.len - 1], "{s}/rm", .{std.mem.trimEnd(u8, dir, "/")}) catch return false;
    out[p.len] = 0;
    const stat = std.Io.Dir.cwd().statFile(io, p, .{}) catch return false;
    return stat.kind == .file and std.c.access(out, std.c.X_OK) == 0;
}

test findRm {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "directory/rm");
    try tmp.dir.createDirPath(io, "non-executable");
    try tmp.dir.writeFile(io, .{ .sub_path = "non-executable/rm", .data = "" });
    try tmp.dir.createDirPath(io, "bin");
    const executable = try tmp.dir.createFile(io, "bin/rm", .{});
    defer executable.close(io);
    try executable.setPermissions(io, .fromMode(0o755));

    const base = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(base);
    const path = try std.fmt.allocPrint(allocator, "relative:{s}/directory:{s}/non-executable:{s}/bin/", .{ base, base, base });
    defer allocator.free(path);
    const expected = try std.fs.path.join(allocator, &.{ base, "bin", "rm" });
    defer allocator.free(expected);

    var out: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    findRm(io, path, &out);
    try std.testing.expectEqualStrings(expected, std.mem.sliceTo(&out, 0));
}

/// Restore the dispositions armCleanup replaced and forget the temp dir.
fn disarmCleanup() void {
    for (cleanup_signals, 0..) |sig, i| {
        if (!cleanup_installed[i]) continue;
        std.posix.sigaction(sig, &cleanup_prev[i], null);
        cleanup_installed[i] = false;
    }
    cleanup_tmp_set = false;
    clearCleanupWrapper();
}

/// Have the handler also remove `name` in `project_dir`. Needs armCleanup.
fn setCleanupWrapper(allocator: std.mem.Allocator, project_dir: []const u8, name: []const u8) error{ NameTooLong, OutOfMemory, CannotOpenDirectory, NotArmed }!void {
    if (!cleanup_tmp_set) return error.NotArmed;
    if (name.len >= cleanup_name.len) return error.NameTooLong;
    const dir_z = try allocator.dupeSentinel(u8, project_dir, 0);
    defer allocator.free(dir_z);
    const fd = std.c.open(dir_z, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true });
    if (fd < 0) return error.CannotOpenDirectory;
    @memcpy(cleanup_name[0..name.len], name);
    cleanup_name[name.len] = 0;
    cleanup_dir_fd = fd;
}

fn clearCleanupWrapper() void {
    // Clear it before closing, so a signal arriving in between does not use a
    // closed (or reused) descriptor.
    const fd = cleanup_dir_fd;
    cleanup_dir_fd = -1;
    if (fd >= 0) _ = std.c.close(fd);
}

fn onCleanupSignal(sig: std.posix.SIG) callconv(.c) void {
    const saved_errno = std.c._errno().*;
    defer std.c._errno().* = saved_errno;
    if (cleanup_dir_fd >= 0) _ = std.c.unlinkat(cleanup_dir_fd, &cleanup_name, 0);
    if (cleanup_tmp_set) removeTmpDirInHandler();
    for (cleanup_signals, 0..) |s, i| {
        if (s == sig) std.posix.sigaction(sig, &cleanup_prev[i], null);
    }
    _ = std.c.raise(sig);
}

/// `rm -rf -- <temp dir>` in a forked child, waited for. Async-signal-safe.
fn removeTmpDirInHandler() void {
    const pid = forkInHandler();
    if (pid < 0) return;
    if (pid == 0) {
        _ = std.c.execve(&cleanup_rm_path, &cleanup_rm_argv, &cleanup_rm_envp);
        std.c._exit(127);
    }
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0 and std.c._errno().* == @backingInt(std.c.E.INTR)) {}
}

/// fork() that is safe in a signal handler: the raw system call on Linux,
/// which skips glibc's atfork handlers and locks; libc's fork elsewhere.
fn forkInHandler() std.c.pid_t {
    if (builtin.os.tag == .linux) {
        const rc = std.os.linux.fork();
        return switch (std.os.linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            else => -1,
        };
    }
    return std.c.fork();
}

test "a cleanup signal removes the temp dir and the wrapper, then kills with that signal" {
    const io = std.testing.io;
    const path = if (std.c.getenv("PATH")) |value| std.mem.span(value) else "";
    var rm_path: [std.Io.Dir.max_path_bytes:0]u8 = undefined;
    findRm(io, path, &rm_path);
    // findRm supplies /bin/rm even when no executable was found.
    const rm_stat = std.Io.Dir.cwd().statFile(io, std.mem.sliceTo(&rm_path, 0), .{}) catch return error.SkipZigTest;
    if (rm_stat.kind != .file or std.c.access(&rm_path, std.c.X_OK) != 0) return error.SkipZigTest;

    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", path);

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A nested tree like the Zig cache the temp dir holds.
    try tmp.dir.createDirPath(io, "zig-cov-x/cache/o/abc");
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-cov-x/cache/o/abc/f", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "zig-cov-x/coverage-1.zcov", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".zig-cov-build-t.zig", .data = "x" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const zdir = try std.fs.path.join(std.testing.allocator, &.{ base, "zig-cov-x" });
    defer std.testing.allocator.free(zdir);

    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) {
        armCleanup(io, zdir, &env) catch std.c._exit(2);
        setCleanupWrapper(std.heap.c_allocator, base, ".zig-cov-build-t.zig") catch std.c._exit(3);
        _ = std.c.raise(.TERM);
        std.c._exit(4); // not reached: the re-raised SIGTERM kills the child
    }
    var status: c_int = 0;
    while (true) {
        const rc = std.c.waitpid(pid, &status, 0);
        if (rc == pid) break;
        try std.testing.expect(rc < 0 and std.c._errno().* == @backingInt(std.c.E.INTR));
    }
    const term = std.Io.Threaded.statusToTerm(@bitCast(status));
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .TERM }, term);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "zig-cov-x", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, ".zig-cov-build-t.zig", .{}));
}

fn removeWrapper(io: std.Io, project_dir: []const u8, name: []const u8) void {
    var dir = std.Io.Dir.cwd().openDir(io, project_dir, .{}) catch return;
    defer dir.close(io);
    dir.deleteFile(io, name) catch {};
}

/// Create a fresh, private directory for this run: `<tmp>/zig-cov-<random>`,
/// mode 0700, in $TMPDIR (when it is an absolute path) or /tmp.
///
/// The name is random and an existing directory is never reused, like
/// mkdtemp(3). A predictable name such as zig-cov-<pid> would let another
/// user create it first and then read or plant the .zcov files in it.
fn makeTmpDir(io: std.Io, environ: *const std.process.Environ.Map, buf: []u8) OrchestratorError![]const u8 {
    const base = tmpBase(environ);
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const name = std.fmt.bytesToHex(raw, .lower);
        const path = std.fmt.bufPrint(buf, "{s}/zig-cov-{s}", .{ base, &name }) catch return error.TempDirFailed;
        std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => {
                std.debug.print("zig-cov: cannot create a temp dir in {s}: {t}\n", .{ base, e });
                return error.TempDirFailed;
            },
        };
        return path;
    }
    std.debug.print("zig-cov: cannot create a temp dir in {s}: every name tried exists\n", .{base});
    return error.TempDirFailed;
}

/// $TMPDIR without trailing slashes when it is an absolute path, else /tmp.
fn tmpBase(environ: *const std.process.Environ.Map) []const u8 {
    const dir = environ.get("TMPDIR") orelse return "/tmp";
    const trimmed = std.mem.trimEnd(u8, dir, "/");
    if (trimmed.len == 0 or !std.fs.path.isAbsolute(trimmed)) return "/tmp";
    return trimmed;
}

fn removeTmpDir(io: std.Io, path: []const u8) void {
    std.Io.Dir.deleteTree(.cwd(), io, path) catch {};
}

fn findZig(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    // Try the PATH first.
    const result = std.process.run(allocator, io, .{
        .argv = &.{ "which", "zig" },
        .stdout_limit = std.Io.Limit.limited(1024),
    }) catch return error.ZigNotFound;
    defer allocator.free(result.stdout);
    defer allocator.free(result.stderr);

    if (result.term == .exited and result.term.exited == 0) {
        const path = std.mem.trim(u8, result.stdout, "\n\r ");
        return allocator.dupe(u8, path);
    }
    return error.ZigNotFound;
}

fn buildChildEnv(
    allocator: std.mem.Allocator,
    parent: *const std.process.Environ.Map,
    zcov_dir: []const u8,
) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(allocator);
    errdefer env.deinit();

    // Copy all entries from the parent environment.
    var it = parent.iterator();
    while (it.next()) |entry| {
        try env.put(entry.key_ptr.*, entry.value_ptr.*);
    }

    // Override with our coverage directory.
    try env.put("ZIG_COV_DIR", zcov_dir);
    return env;
}

fn collectZcovFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
) OrchestratorError![][]u8 {
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |f| allocator.free(f);
        files.deinit(allocator);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zcov")) continue;
        const full_path = try std.fs.path.join(allocator, &.{ dir_path, entry.name });
        try files.append(allocator, full_path);
    }

    return files.toOwnedSlice(allocator);
}
