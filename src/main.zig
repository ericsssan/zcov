//! zig-cov: Zig code coverage tool.
//!
//! Usage:
//!   zig-cov test [options] [-- zig-build-args...]
//!   zig-cov report [options] <zcov-file>...
//!   zig-cov --help
//!
//! Options:
//!   --format=summary|lcov|html|html-pages|json|cobertura|github
//!                             Output format (default: summary)
//!   --output=<path>           Output file path (default: stdout for summary,
//!                             coverage.html for html, coverage/ for html-pages)
//!   --fail-under=<pct>        Exit 1 if line coverage is below this %, or,
//!                             above 0, if the run is not known to be complete
//!                             (every format)
//!   --color=on|off|auto       Terminal color (default: auto)
//!   --project=<dir>           Project directory containing build.zig
//!                             (default: current directory)
//!   --include=<substr>        Only report files matching (repeatable;
//!                             overrides the default filter: under the project
//!                             directory, but not in its zig-pkg/)
//!   --exclude=<substr>        Drop files matching (repeatable)
//!   --exclude-tests           Leave lines inside `test` blocks out
//!   --status-file=<path>      Write whether the run was complete, and what it
//!                             is missing, as JSON (a path that does not exist)
//!
//! Exit codes (see the README):
//!   0      success
//!   1      line coverage below --fail-under, or --fail-under above 0 on a run
//!          not known to be complete
//!   n      `zig build test` failed with exit code n (passed through)
//!   128+n  `zig build test` was killed by signal n
//!   125    zig-cov itself failed: bad arguments, I/O or internal error

const std = @import("std");
const builtin = @import("builtin");

const zcov_format = @import("runtime/zcov_format.zig");
const coverage = @import("coverage.zig");
const resolver = @import("dwarf/resolver.zig");
const lcov_report = @import("report/lcov.zig");
const summary_report = @import("report/summary.zig");
const html_report = @import("report/html.zig");
const json_report = @import("report/json.zig");
const cobertura_report = @import("report/cobertura.zig");
const github_report = @import("report/github.zig");
const orchestrator = @import("build_orchestrator.zig");
const stale = @import("stale.zig");
const Sources = @import("sources.zig").Sources;
const test_blocks = @import("test_blocks.zig");
const gaps = @import("gaps.zig");
/// Line coverage fell short of --fail-under.
pub const exit_below_threshold: u8 = 1;
/// zig-cov's own failure (bad arguments, I/O, internal error). 125 because a
/// test failure passes `zig build test`'s own code through, which is 1 for a
/// failed test; 125 is what `timeout` and `git bisect run` use for the same.
pub const exit_error: u8 = 125;

/// A --fail-under percentage: a finite number in 0..100, or null.
fn parseFailUnder(val: []const u8) ?f64 {
    const v = std.fmt.parseFloat(f64, val) catch return null;
    if (!std.math.isFinite(v) or v < 0 or v > 100) return null;
    return v;
}

test "parseFailUnder accepts 0..100 and rejects everything else" {
    try std.testing.expectEqual(@as(?f64, 0), parseFailUnder("0"));
    try std.testing.expectEqual(@as(?f64, 85.5), parseFailUnder("85.5"));
    try std.testing.expectEqual(@as(?f64, 100), parseFailUnder("100"));
    for ([_][]const u8{ "nan", "NaN", "inf", "-inf", "-1", "100.1", "1e3", "", "abc" }) |bad| {
        try std.testing.expectEqual(@as(?f64, null), parseFailUnder(bad));
    }
}

pub fn main(init: std.process.Init) void {
    run(init) catch |err| {
        std.debug.print("zig-cov: error: {t}\n", .{err});
        std.process.exit(exit_error);
    };
}

fn run(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    // Collect args into a slice.
    var args_list: std.ArrayList([]const u8) = .empty;
    defer args_list.deinit(gpa);
    var args_iter = init.minimal.args.iterate();
    while (args_iter.next()) |arg| {
        try args_list.append(gpa, arg);
    }
    const args = args_list.items;

    if (args.len < 2) {
        printUsage();
        return;
    }

    const cmd = args[1];
    if (std.mem.eql(u8, cmd, "--help") or std.mem.eql(u8, cmd, "-h")) {
        printUsage();
        return;
    }

    if (std.mem.eql(u8, cmd, "test")) {
        try cmdTest(gpa, io, init.environ_map, args[2..]);
    } else if (std.mem.eql(u8, cmd, "report")) {
        try cmdReport(gpa, io, args[2..]);
    } else {
        std.debug.print("zig-cov: unknown command '{s}'\n", .{cmd});
        printUsage();
        std.process.exit(exit_error);
    }
}

fn printUsage() void {
    const text =
        \\zig-cov - Zig code coverage tool
        \\
        \\Usage:
        \\  zig-cov test [options] [-- zig-build-args...]
        \\  zig-cov report [options] <file.zcov>...
        \\
        \\Commands:
        \\  test     Build with coverage, run tests, generate report
        \\  report   Generate report from existing .zcov file(s)
        \\
        \\Options:
        \\  --format=summary|lcov|html|html-pages|json|cobertura|github
        \\                            Output format (default: summary;
        \\                            github = Actions inline annotations)
        \\  --output=<path>           Output file (html defaults to coverage.html;
        \\                            html-pages needs a new directory, default coverage;
        \\                            others go to stdout unless set)
        \\  --fail-under=<pct>        Exit 1 if line coverage is below this %, or,
        \\                            above 0, if the run is not known to be complete
        \\                            (not counting that `report` cannot know it
        \\                            was given every capture)
        \\  --color=on|off|auto       Terminal color (default: auto)
        \\  --project=<dir>           Project directory (default: .)
        \\  --include=<substr>        Only report files matching (repeatable;
        \\                            overrides the default project-dir filter)
        \\  --exclude=<substr>        Drop files matching (repeatable)
        \\  --exclude-tests           Leave lines inside `test` blocks out
        \\  --status-file=<path>      Write what the run is missing as JSON
        \\                            (the path must not exist yet)
        \\  --max-annotations=<n>     Cap for --format=github (default 10, 0 = all)
        \\
        \\By default only files under --project are reported (the Zig std library
        \\and out-of-tree files are hidden), except the dependencies Zig fetched
        \\into its zig-pkg/. Pass --include=<substr> to override.
        \\
        \\Setup: none. `zig-cov test` runs your build.zig through a wrapper that
        \\instruments every test compile step reachable from your build steps.
        \\A build.zig that declares the `coverage-rt` option keeps its own setup
        \\(see the README).
        \\
    ;
    std.debug.print("{s}", .{text});
}

// ---------------------------------------------------------------------------
// Parsed options
// ---------------------------------------------------------------------------

const Format = enum { summary, lcov, html, html_pages, json, cobertura, github };

const Opts = struct {
    format: Format = .summary,
    output: ?[]const u8 = null,
    fail_under: f64 = 0,
    color: bool = true,
    project: []const u8 = ".",
    /// Substrings; if any given, only files matching one are reported (replaces
    /// the default filter, see PathFilter).
    include: std.ArrayList([]const u8) = .empty,
    /// Substrings; files matching any are dropped (applied after include).
    exclude: std.ArrayList([]const u8) = .empty,
    /// Leave lines inside `test` blocks out of the report.
    exclude_tests: bool = false,
    /// Where to write what the run is missing.
    status_file: ?[]const u8 = null,
    /// Cap on annotations emitted by --format=github (0 = unlimited).
    max_annotations: usize = 10,
    /// Arguments before `--` that are not zig-cov options, and all after it.
    extra_args: std.ArrayList([]const u8) = .empty,
    /// First argument before `--` that looks like an option but is not one of
    /// zig-cov's. `test` passes it to `zig build`; `report` rejects it.
    unknown_option: ?[]const u8 = null,

    fn deinit(self: *Opts, gpa: std.mem.Allocator) void {
        self.include.deinit(gpa);
        self.exclude.deinit(gpa);
        self.extra_args.deinit(gpa);
    }
};

/// Decides which source files appear in the report.
const PathFilter = struct {
    /// Absolute path of the project directory. When no `include` is given, only
    /// files under this prefix are kept (drops the Zig std library, global
    /// cache, and other out-of-tree files), apart from fetched dependencies.
    /// null = keep everything.
    project_prefix: ?[]const u8,
    include: []const []const u8,
    exclude: []const []const u8,
    /// Gives the paths that a generated file has in the debug info.
    sources: ?*const Sources = null,

    /// Whether to keep the file at `path`, by all its paths known so far.
    fn accept(self: PathFilter, path: []const u8) bool {
        const given = if (self.sources) |sources| sources.given.get(path) else null;
        return self.acceptAny(path, if (given) |list| list.items else &.{path});
    }

    /// Whether no file was kept or left out before a path that changes that.
    fn settled(self: PathFilter) bool {
        var it = self.sources.?.given.iterator();
        while (it.next()) |file| {
            const kept = self.accept(file.key_ptr.*);
            for (1..file.value_ptr.items.len) |n| if (self.acceptAny(file.key_ptr.*, file.value_ptr.items[0..n]) != kept) return false;
        }
        return true;
    }

    /// A pattern can be for where the file is or for any path in `given`.
    fn acceptAny(self: PathFilter, path: []const u8, given: []const []const u8) bool {
        for (self.exclude) |pat| {
            if (matches(pat, path, given)) return false;
        }
        if (self.include.len > 0) {
            for (self.include) |pat| {
                if (matches(pat, path, given)) return true;
            }
            return false;
        }
        // The project is that of the code at the path by the debug info.
        for (given) |one| if (self.inProject(one)) return true;
        return false;
    }

    fn matches(pattern: []const u8, path: []const u8, given: []const []const u8) bool {
        for (given) |one| if (std.mem.indexOf(u8, one, pattern) != null) return true;
        return std.mem.indexOf(u8, path, pattern) != null;
    }

    fn inProject(self: PathFilter, path: []const u8) bool {
        if (self.project_prefix) |prefix| {
            // The resolver joins every DWARF path with its compile unit's
            // directory, so a path that is still relative has no known root
            // and cannot be shown to be under the project. Keeping such paths
            // used to let ~140 std and compiler_rt files into Linux reports.
            if (!std.fs.path.isAbsolute(path)) return false;
            // Compare the resolved path: `<project>/../x` starts with the
            // project prefix but is not in the project.
            var buf: [2 * std.fs.max_path_bytes]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&buf);
            const clean = std.fs.path.resolveAlloc(fba.allocator(), &.{path}) catch return false;
            if (!std.mem.startsWith(u8, clean, prefix)) return false;
            // Match a directory boundary so /a/proj does not match /a/project2.
            if (clean.len == prefix.len) return true;
            if (clean[prefix.len] != '/') return false;
            // Zig fetches dependencies into zig-pkg/ beside the root build.zig.
            // A directory of that name further down is the project's own.
            return !std.mem.startsWith(u8, clean[prefix.len + 1 ..], "zig-pkg/");
        }
        return true;
    }
};

fn parseOpts(gpa: std.mem.Allocator, raw_args: []const []const u8) !Opts {
    var opts = Opts{};

    var i: usize = 0;
    var after_dashdash = false;
    while (i < raw_args.len) : (i += 1) {
        const arg = raw_args[i];
        if (after_dashdash) {
            try opts.extra_args.append(gpa, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            after_dashdash = true;
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--format=")) {
            const val = arg["--format=".len..];
            if (std.mem.eql(u8, val, "lcov")) {
                opts.format = .lcov;
            } else if (std.mem.eql(u8, val, "summary")) {
                opts.format = .summary;
            } else if (std.mem.eql(u8, val, "html")) {
                opts.format = .html;
            } else if (std.mem.eql(u8, val, "html-pages")) {
                opts.format = .html_pages;
            } else if (std.mem.eql(u8, val, "json")) {
                opts.format = .json;
            } else if (std.mem.eql(u8, val, "cobertura")) {
                opts.format = .cobertura;
            } else if (std.mem.eql(u8, val, "github")) {
                opts.format = .github;
            } else {
                std.debug.print("zig-cov: unknown format '{s}'\n", .{val});
                std.process.exit(exit_error);
            }
        } else if (std.mem.startsWith(u8, arg, "--output=")) {
            opts.output = arg["--output=".len..];
        } else if (std.mem.startsWith(u8, arg, "--fail-under=")) {
            const val = arg["--fail-under=".len..];
            opts.fail_under = parseFailUnder(val) orelse {
                std.debug.print("zig-cov: invalid --fail-under value '{s}' (expected a number from 0 to 100)\n", .{val});
                std.process.exit(exit_error);
            };
        } else if (std.mem.eql(u8, arg, "--color=on")) {
            opts.color = true;
        } else if (std.mem.eql(u8, arg, "--color=auto")) {
            opts.color = (Opts{}).color;
        } else if (std.mem.eql(u8, arg, "--color=off")) {
            opts.color = false;
        } else if (std.mem.startsWith(u8, arg, "--project=")) {
            opts.project = arg["--project=".len..];
        } else if (std.mem.startsWith(u8, arg, "--include=")) {
            try opts.include.append(gpa, arg["--include=".len..]);
        } else if (std.mem.startsWith(u8, arg, "--exclude=")) {
            try opts.exclude.append(gpa, arg["--exclude=".len..]);
        } else if (std.mem.eql(u8, arg, "--exclude-tests")) {
            opts.exclude_tests = true;
        } else if (std.mem.startsWith(u8, arg, "--status-file=")) {
            opts.status_file = arg["--status-file=".len..];
        } else if (std.mem.startsWith(u8, arg, "--max-annotations=")) {
            const val = arg["--max-annotations=".len..];
            opts.max_annotations = std.fmt.parseInt(usize, val, 10) catch {
                std.debug.print("zig-cov: invalid --max-annotations value '{s}'\n", .{val});
                std.process.exit(exit_error);
            };
        } else {
            if (arg.len > 1 and arg[0] == '-' and opts.unknown_option == null) opts.unknown_option = arg;
            try opts.extra_args.append(gpa, arg);
        }
    }

    return opts;
}

// ---------------------------------------------------------------------------
// `zig-cov test` command
// ---------------------------------------------------------------------------

fn cmdTest(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_environ: *std.process.Environ.Map,
    raw_args: []const []const u8,
) !void {
    var opts = try parseOpts(gpa, raw_args);
    defer opts.deinit(gpa);
    try requireNewStatusFile(io, &opts);

    std.debug.print("zig-cov: running tests with coverage...\n", .{});

    var missing: gaps.List = .init(gpa);
    defer missing.deinit();
    // What `zig build test` ended with, once it has run.
    var tests_exit_code: ?u8 = null;

    // Scoped so the temp dir is removed before exiting: std.process.exit does
    // not run defers.
    const exit_code: u8 = code: {
        var run_result = orchestrator.run(.{
            .project_dir = opts.project,
            .extra_args = opts.extra_args.items,
            .allocator = gpa,
            .io = io,
            .parent_environ = parent_environ,
            .gaps = &missing,
        }) catch |e| switch (e) {
            // The orchestrator has said what went wrong (no build.zig, an
            // unreadable project directory).
            error.WrapperFailed => break :code exit_error,
            else => return e,
        };
        defer run_result.deinit();
        const test_code = run_result.test_exit_code;
        tests_exit_code = test_code;

        if (run_result.zcov_files.len == 0) {
            // With nothing to report, what was lost has been said already.
            const lost_captures = for (missing.items.items) |gap| {
                if (gap.kind == .unwritten_capture or gap.kind == .stray_capture) break true;
            } else false;
            try missing.add(.no_coverage, "no test process left coverage data", .{});
            if (lost_captures) break :code if (test_code != 0) test_code else exit_error;
            if (test_code != 0) {
                std.debug.print("zig-cov: zig build test failed (exit code {d}) and left no coverage data\n", .{test_code});
                break :code test_code;
            }
            std.debug.print(
                "zig-cov: no .zcov files found. `zig build test` ran no instrumented test binary:\n" ++
                    "         check that the `test` step runs your tests, and if build.zig declares\n" ++
                    "         the coverage-rt option, that it instruments them (README, Setup).\n",
                .{},
            );
            break :code exit_error;
        }

        // Report first, then pass a test failure on: the coverage of the tests
        // that did run is still worth having, and CI must still go red.
        const outcome = try generateReport(gpa, io, run_result.zcov_files, &missing, &opts, .own_run);
        if (test_code != 0) {
            std.debug.print(
                "zig-cov: tests failed (zig build test exit code {d}); the report covers the tests that ran\n",
                .{test_code},
            );
            break :code test_code;
        }
        break :code outcome.exitCode();
    };
    // Only after zig-cov reached a verdict: with no `zig build` to judge, there
    // is no file, which a caller must not read as complete.
    if (tests_exit_code) |code| try writeStatusFile(io, &opts, &missing, code);
    if (exit_code != 0) std.process.exit(exit_code);
}

/// A status file left by an earlier run must not pass for this one's, and
/// whatever else is at the path is not zig-cov's to replace.
fn requireNewStatusFile(io: std.Io, opts: *const Opts) !void {
    const path = opts.status_file orelse return;
    // Found out now rather than after the tests have run.
    if (path.len == 0) {
        std.debug.print("zig-cov: --status-file needs a path\n", .{});
        std.process.exit(exit_error);
    }
    const parent = std.fs.path.dirname(path) orelse ".";
    const is_dir = if (std.Io.Dir.cwd().statFile(io, parent, .{})) |stat| stat.kind == .directory else |_| false;
    if (!is_dir) {
        std.debug.print("zig-cov: --status-file: {s} is not a directory\n", .{parent});
        std.process.exit(exit_error);
    }
    _ = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    std.debug.print("zig-cov: --status-file: {s} already exists; give each run a new path\n", .{path});
    std.process.exit(exit_error);
}

/// Write the status file, the last thing a run does, under another name first
/// so that a reader sees all of it or none.
fn writeStatusFile(io: std.Io, opts: *const Opts, missing: *const gaps.List, tests_exit_code: ?u8) !void {
    const path = opts.status_file orelse return;
    var raw: [8]u8 = undefined;
    io.random(&raw);
    const hex = std.fmt.bytesToHex(raw, .lower);
    var tmp_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const tmp = try std.fmt.bufPrint(&tmp_buf, "{s}.{s}.tmp", .{ path, &hex });

    const cwd = std.Io.Dir.cwd();
    errdefer cwd.deleteFile(io, tmp) catch {};
    {
        var file = try cwd.createFile(io, tmp, .{ .exclusive = true });
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var fw = file.writer(io, &buf);
        try gaps.writeStatus(&fw.interface, missing, tests_exit_code);
        try fw.interface.flush();
    }
    try cwd.rename(tmp, cwd, path, io);
}

// ---------------------------------------------------------------------------
// `zig-cov report` command
// ---------------------------------------------------------------------------

fn cmdReport(gpa: std.mem.Allocator, io: std.Io, raw_args: []const []const u8) !void {
    var opts = try parseOpts(gpa, raw_args);
    defer opts.deinit(gpa);

    if (opts.unknown_option) |arg| {
        std.debug.print("zig-cov: report: unknown option '{s}' (see zig-cov --help)\n", .{arg});
        std.process.exit(exit_error);
    }

    // Positional args (non-option args) are the .zcov files.
    const zcov_files = opts.extra_args.items;
    if (zcov_files.len == 0) {
        std.debug.print("zig-cov: report: no .zcov files specified\n", .{});
        std.process.exit(exit_error);
    }
    try requireNewStatusFile(io, &opts);
    var missing: gaps.List = .init(gpa);
    defer missing.deinit();
    std.debug.print("zig-cov: note: report cannot tell whether these files are all of a run's coverage\n", .{});
    try missing.add(.completeness_unknown, "report sees only the .zcov files it is given", .{});
    const code = (try generateReport(gpa, io, zcov_files, &missing, &opts, .given)).exitCode();
    try writeStatusFile(io, &opts, &missing, null);
    if (code != 0) std.process.exit(code);
}

// ---------------------------------------------------------------------------
// Core: build coverage model from .zcov files, generate report
// ---------------------------------------------------------------------------

const Outcome = enum {
    pass,
    below_threshold,
    /// Nothing to report (no data resolved, or all of it filtered out).
    no_data,

    fn exitCode(o: Outcome) u8 {
        return switch (o) {
            .pass => 0,
            .below_threshold => exit_below_threshold,
            .no_data => exit_error,
        };
    }
};

/// Where the captures came from: this run, or files the caller chose, which
/// may be left from an earlier build (see stale.zig).
const Captures = enum { own_run, given };

/// The caller decides the exit code from the outcome.
fn generateReport(
    gpa: std.mem.Allocator,
    io: std.Io,
    zcov_files: []const []const u8,
    /// What is already known to be missing; resolving adds to it.
    missing: *gaps.List,
    opts: *const Opts,
    captures: Captures,
) !Outcome {
    var builder = coverage.Builder.init(gpa);
    defer builder.deinit();

    // Resolve the project directory to an absolute prefix for the default file
    // filter (only used when no --include is given). Best-effort: if it can't be
    // resolved, fall back to keeping everything.
    const project_abs: ?[:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(io, opts.project, gpa) catch null;
    defer if (project_abs) |p| gpa.free(p);

    // An explicit --include replaces the default "under the project dir" rule,
    // but the resolved project path is still used as the Cobertura source root.
    const project_prefix: ?[]const u8 = if (opts.include.items.len == 0) project_abs else null;

    var sources: Sources = .init(gpa, io);
    defer sources.deinit();

    const filter = PathFilter{
        .project_prefix = project_prefix,
        .include = opts.include.items,
        .exclude = opts.exclude.items,
        .sources = &sources,
    };

    var test_lines: test_blocks.Lines = .{ .gpa = gpa, .sources = &sources };
    defer test_lines.deinit();
    const tests: ?*test_blocks.Lines = if (opts.exclude_tests) &test_lines else null;

    const check: ?SourceCheck = if (captures == .given) .{ .project = project_abs } else null;

    var unparsed: std.BufSet = .init(sources.arena.allocator());
    var accepted: std.ArrayList([]const u8) = .empty;
    var blind: Blind = .{};
    var again = false;
    var files = zcov_files;
    while (files.len > 0) {
        const zcov_path = files[0];
        files = files[1..];
        processZcovFile(gpa, &sources, zcov_path, &builder, filter, tests, missing, check, &unparsed, &blind, if (again) null else &accepted) catch |err| {
            // A partly filtered report would be wrong, not just incomplete.
            if (test_lines.failed) return err;
            std.debug.print("zig-cov: warning: failed to process '{s}': {}\n", .{ zcov_path, err });
            if (err == error.NoDebugInfo or err == error.MissingDebugInfo) std.debug.print(
                "         its test binary has no debug info (built with strip, or ReleaseSmall?)\n",
                .{},
            );
            switch (err) {
                error.InvalidBinaryPath, error.InvalidBinaryFile => std.debug.print(
                    "         the capture must name a non-empty regular test binary; run the tests again to record a fresh capture\n",
                    .{},
                ),
                error.AddressSlideOutOfRange => std.debug.print(
                    "         the capture's address slide produces an address outside the 64-bit range; run the tests again to record a fresh capture\n",
                    .{},
                ),
                else => {},
            }
            try missing.add(.unreadable_capture, "{s}: {t}", .{ zcov_path, err });
        };
        if (files.len > 0 or again or filter.settled()) continue;
        std.debug.print("zig-cov: reading the captures again: the filters match another path of a generated file in a later one\n", .{});
        again = true;
        files = accepted.items;
        builder.deinit();
        builder = .init(gpa);
    }
    var warnings: std.Io.Writer.Allocating = .init(gpa);
    defer warnings.deinit();
    try noteUnparsed(&warnings.writer, missing, filter, &unparsed);
    try noteUnreadable(&warnings.writer, missing, filter, &builder);
    try blind.note(&warnings.writer);
    std.debug.print("{s}", .{warnings.written()});

    const left_out = for (missing.items.items) |gap| {
        if (gap.kind == .stale_capture) break true;
    } else false;
    if (left_out) std.debug.print(
        "zig-cov: delete old .zcov files, clear .zig-cache and run the tests again (a cached test run writes none)\n",
        .{},
    );

    var cov_data = try builder.build();
    defer cov_data.deinit();

    if (cov_data.files.len == 0) {
        const filtering = opts.include.items.len > 0 or opts.exclude.items.len > 0 or opts.exclude_tests or project_prefix != null;
        if (left_out) {
            std.debug.print("zig-cov: nothing left to report without the captures left out above\n", .{});
        } else if (filtering) {
            std.debug.print("zig-cov: no files to report after filtering — adjust --include/--exclude/--exclude-tests/--project\n", .{});
        } else {
            std.debug.print("zig-cov: no coverage data could be resolved\n", .{});
        }
        try missing.add(.no_coverage, "nothing to report", .{});
        return .no_data;
    }

    // Write report using a buffer for stdout.
    var stdout_buf: [4096]u8 = undefined;
    var stdout_fw = stdoutWriter(std.Io.File.stdout(), io, &stdout_buf);
    const stdout = &stdout_fw.interface;
    const outcome = try writeReport(gpa, &sources, stdout, &cov_data, opts, project_abs, tests);
    return withGaps(outcome, missing.failing(), opts.fail_under);
}

/// A threshold is met only by a run not missing anything zig-cov knows to look
/// for, however high the figure.
fn withGaps(outcome: Outcome, count: usize, fail_under: f64) Outcome {
    if (count == 0 or fail_under == 0) return outcome;
    std.debug.print(
        "zig-cov: --fail-under={f}% not met: the run is not known to be complete ({d} gap(s), see above)\n",
        .{ coverage.Threshold{ .value = fail_under }, count },
    );
    return .below_threshold;
}

test withGaps {
    try std.testing.expectEqual(Outcome.pass, withGaps(.pass, 0, 80));
    try std.testing.expectEqual(Outcome.pass, withGaps(.pass, 1, 0));
    try std.testing.expectEqual(Outcome.below_threshold, withGaps(.pass, 1, 80));
}

/// Streaming, not positional: a positional writer starts at offset 0 and
/// overwrites what a redirected stdout already holds (`>>`, or a file shared
/// with earlier commands). See #13.
fn stdoutWriter(file: std.Io.File, io: std.Io, buf: []u8) std.Io.File.Writer {
    return file.writerStreaming(io, buf);
}

/// Write the report in `opts.format` and apply --fail-under, which holds for
/// every format: summary and github say so in their own output, the others
/// on stderr so a report piped to a file or another tool stays clean.
fn writeReport(
    gpa: std.mem.Allocator,
    sources: *Sources,
    stdout: *std.Io.Writer,
    cov_data: *const coverage.CoverageData,
    opts: *const Opts,
    project_abs: ?[]const u8,
    excluded_tests: ?*const test_blocks.Lines,
) !Outcome {
    const io = sources.io;
    switch (opts.format) {
        .summary => {
            const passes = try summary_report.write(stdout, cov_data, .{
                .color = opts.color,
                .fail_under = opts.fail_under,
                .source_root = project_abs,
            });
            try stdout.flush();
            return if (passes) .pass else .below_threshold;
        },
        .lcov => {
            // Repo-relative SF: paths, so Codecov/Coveralls can match the files.
            const lcov_opts = lcov_report.Options{ .source_root = project_abs };
            if (opts.output) |out_path| {
                var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
                defer file.close(io);
                var file_buf: [4096]u8 = undefined;
                var file_fw = file.writer(io, &file_buf);
                try lcov_report.write(gpa, &file_fw.interface, cov_data, lcov_opts);
                try file_fw.interface.flush();
                std.debug.print("zig-cov: wrote LCOV to {s}\n", .{out_path});
            } else {
                try lcov_report.write(gpa, stdout, cov_data, lcov_opts);
                try stdout.flush();
            }
        },
        .json => {
            // Like lcov: stdout unless --output, so it can be piped to jq.
            if (opts.output) |out_path| {
                var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
                defer file.close(io);
                var file_buf: [4096]u8 = undefined;
                var file_fw = file.writer(io, &file_buf);
                try json_report.write(gpa, &file_fw.interface, cov_data, .{ .source_root = project_abs });
                try file_fw.interface.flush();
                std.debug.print("zig-cov: wrote JSON to {s}\n", .{out_path});
            } else {
                try json_report.write(gpa, stdout, cov_data, .{ .source_root = project_abs });
                try stdout.flush();
            }
        },
        .github => {
            // Workflow commands must reach the job log, so always stdout.
            const passes = try github_report.write(gpa, stdout, cov_data, .{
                .source_root = project_abs,
                .max_annotations = opts.max_annotations,
                .fail_under = opts.fail_under,
                .excluded_tests = excluded_tests,
            });
            try stdout.flush();
            return if (passes) .pass else .below_threshold;
        },
        .cobertura => {
            // Timestamps come from the clock, so reports are not byte-identical
            // across runs; the writer takes it as a parameter for testability.
            const cob_opts = cobertura_report.Options{
                .timestamp = std.Io.Timestamp.now(io, .real).toSeconds(),
                .source_root = project_abs,
            };
            if (opts.output) |out_path| {
                var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
                defer file.close(io);
                var file_buf: [4096]u8 = undefined;
                var file_fw = file.writer(io, &file_buf);
                try cobertura_report.write(gpa, &file_fw.interface, cov_data, cob_opts);
                try file_fw.interface.flush();
                std.debug.print("zig-cov: wrote Cobertura XML to {s}\n", .{out_path});
            } else {
                try cobertura_report.write(gpa, stdout, cov_data, cob_opts);
                try stdout.flush();
            }
        },
        .html => {
            // HTML is a file format; default to coverage.html in the cwd.
            // cwd().createFile handles both relative and absolute paths.
            const out_path = opts.output orelse "coverage.html";
            var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
            defer file.close(io);
            var file_buf: [4096]u8 = undefined;
            var file_fw = file.writer(io, &file_buf);
            try html_report.write(gpa, sources, &file_fw.interface, cov_data);
            try file_fw.interface.flush();
            std.debug.print("zig-cov: wrote HTML report to {s}\n", .{out_path});
        },
        .html_pages => {
            const out_path = opts.output orelse "coverage";
            html_report.writePages(gpa, sources, out_path, cov_data, project_abs) catch |err| {
                if (err == error.PathAlreadyExists) {
                    std.debug.print("zig-cov: html-pages requires a new output directory: {s}\n", .{out_path});
                }
                return err;
            };
            std.debug.print("zig-cov: wrote HTML report to {s}/index.html\n", .{out_path});
        },
    }
    const pct = cov_data.summary.linePercent();
    if (opts.fail_under == 0 or pct >= opts.fail_under) return .pass;
    std.debug.print(
        "zig-cov: line coverage {d:.1}% is below --fail-under={f}%\n",
        .{ coverage.shownPercent(cov_data.summary.lines_hit, cov_data.summary.lines_found, 1), coverage.Threshold{ .value = opts.fail_under } },
    );
    return .below_threshold;
}

const SourceCheck = struct {
    /// Sources under it are checked whether or not the report includes them:
    /// an edit to one changes what the others run.
    project: ?[]const u8,
};

/// Warn that a capture is not used, and record the gap.
fn leaveOut(missing: *gaps.List, zcov_path: []const u8, comptime why: []const u8, args: anytype) !void {
    std.debug.print("zig-cov: warning: leaving out '{s}': " ++ why ++ "\n", .{zcov_path} ++ args);
    try missing.add(.stale_capture, "{s}: " ++ why, .{zcov_path} ++ args);
}

const ChangedSource = struct { path: []const u8, change: stale.Change };

/// The first source of the binary that changed since it was built. The path is
/// borrowed from `analysis`.
fn changedSource(
    gpa: std.mem.Allocator,
    io: std.Io,
    bin_path: []const u8,
    analysis: *const resolver.Analysis,
    filter: PathFilter,
    check: SourceCheck,
) !?ChangedSource {
    const binary = std.Io.Dir.cwd().statFile(io, bin_path, .{}) catch return null;
    const own: PathFilter = .{ .project_prefix = check.project, .include = &.{}, .exclude = &.{} };

    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(gpa);
    for ([_]@TypeOf(analysis.blocks){ analysis.blocks, analysis.coverable }) |locations| {
        for (locations) |loc| {
            if (loc.line == 0 or !stale.isEditable(loc.file)) continue;
            if ((try seen.getOrPut(gpa, loc.file)).found_existing) continue;
            if (!filter.accept(loc.file) and !own.accept(loc.file)) continue;
            if (stale.sourceChange(io, loc.file, binary.mtime.nanoseconds)) |change| {
                return .{ .path = loc.file, .change = change };
            }
        }
    }
    return null;
}

fn processZcovFile(
    gpa: std.mem.Allocator,
    sources: *Sources,
    zcov_path: []const u8,
    builder: *coverage.Builder,
    filter: PathFilter,
    tests: ?*test_blocks.Lines,
    missing: *gaps.List,
    /// Set to check that the capture is from the build on disk.
    check: ?SourceCheck,
    all_unparsed: *std.BufSet,
    blind: *Blind,
    /// Gets the capture if it is in the report. Null if it was read before, and
    /// what there is to say about it was said.
    accepted: ?*std.ArrayList([]const u8),
) !void {
    const io = sources.io;
    var data = try zcov_format.read(gpa, io, zcov_path);
    defer data.deinit();

    try resolver.validateBinaryPath(data.bin_path);
    if (data.pcs.len == 0) return;

    if (accepted != null) std.debug.print("zig-cov: resolving {d} PCs from {s}...\n", .{ data.pcs.len, data.bin_path });

    if (check != null and stale.binaryReplaced(io, zcov_path, data.bin_path)) {
        return leaveOut(missing, zcov_path, "its test binary was rebuilt after it was written", .{});
    }

    var unparsed: std.BufSet = .init(gpa);
    defer unparsed.deinit();
    var analysis = try resolver.analyze(
        gpa,
        sources,
        data.bin_path,
        data.slide,
        data.pcs,
        data.counts,
        data.stops,
        &unparsed,
    );
    defer analysis.deinit();

    if (analysis.counters_len) |len| if (len != data.pcs.len) {
        return leaveOut(missing, zcov_path, "it has {d} blocks and its test binary {d}", .{ data.pcs.len, len });
    };
    if (check) |c| if (try changedSource(gpa, io, data.bin_path, &analysis, filter, c)) |found| {
        return leaveOut(missing, zcov_path, "{s} {s}", .{ found.path, switch (found.change) {
            .newer => "changed after its test binary was built",
            .unreadable => "is gone or cannot be read, and its test binary was built from it",
        } });
    };

    if (analysis.unreadable_line_tables != 0 and accepted != null) {
        std.debug.print(
            "zig-cov: warning: could not read {d} line table(s) of '{s}'; their lines are not in the report\n",
            .{ analysis.unreadable_line_tables, data.bin_path },
        );
        try missing.add(.unreadable_line_table, "{s}: {d} line table(s)", .{ data.bin_path, analysis.unreadable_line_tables });
    }

    // Not one instrumented block has a source line: the binary has no debug
    // info, and nothing it ran can be reported. Some blocks without one are
    // normal in release builds.
    for (analysis.blocks) |loc| {
        if (loc.line != 0) break;
    } else return error.NoDebugInfo;

    if (accepted) |list| {
        try list.append(sources.arena.allocator(), zcov_path);
        blind.count(data.version, data.stops == null);
    }
    try sources.keepPaths();
    var it = unparsed.iterator();
    while (it.next()) |path| try all_unparsed.insert(path.*);
    try recordAnalysis(builder, &data, &analysis, filter, tests);
}

/// The captures used that do not say which calls had returned.
const Blind = struct {
    /// Written in a format that has no room for it.
    old: u32 = 0,
    /// The runtime could not tell.
    unknown: u32 = 0,

    fn count(b: *Blind, capture_version: u32, unknown: bool) void {
        if (!unknown) return;
        if (capture_version < zcov_format.version) b.old += 1 else b.unknown += 1;
    }

    fn note(b: Blind, w: *std.Io.Writer) !void {
        const cost = "lines that only follow a call are left out as not settled";
        if (b.old != 0) try w.print(
            "zig-cov: warning: {d} capture(s) were written by an older zig-cov-rt.o, which does not record which calls had returned; " ++ cost ++ ". Link the one installed with this zig-cov\n",
            .{b.old},
        );
        if (b.unknown != 0) try w.print(
            "zig-cov: warning: in {d} capture(s) it is not known which calls had returned; " ++ cost ++ ". This happens, for example, when another thread is still alive as the process ends, or it ends on a stack outside the main thread's\n",
            .{b.unknown},
        );
    }
};

test "captures that do not say which calls returned are counted by why" {
    var b: Blind = .{};
    b.count(zcov_format.version, false);
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try b.note(&out.writer);
    try std.testing.expectEqualStrings("", out.written());
    b.count(2, true);
    b.count(zcov_format.version, true);
    b.count(zcov_format.version, true);
    try b.note(&out.writer);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "1 capture(s) were written by an older") != null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "in 2 capture(s) it is not known") != null);
}

/// Warn about each source in the report that does not parse, and record the gap.
fn noteUnparsed(w: *std.Io.Writer, missing: *gaps.List, filter: PathFilter, unparsed: *const std.BufSet) !void {
    var it = unparsed.iterator();
    while (it.next()) |path| {
        if (!filter.accept(path.*)) continue;
        try missing.add(.unchecked_source, "{s}", .{path.*});
        try w.print(
            "zig-cov: warning: could not parse '{s}' with Zig {s}, which zig-cov was built with; lines it cannot show to have run without the source are left out as not settled\n",
            .{ path.*, builtin.zig_version_string },
        );
    }
}

/// Warn about each source in the report that cannot be read, and record the gap.
/// Only those with a line that it changes: one that runs, or is not settled.
fn noteUnreadable(w: *std.Io.Writer, missing: *gaps.List, filter: PathFilter, builder: *const coverage.Builder) !void {
    var it = filter.sources.?.files.iterator();
    while (it.next()) |source| {
        const path = source.key_ptr.*;
        const reason = switch (source.value_ptr.*) {
            .text => continue,
            .unreadable => |err| switch (err) {
                error.FileNotFound => "not found",
                error.AccessDenied, error.PermissionDenied => "no permission",
                error.StreamTooLong => std.fmt.comptimePrint("larger than {d} MB", .{Sources.limit >> 20}),
                error.NotRegularFile => "not a regular file",
                else => @errorName(err),
            },
        };
        if (!filter.accept(path)) continue;
        const ran = if (builder.file_map.get(path)) |lines| ran: {
            var counts = lines.valueIterator();
            while (counts.next()) |count| if (count.* != 0) break :ran true;
            break :ran false;
        } else false;
        if (!ran and !builder.unsettled_map.contains(path)) continue;
        try missing.add(.unchecked_source, "{s}: {s}", .{ path, reason });
        try w.print(
            "zig-cov: warning: cannot read '{s}' ({s}); lines of it that would read as run are left out as not settled, in Debug builds apart from calls whose inlined code ran; restore the file, or leave it out with --exclude\n",
            .{ path, reason },
        );
    }
}

test "a source that does not parse is named and recorded once, if it is in the report" {
    const gpa = std.testing.allocator;
    var unparsed: std.BufSet = .init(gpa);
    defer unparsed.deinit();
    try unparsed.insert("/p/src/a.zig");
    try unparsed.insert("/p/dep/b.zig");
    var missing: gaps.List = .init(gpa);
    defer missing.deinit();
    var w: std.Io.Writer.Allocating = .init(gpa);
    defer w.deinit();
    const filter: PathFilter = .{ .project_prefix = null, .include = &.{"src/"}, .exclude = &.{} };
    try noteUnparsed(&w.writer, &missing, filter, &unparsed);
    try std.testing.expectEqual(1, std.mem.count(u8, w.written(), "\n"));
    try std.testing.expect(std.mem.indexOf(u8, w.written(), "could not parse '/p/src/a.zig' with Zig " ++ builtin.zig_version_string) != null);
    try std.testing.expectEqual(1, missing.items.items.len);
    try std.testing.expectEqual(gaps.Kind.unchecked_source, missing.items.items[0].kind);
    try std.testing.expectEqualStrings("/p/src/a.zig", missing.items.items[0].detail);
}

test "a source that cannot be read is named with the reason, if the report has a line that depends on it" {
    const gpa = std.testing.allocator;
    var sources: Sources = .init(gpa, std.testing.io);
    defer sources.deinit();
    var builder: coverage.Builder = .init(gpa);
    defer builder.deinit();
    const Case = struct { path: []const u8, file: Sources.File, line: enum { run, missed, not_settled, none } = .not_settled, reason: ?[]const u8 = null };
    for ([_]Case{
        .{ .path = "/p/src/gone.zig", .file = .{ .unreadable = error.FileNotFound }, .reason = "not found" },
        .{ .path = "/p/src/access.zig", .file = .{ .unreadable = error.AccessDenied }, .reason = "no permission" },
        .{ .path = "/p/src/permission.zig", .file = .{ .unreadable = error.PermissionDenied }, .reason = "no permission" },
        .{ .path = "/p/src/large.zig", .file = .{ .unreadable = error.StreamTooLong }, .reason = "larger than 64 MB" },
        .{ .path = "/p/src/pipe.zig", .file = .{ .unreadable = error.NotRegularFile }, .reason = "not a regular file" },
        .{ .path = "/p/src/other.zig", .file = .{ .unreadable = error.InputOutput }, .reason = "InputOutput" },
        // Only calls are left.
        .{ .path = "/p/src/calls.zig", .file = .{ .unreadable = error.FileNotFound }, .line = .run, .reason = "not found" },
        // Nothing depends on these.
        .{ .path = "/p/src/missed.zig", .file = .{ .unreadable = error.FileNotFound }, .line = .missed },
        .{ .path = "/p/src/none.zig", .file = .{ .unreadable = error.FileNotFound }, .line = .none },
        .{ .path = "/p/src/read.zig", .file = .{ .text = "" } },
        .{ .path = "/p/dep/outside.zig", .file = .{ .unreadable = error.FileNotFound }, .line = .run },
    }) |case| {
        try sources.files.put(sources.arena.allocator(), case.path, case.file);
        switch (case.line) {
            .run => try builder.recordHit(case.path, 1),
            .missed => try builder.recordCoverable(case.path, 1),
            .not_settled => try builder.recordUnsettled(case.path, 1),
            .none => {},
        }
        var missing: gaps.List = .init(gpa);
        defer missing.deinit();
        var w: std.Io.Writer.Allocating = .init(gpa);
        defer w.deinit();
        try noteUnreadable(&w.writer, &missing, .{ .project_prefix = null, .include = &.{"src/"}, .exclude = &.{}, .sources = &sources }, &builder);
        if (case.reason) |reason| {
            var buf: [256]u8 = undefined;
            try std.testing.expect(std.mem.indexOf(u8, w.written(), try std.fmt.bufPrint(&buf, "cannot read '{s}' ({s});", .{ case.path, reason })) != null);
            try std.testing.expectEqual(1, missing.items.items.len);
            try std.testing.expectEqual(gaps.Kind.unchecked_source, missing.items.items[0].kind);
            try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{s}: {s}", .{ case.path, reason }), missing.items.items[0].detail);
        } else {
            try std.testing.expectEqualStrings("", w.written());
            try std.testing.expectEqual(0, missing.items.items.len);
        }
        _ = sources.files.remove(case.path);
    }
}

/// Feed one capture's resolved records to `builder`, leaving out what `filter`
/// rejects and, with `tests`, what lies in a test.
fn recordAnalysis(
    builder: *coverage.Builder,
    data: *const zcov_format.ZcovData,
    analysis: *const resolver.Analysis,
    filter: PathFilter,
    tests: ?*test_blocks.Lines,
) !void {
    if (tests) |t| t.setBinary(data.bin_path);

    // Coverable lines first (establish misses), then hits (upgrade to executed).
    // Order does not matter — recordCoverable never lowers a count — but doing
    // coverable first keeps intent clear.
    // Block accounting, straight from the counters. Each block is
    // attributed to the file its own address resolves to, so the same path
    // filter applies and the figure covers the same code as the line figures.
    if (analysis.blocks.len == data.counts.len) {
        for (analysis.blocks, data.pcs, data.counts) |loc, pc, count| {
            if (!filter.accept(loc.file)) continue;
            if (tests) |t| if (try t.contains(loc.file, loc.line)) continue;
            try builder.recordBlock(data.bin_path, try resolver.vaddrOf(pc, data.slide), count != 0);
        }
    }

    for (analysis.functions) |function| {
        if (!filter.accept(function.file)) continue;
        if (tests) |t| if (try t.contains(function.file, function.coverage.start_line)) continue;
        try builder.recordFunction(function.file, .{
            .binary = data.bin_path,
            .address = function.address,
            .decl_name = function.decl_name,
            .copied = function.copied,
            .coverage = function.coverage,
        });
    }

    for (analysis.coverable) |loc| {
        if (loc.line == 0) continue;
        if (!filter.accept(loc.file)) continue;
        if (tests) |t| if (try t.contains(loc.file, loc.line)) continue;
        try builder.recordCoverable(loc.file, loc.line);
    }
    for (analysis.hits) |loc| {
        if (loc.line == 0) continue; // unknown location
        if (!filter.accept(loc.file)) continue;
        if (tests) |t| if (try t.contains(loc.file, loc.line)) continue;
        try builder.recordHit(loc.file, loc.line);
    }
    for (analysis.unsettled) |loc| {
        if (!filter.accept(loc.file)) continue;
        if (tests) |t| if (try t.contains(loc.file, loc.line)) continue;
        try builder.recordUnsettled(loc.file, loc.line);
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "a generated file is kept or left out by any of its paths" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tail = ".cache/o/0fd66142b7b8fdae7aeca103fecaa5b1";
    const binary = "/p/.cache/o/1fd66142b7b8fdae7aeca103fecaa5b1/test";
    const path = "/p/" ++ tail ++ "/gen.zig";

    // Test binaries with roots in src/ and lib/, in both orders.
    for ([_][2][]const u8{ .{ "/p/src", "/p/lib" }, .{ "/p/lib", "/p/src" } }) |order| {
        var sources: Sources = .init(gpa, std.testing.io);
        defer sources.deinit();
        for (order) |root| {
            sources.setBinary(binary);
            try std.testing.expectEqualStrings(path, try resolver.joinSourcePath(arena, &sources, root, tail, "gen.zig", null));
            try sources.keepPaths();
        }
        // The path of a capture that is left out does not count.
        sources.setBinary(binary);
        _ = try resolver.joinSourcePath(arena, &sources, "/p/old", tail, "gen.zig", null);

        const none: []const []const u8 = &.{};
        for ([_]struct { include: []const []const u8 = none, exclude: []const []const u8 = none, project: ?[]const u8 = null, kept: bool, by: ?[]const u8 = null }{
            .{ .kept = true },
            .{ .include = &.{"/src/"}, .kept = true, .by = "/src" },
            .{ .include = &.{"/lib/"}, .kept = true, .by = "/lib" },
            .{ .include = &.{"/p/.cache/"}, .kept = true },
            .{ .include = &.{"/old/"}, .kept = false },
            .{ .exclude = &.{"/src/"}, .kept = false, .by = "/src" },
            .{ .exclude = &.{"/lib/"}, .kept = false, .by = "/lib" },
            .{ .exclude = &.{"/p/.cache/"}, .kept = false },
            .{ .exclude = &.{"/old/"}, .kept = true },
            .{ .include = &.{"/src/"}, .exclude = &.{"/lib/"}, .kept = false, .by = "/lib" },
            // The cache of a project in a subdirectory can be outside it.
            .{ .project = "/p/src", .kept = true, .by = "/src" },
            .{ .project = "/p/lib", .kept = true, .by = "/lib" },
            .{ .project = "/p/old", .kept = false },
            .{ .project = "/p/.cache", .kept = false },
        }) |case| {
            const filter: PathFilter = .{ .project_prefix = case.project, .include = case.include, .exclude = case.exclude, .sources = &sources };
            try std.testing.expectEqual(case.kept, filter.accept(path));
            // The first capture was filtered right if its path decides.
            const first = case.by == null or std.mem.indexOf(u8, order[0], case.by.?) != null;
            try std.testing.expectEqual(first, filter.settled());
        }
    }
}

test "--exclude-tests leaves test lines out of blocks and unsettled lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f() void {}\ntest {\n    f();\n}\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", gpa);
    defer gpa.free(path);

    // Line 1 is outside the test and line 3 inside it.
    var locations = [_]resolver.ResolvedLocation{
        .{ .file = path, .line = 1, .column = 1 },
        .{ .file = path, .line = 3, .column = 1 },
    };
    var pcs = [_]u64{ 0x10, 0x20 };
    var counts = [_]u8{ 0, 1 };
    var bin_path = "/nonexistent/zig-cov-test/bin".*;
    const data: zcov_format.ZcovData = .{ .slide = 0, .bin_path = &bin_path, .pcs = &pcs, .counts = &counts, .allocator = gpa };
    const analysis: resolver.Analysis = .{
        .hits = &.{},
        .coverable = &.{},
        .blocks = &locations,
        .unsettled = &locations,
        .allocator = gpa,
    };
    const filter: PathFilter = .{ .project_prefix = null, .include = &.{}, .exclude = &.{} };
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    var test_lines: test_blocks.Lines = .{ .gpa = gpa, .sources = &sources };
    defer test_lines.deinit();

    for ([_]?*test_blocks.Lines{ null, &test_lines }) |tests| {
        var builder = coverage.Builder.init(gpa);
        defer builder.deinit();
        try recordAnalysis(&builder, &data, &analysis, filter, tests);
        var cov = try builder.build();
        defer cov.deinit();
        const all = tests == null;
        try std.testing.expectEqual(@as(u32, if (all) 2 else 1), cov.summary.blocks_found);
        // The block that ran is the one in the test.
        try std.testing.expectEqual(@as(u32, if (all) 1 else 0), cov.summary.blocks_hit);
        try std.testing.expectEqual(@as(u32, if (all) 2 else 1), cov.summary.lines_unsettled);
    }

    // A source that cannot be read stops the report at whichever filter meets
    // it first, rather than letting its lines through.
    var gone = [_]resolver.ResolvedLocation{.{ .file = "/nonexistent/zig-cov-test/a.zig", .line = 1, .column = 1 }};
    for ([_]resolver.Analysis{
        .{ .hits = &.{}, .coverable = &.{}, .blocks = &gone, .allocator = gpa },
        .{ .hits = &.{}, .coverable = &.{}, .blocks = &.{}, .unsettled = &gone, .allocator = gpa },
    }) |unreadable| {
        var builder = coverage.Builder.init(gpa);
        defer builder.deinit();
        var one = data;
        one.pcs = pcs[0..unreadable.blocks.len];
        one.counts = counts[0..unreadable.blocks.len];
        try std.testing.expectError(error.TestSourceUnreadable, recordAnalysis(&builder, &one, &unreadable, filter, &test_lines));
    }
}

test "github annotations split at tests only with --exclude-tests" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data =
        \\fn first() void {
        \\    work();
        \\}
        \\test {
        \\    work();
        \\}
        \\fn second() void {
        \\    work();
        \\    // A comment and blank line still do not split a range.
        \\
        \\    work();
        \\}
        \\test {
        \\    work();
        \\}
        \\fn third() void { work(); }
    });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const path = try std.fs.path.join(gpa, &.{ dir, "a.zig" });
    defer gpa.free(path);

    // The first test has no coverage records. The second has a missed line.
    var coverable: [5]resolver.ResolvedLocation = undefined;
    for (&coverable, [_]u32{ 2, 8, 11, 14, 16 }) |*loc, line| {
        loc.* = .{ .file = path, .line = line, .column = 1 };
    }
    const data: zcov_format.ZcovData = .{ .slide = 0, .bin_path = &.{}, .pcs = &.{}, .counts = &.{}, .allocator = gpa };
    const analysis: resolver.Analysis = .{ .hits = &.{}, .coverable = &coverable, .blocks = &.{}, .allocator = gpa };
    const filter: PathFilter = .{ .project_prefix = null, .include = &.{}, .exclude = &.{} };
    const cases = [_][]const u8{
        "::warning file=a.zig,line=2,endLine=16::5 lines not covered\n" ++
            "::notice::Coverage 0.0% (0/5 lines)\n",
        "::warning file=a.zig,line=2,endLine=2::line not covered\n" ++
            "::warning file=a.zig,line=8,endLine=11::2 lines not covered\n" ++
            "::warning file=a.zig,line=16,endLine=16::line not covered\n" ++
            "::notice::Coverage 0.0% (0/4 lines)\n",
    };
    for (cases, [_]bool{ false, true }) |expected, exclude_tests| {
        var sources: Sources = .init(gpa, io);
        defer sources.deinit();
        var test_lines: test_blocks.Lines = .{ .gpa = gpa, .sources = &sources };
        defer test_lines.deinit();
        const tests = if (exclude_tests) &test_lines else null;
        var builder = coverage.Builder.init(gpa);
        defer builder.deinit();
        try recordAnalysis(&builder, &data, &analysis, filter, tests);
        var cov = try builder.build();
        defer cov.deinit();
        var stdout = std.Io.Writer.Allocating.init(gpa);
        defer stdout.deinit();
        const opts: Opts = .{ .format = .github, .exclude_tests = exclude_tests };
        try std.testing.expectEqual(Outcome.pass, try writeReport(gpa, &sources, &stdout.writer, &cov, &opts, dir, tests));
        try std.testing.expectEqualStrings(expected, stdout.written());
    }
}

test "parse opts - format lcov" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{"--format=lcov"});
    defer opts.deinit(alloc);
    try std.testing.expectEqual(Format.lcov, opts.format);
}

test "parse opts - fail under" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{"--fail-under=75.5"});
    defer opts.deinit(alloc);
    try std.testing.expectApproxEqAbs(@as(f64, 75.5), opts.fail_under, 0.001);
}

test "parse opts - extra args after --" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{ "--", "-v", "--verbose" });
    defer opts.deinit(alloc);
    try std.testing.expectEqualStrings("-v", opts.extra_args.items[0]);
}

test "parse opts - every format value maps to its enum" {
    const alloc = std.testing.allocator;
    const cases = [_]struct { arg: []const u8, want: Format }{
        .{ .arg = "--format=summary", .want = .summary },
        .{ .arg = "--format=lcov", .want = .lcov },
        .{ .arg = "--format=html", .want = .html },
        .{ .arg = "--format=html-pages", .want = .html_pages },
        .{ .arg = "--format=json", .want = .json },
        .{ .arg = "--format=cobertura", .want = .cobertura },
        .{ .arg = "--format=github", .want = .github },
    };
    for (cases) |c| {
        var opts = try parseOpts(alloc, &.{c.arg});
        defer opts.deinit(alloc);
        try std.testing.expectEqual(c.want, opts.format);
    }
}

test "parse opts - defaults" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{});
    defer opts.deinit(alloc);
    try std.testing.expectEqual(Format.summary, opts.format);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.output);
    try std.testing.expectApproxEqAbs(@as(f64, 0), opts.fail_under, 0.001);
    try std.testing.expect(opts.color);
    try std.testing.expectEqualStrings(".", opts.project);
    try std.testing.expectEqual(@as(usize, 10), opts.max_annotations);
    try std.testing.expectEqual(@as(usize, 0), opts.include.items.len);
    try std.testing.expectEqual(@as(usize, 0), opts.exclude.items.len);
}

test "parse opts - output, project and color" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{ "--output=cov.lcov", "--project=/tmp/p", "--color=off" });
    defer opts.deinit(alloc);
    try std.testing.expectEqualStrings("cov.lcov", opts.output.?);
    try std.testing.expectEqualStrings("/tmp/p", opts.project);
    try std.testing.expect(!opts.color);

    var on = try parseOpts(alloc, &.{"--color=on"});
    defer on.deinit(alloc);
    try std.testing.expect(on.color);
}

test "parse opts - max-annotations" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{"--max-annotations=0"});
    defer opts.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), opts.max_annotations);

    var n = try parseOpts(alloc, &.{"--max-annotations=25"});
    defer n.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 25), n.max_annotations);
}

test "parse opts - unknown option before -- is recorded" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{ "a.zcov", "--color=auto", "--bogus", "-x", "--", "--other" });
    defer opts.deinit(alloc);
    try std.testing.expectEqualStrings("--bogus", opts.unknown_option.?);
    try std.testing.expect(opts.color);

    var known = try parseOpts(alloc, &.{ "a.zcov", "-", "--color=auto", "--", "--other" });
    defer known.deinit(alloc);
    try std.testing.expectEqual(@as(?[]const u8, null), known.unknown_option);
}

test "parse opts - positional arguments are kept as extra args" {
    const alloc = std.testing.allocator;
    // `zig-cov report a.zcov b.zcov --format=lcov` — the files are positional.
    var opts = try parseOpts(alloc, &.{ "a.zcov", "--format=lcov", "b.zcov" });
    defer opts.deinit(alloc);
    try std.testing.expectEqual(Format.lcov, opts.format);
    try std.testing.expectEqual(@as(usize, 2), opts.extra_args.items.len);
    try std.testing.expectEqualStrings("a.zcov", opts.extra_args.items[0]);
    try std.testing.expectEqualStrings("b.zcov", opts.extra_args.items[1]);
}

test "parse opts - everything after -- is passed through untouched" {
    const alloc = std.testing.allocator;
    // Flags after `--` belong to `zig build`, not to zig-cov, so they must not
    // be interpreted here.
    var opts = try parseOpts(alloc, &.{ "--format=json", "--", "--format=lcov", "--summary", "all" });
    defer opts.deinit(alloc);
    try std.testing.expectEqual(Format.json, opts.format);
    try std.testing.expectEqual(@as(usize, 3), opts.extra_args.items.len);
    try std.testing.expectEqualStrings("--format=lcov", opts.extra_args.items[0]);
    try std.testing.expectEqualStrings("--summary", opts.extra_args.items[1]);
}

test "parse opts - a full command line" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{
        "--format=cobertura", "--output=out.xml",    "--fail-under=42.5",
        "--color=off",        "--project=/srv/p",    "--include=src/",
        "--exclude=/std/",    "--max-annotations=3",
    });
    defer opts.deinit(alloc);
    try std.testing.expectEqual(Format.cobertura, opts.format);
    try std.testing.expectEqualStrings("out.xml", opts.output.?);
    try std.testing.expectApproxEqAbs(@as(f64, 42.5), opts.fail_under, 0.001);
    try std.testing.expect(!opts.color);
    try std.testing.expectEqualStrings("/srv/p", opts.project);
    try std.testing.expectEqual(@as(usize, 3), opts.max_annotations);
    try std.testing.expectEqualStrings("src/", opts.include.items[0]);
    try std.testing.expectEqualStrings("/std/", opts.exclude.items[0]);
}

test "parse opts - include and exclude are repeatable" {
    const alloc = std.testing.allocator;
    var opts = try parseOpts(alloc, &.{ "--include=src/", "--include=lib/", "--exclude=/std/" });
    defer opts.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), opts.include.items.len);
    try std.testing.expectEqualStrings("src/", opts.include.items[0]);
    try std.testing.expectEqualStrings("lib/", opts.include.items[1]);
    try std.testing.expectEqual(@as(usize, 1), opts.exclude.items.len);
    try std.testing.expectEqualStrings("/std/", opts.exclude.items[0]);
}

test "PathFilter default keeps only files under the project prefix" {
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &.{}, .exclude = &.{} };
    try std.testing.expect(f.accept("/home/u/proj/src/main.zig"));
    try std.testing.expect(f.accept("/home/u/proj")); // the dir itself
    try std.testing.expect(!f.accept("/usr/lib/std/mem.zig")); // std lib dropped
    try std.testing.expect(!f.accept("/home/u/proj2/x.zig")); // sibling, not under prefix
}

test "PathFilter default drops fetched dependencies" {
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &.{}, .exclude = &.{} };
    try std.testing.expect(!f.accept("/home/u/proj/zig-pkg/dep-1.0.0-abc/src/root.zig"));
    try std.testing.expect(!f.accept("/home/u/proj/src/../zig-pkg/dep-1.0.0-abc/root.zig"));
    // Only the directory Zig owns, at the project root.
    try std.testing.expect(f.accept("/home/u/proj/src/zig-pkg/own.zig"));
    try std.testing.expect(f.accept("/home/u/proj/zig-pkg-tools/a.zig"));
    try std.testing.expect(f.accept("/home/u/proj/zig-pkg.zig"));
    // A project that is itself a fetched package still reports its own files.
    const inner = PathFilter{ .project_prefix = "/home/u/proj/zig-pkg/dep", .include = &.{}, .exclude = &.{} };
    try std.testing.expect(inner.accept("/home/u/proj/zig-pkg/dep/src/root.zig"));
}

test "PathFilter include brings fetched dependencies back" {
    const inc = [_][]const u8{"zig-pkg/"};
    // generateReport drops the project prefix when --include is given.
    const f = PathFilter{ .project_prefix = null, .include = &inc, .exclude = &.{} };
    try std.testing.expect(f.accept("/home/u/proj/zig-pkg/dep-1.0.0-abc/src/root.zig"));
}

test "PathFilter default resolves .. before the prefix check" {
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &.{}, .exclude = &.{} };
    // A compile unit directory of /home/u/proj with a "../lib" entry.
    try std.testing.expect(!f.accept("/home/u/proj/../lib/std/mem.zig"));
    try std.testing.expect(!f.accept("/home/u/proj/src/../../proj2/x.zig"));
    try std.testing.expect(f.accept("/home/u/proj/src/../src/main.zig"));
    try std.testing.expect(f.accept("/home/u/proj/./src/main.zig"));
}

test "PathFilter default drops relative paths" {
    // A relative path has no known root. On Linux, Zig's std and compiler_rt
    // compile units name their directories `std` and `compiler_rt`; these
    // were once taken for project files.
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &.{}, .exclude = &.{} };
    try std.testing.expect(!f.accept("std/mem.zig"));
    try std.testing.expect(!f.accept("compiler_rt/absv.zig"));
    try std.testing.expect(!f.accept("src/util.zig"));
}

test "PathFilter include overrides the project prefix" {
    const inc = [_][]const u8{"/std/"};
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &inc, .exclude = &.{} };
    try std.testing.expect(f.accept("/usr/lib/std/mem.zig")); // matches an include
    try std.testing.expect(!f.accept("/home/u/proj/src/main.zig")); // no include match
}

test "PathFilter exclude wins over include and prefix" {
    const exc = [_][]const u8{"/generated/"};
    const f = PathFilter{ .project_prefix = "/home/u/proj", .include = &.{}, .exclude = &exc };
    try std.testing.expect(f.accept("/home/u/proj/src/main.zig"));
    try std.testing.expect(!f.accept("/home/u/proj/generated/x.zig"));
}

test "PathFilter with no prefix and no rules keeps everything" {
    const f = PathFilter{ .project_prefix = null, .include = &.{}, .exclude = &.{} };
    try std.testing.expect(f.accept("/anything/goes.zig"));
}

// Half the lines hit: 50% line coverage.
fn halfCoveredData(alloc: std.mem.Allocator, lines: []coverage.LineCoverage, files: []coverage.FileCoverage) coverage.CoverageData {
    lines[0] = .{ .line = 1, .hit_count = 1 };
    lines[1] = .{ .line = 2, .hit_count = 0 };
    files[0] = .{ .path = "/nonexistent/zig-cov-test/x.zig", .lines = lines, .functions = &.{} };
    return .{
        .allocator = alloc,
        .files = files,
        .summary = .{ .lines_found = 2, .lines_hit = 1, .functions_found = 0, .functions_hit = 0 },
    };
}

test "stdout writer appends after existing content (#13)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const f = try tmp.dir.createFile(io, "out.txt", .{});
        defer f.close(io);
        // Like `{ echo header; zig-cov ...; } > out.txt`: the shared fd is past the header.
        var hb: [16]u8 = undefined;
        var hw = f.writerStreaming(io, &hb);
        try hw.interface.writeAll("header\n");
        try hw.interface.flush();
        var buf: [16]u8 = undefined;
        var w = stdoutWriter(f, io, &buf);
        try w.interface.writeAll("report\n");
        try w.interface.flush();
    }
    var rb: [64]u8 = undefined;
    const got = try tmp.dir.readFile(io, "out.txt", &rb);
    try std.testing.expectEqualStrings("header\nreport\n", got);
}

fn expectFailUnder(format: Format) !void {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(dir);
    const out_path = try std.fs.path.join(alloc, &.{ dir, "report.out" });
    defer alloc.free(out_path);

    var lines: [2]coverage.LineCoverage = undefined;
    var files: [1]coverage.FileCoverage = undefined;
    const data = halfCoveredData(alloc, &lines, &files);

    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    var sources: Sources = .init(alloc, io);
    defer sources.deinit();
    // Below the threshold: every format must report it.
    var opts: Opts = .{ .format = format, .output = out_path, .color = false, .fail_under = 80 };
    try std.testing.expectEqual(Outcome.below_threshold, try writeReport(alloc, &sources, &buf.writer, &data, &opts, null, null));
    try std.testing.expectEqual(exit_below_threshold, Outcome.below_threshold.exitCode());
    // At or above it, and with no threshold, it passes.
    try removeThresholdReport(tmp.dir, io, format);
    opts.fail_under = 50;
    try std.testing.expectEqual(Outcome.pass, try writeReport(alloc, &sources, &buf.writer, &data, &opts, null, null));
    opts.fail_under = 0;
    try removeThresholdReport(tmp.dir, io, format);
    try std.testing.expectEqual(Outcome.pass, try writeReport(alloc, &sources, &buf.writer, &data, &opts, null, null));
}

fn removeThresholdReport(dir: std.Io.Dir, io: std.Io, format: Format) !void {
    if (format == .html_pages) {
        try dir.deleteTree(io, "report.out");
    } else {
        dir.deleteFile(io, "report.out") catch {};
    }
}

test "fail-under applies to lcov" {
    try expectFailUnder(.lcov);
}
test "fail-under applies to json" {
    try expectFailUnder(.json);
}
test "fail-under applies to html" {
    try expectFailUnder(.html);
}

test "fail-under applies to html-pages" {
    try expectFailUnder(.html_pages);
}
test "fail-under applies to cobertura" {
    try expectFailUnder(.cobertura);
}
test "fail-under applies to summary" {
    try expectFailUnder(.summary);
}
test "fail-under applies to github" {
    try expectFailUnder(.github);
}

/// What every format prints for `hit` of 100000 lines.
fn expectShown(hit: u32, never: []const []const u8, shown: []const []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const found = 100_000;
    const lines = try gpa.alloc(coverage.LineCoverage, found);
    defer gpa.free(lines);
    for (lines, 1..) |*l, n| l.* = .{ .line = @intCast(n), .hit_count = @intFromBool(n <= hit) };
    var files = [_]coverage.FileCoverage{.{ .path = "/nonexistent/zig-cov-test/x.zig", .lines = lines, .functions = &.{} }};
    const data: coverage.CoverageData = .{
        .allocator = gpa,
        .files = &files,
        .summary = .{ .lines_found = found, .lines_hit = hit, .functions_found = 0, .functions_hit = 0 },
    };

    const formats = [_]Format{ .summary, .github, .json, .cobertura, .html, .html_pages };
    for (formats, shown) |format, want| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir);
        const out_path = try std.fs.path.join(gpa, &.{ dir, "out" });
        defer gpa.free(out_path);
        var stdout = std.Io.Writer.Allocating.init(gpa);
        defer stdout.deinit();
        const opts: Opts = .{ .format = format, .output = out_path, .color = false };
        var sources: Sources = .init(gpa, io);
        defer sources.deinit();
        _ = try writeReport(gpa, &sources, &stdout.writer, &data, &opts, null, null);

        const file: ?[]u8 = switch (format) {
            .summary, .github => null,
            .html_pages => try tmp.dir.readFileAlloc(io, "out/index.html", gpa, .limited(64 << 20)),
            else => try tmp.dir.readFileAlloc(io, "out", gpa, .limited(64 << 20)),
        };
        defer if (file) |f| gpa.free(f);
        const text = file orelse stdout.written();
        try std.testing.expect(std.mem.indexOf(u8, text, want) != null);
        for (never) |bad| try std.testing.expect(std.mem.indexOf(u8, text, bad) == null);
    }
}

test "no format prints 100% unless every line was covered" {
    try expectShown(99_999, &.{ "100.0% ", "100.0%<", "Coverage 100", "\"line_percent\": 100", "line-rate=\"1.0000\"" }, &.{
        "99.9% (99999/100000)",     "::notice::Coverage 99.9% ",
        "\"line_percent\": 99.99,", "line-rate=\"0.9999\"",
        "<span>99.9%</span>",       "99.9% (99999/100000)</td>",
    });
}

test "no format prints 0% when a line was covered" {
    try expectShown(1, &.{ " 0.0% ", ">0.0%", "Coverage 0.0%", "\"line_percent\": 0.00", "line-rate=\"0.0000\"" }, &.{
        "0.1% (1/100000)",         "::notice::Coverage 0.1% ",
        "\"line_percent\": 0.01,", "line-rate=\"0.0001\"",
        "<span>0.1%</span>",       "0.1% (1/100000)</td>",
    });
}

test "zig-cov's own failure code is distinct from the pass-through codes" {
    try std.testing.expectEqual(@as(u8, 125), exit_error);
    try std.testing.expectEqual(exit_error, Outcome.no_data.exitCode());
    try std.testing.expect(exit_error != exit_below_threshold);
    try std.testing.expectEqual(@as(u8, 0), Outcome.pass.exitCode());
}

test {
    _ = orchestrator;
    _ = resolver;
    _ = test_blocks;
    _ = stale;
    _ = gaps;
}
