//! Integration test for the full zig-cov pipeline.
//!
//! Verifies end-to-end:
//!   1. A real LLVM-instrumented test binary writes a valid .zcov file on exit.
//!   2. DWARF resolution maps PCs to correct source file:line pairs.
//!   3. Line coverage is accurate: executed lines hit, unexecuted lines absent.
//!
//! The sample project under test/sample/ has three functions:
//!   add(a, b)      — tested            → math.zig line 2 HIT
//!   subtract(a, b) — compiled, untested → math.zig line 6 NOT hit, but a MISS
//!                                         (coverable) once analyze() enumerates it
//!   multiply(a, b) — tested            → math.zig line 10 HIT
//!
//! It then measures test/accuracy/, whose sources mark every judged line: a
//! line marked `//@H` ran and must be reported hit, one marked `//@M` never ran
//! and must not be. Those lines pin the cases that address-order attribution
//! got wrong (the code after a `try`, defer/errdefer paths, early returns).
//!
//! Run with: zig build itest

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");

const zcov_format = @import("runtime/zcov_format.zig");
const resolver = @import("dwarf/resolver.zig");
const cfg_binary = @import("cfg/binary.zig");
const Sources = @import("sources.zig").Sources;
const TestAllocator = @import("sources.zig").TestAllocator;
const coverage_mod = @import("coverage.zig");
const lcov = @import("report/lcov.zig");
const json = @import("report/json.zig");
const html = @import("report/html.zig");

// Expected line numbers in test/sample/src/math.zig — must match the file exactly.
const LINE_ADD: u32 = 2; // return a + b;
const LINE_SUBTRACT: u32 = 6; // return a - b;
const LINE_MULTIPLY: u32 = 10; // return a * b;
const LINE_UNTAKEN: u32 = 17; // total += i; a loop body that never runs
const LINE_UNTAKEN_RETURN: u32 = 24; // return 100; a branch body that ends in return

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    std.debug.print("=== zig-cov integration test ===\n", .{});

    var step: u32 = 0;

    // Keep fixtures and child scratch files in the local build cache so a
    // killed run leaves them alongside the other disposable build artifacts.
    const cache_dir = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.cache_dir, gpa);
    defer gpa.free(cache_dir);
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    const zcov_dir = try makeFreshDir(io, cache_dir, &tmp_buf);
    defer std.Io.Dir.deleteTree(.cwd(), io, zcov_dir) catch {};
    // fail() exits without running the defer above; it removes this instead.
    fail_cleanup = .{ .io = io, .dir = zcov_dir };
    try init.environ_map.put("TMPDIR", zcov_dir);

    try checkFunctionCoverage(gpa, io, init.environ_map, zcov_dir);
    std.debug.print("PASS function coverage across LCOV, JSON and HTML\n", .{});
    try checkLoopLines(gpa, io, init.environ_map, zcov_dir);
    std.debug.print("PASS generic functions with loops keep their lines in an optimised build\n", .{});

    // Step 1: build and run the sample project with coverage instrumentation.
    try runWithCoverage(gpa, io, init.environ_map, build_options.sample_dir, zcov_dir, "1", &.{});

    // Step 2: collect .zcov files.
    const zcov_files = try collectZcovFiles(gpa, io, zcov_dir);
    defer {
        for (zcov_files) |f| gpa.free(f);
        gpa.free(zcov_files);
    }

    if (zcov_files.len == 0) {
        std.debug.print("diagnostic: no .zcov in {s}; directory contents:\n", .{zcov_dir});
        if (std.Io.Dir.openDirAbsolute(io, zcov_dir, .{ .iterate = true })) |dir_val| {
            var d = dir_val;
            defer d.close(io);
            var dit = d.iterate();
            var any = false;
            while (dit.next(io) catch null) |entry| {
                std.debug.print("  - {s}\n", .{entry.name});
                any = true;
            }
            if (!any) std.debug.print("  (empty)\n", .{});
        } else |e| std.debug.print("  (could not open dir: {})\n", .{e});
    }
    check(zcov_files.len > 0, "no .zcov files produced — is ZIG_COV_DIR being picked up?");
    step += 1;
    std.debug.print("PASS [{d}] {d} .zcov file(s) produced\n", .{ step, zcov_files.len });

    // Step 3: read each .zcov file, resolve PCs through DWARF.
    var builder = coverage_mod.Builder.init(gpa);
    defer builder.deinit();

    var total_pcs: usize = 0;
    for (zcov_files) |zcov_path| {
        var data = try zcov_format.read(gpa, io, zcov_path);
        defer data.deinit();
        // Use the real pipeline: analyze() expands each executed block across
        // the lines it spans, which is what the reporter consumes.
        var analysis = try analyze(gpa, io, &data);
        defer analysis.deinit();
        total_pcs += analysis.hits.len;
        for (analysis.hits) |loc| {
            if (loc.line == 0) continue;
            try builder.recordHit(loc.file, loc.line);
        }
    }

    check(total_pcs > 0, ".zcov file(s) yielded no covered lines — instrumentation not recording?");
    step += 1;
    std.debug.print("PASS [{d}] {d} covered lines resolved through DWARF\n", .{ step, total_pcs });

    // Step 4: find math.zig in the coverage map.
    // Match the sample's src/math.zig specifically. With the LLVM backend the
    // Zig std library is instrumented too, so a bare "math.zig" suffix would also
    // match lib/std/math.zig; "src/math.zig" discriminates the sample's file.
    const math_key = findFile(&builder, "src/math.zig") orelse {
        fail("no coverage data for math.zig — DWARF resolution produced wrong file names");
    };
    step += 1;
    std.debug.print("PASS [{d}] math.zig present in coverage ({s})\n", .{ step, math_key });

    const line_map = builder.file_map.get(math_key).?;

    // Step 5a: add (line 2) must be hit.
    check(line_map.get(LINE_ADD) != null, "math.zig line 2 (add) expected HIT but absent");
    step += 1;
    std.debug.print("PASS [{d}] math.zig:{d} (add) is hit\n", .{ step, LINE_ADD });

    // Step 5b: multiply (line 10) must be hit.
    check(line_map.get(LINE_MULTIPLY) != null, "math.zig line 10 (multiply) expected HIT but absent");
    step += 1;
    std.debug.print("PASS [{d}] math.zig:{d} (multiply) is hit\n", .{ step, LINE_MULTIPLY });

    // Step 5c: subtract (line 6) must NOT be hit.
    check(line_map.get(LINE_SUBTRACT) == null, "math.zig line 6 (subtract) expected NOT HIT but was recorded");
    step += 1;
    std.debug.print("PASS [{d}] math.zig:{d} (subtract) is correctly absent\n", .{ step, LINE_SUBTRACT });

    // Step 6: hit counts must be positive (not just present).
    const add_hits = line_map.get(LINE_ADD) orelse {
        fail("add absent — unreachable after step 4");
    };
    const mul_hits = line_map.get(LINE_MULTIPLY) orelse {
        fail("multiply absent — unreachable after step 5");
    };
    check(add_hits >= 1, "add hit count must be >= 1");
    check(mul_hits >= 1, "multiply hit count must be >= 1");
    step += 1;
    std.debug.print("PASS [{d}] hit counts are positive (add={d}, multiply={d})\n", .{ step, add_hits, mul_hits });

    // Step 7-8: multi-run merge + ASLR.
    // Build and run the sample a second time, with its own throwaway cache so
    // the run genuinely happens again rather than being served from cache. A
    // fuzz-instrumented test binary cannot be executed standalone (Zig's test
    // runner panics with "fuzz test requires server"), so the second run has to
    // go through the build system too. It writes a new coverage-<pid>.zcov with
    // a different PID and (on macOS) a different ASLR slide; after merging both,
    // each function's hit count must be >= 2.
    try runWithCoverage(gpa, io, init.environ_map, build_options.sample_dir, zcov_dir, "2", &.{});

    const all_zcov = try collectZcovFiles(gpa, io, zcov_dir);
    defer {
        for (all_zcov) |f| gpa.free(f);
        gpa.free(all_zcov);
    }
    check(all_zcov.len >= 2, "expected >= 2 .zcov files after two runs");
    step += 1;
    std.debug.print("PASS [{d}] {d} .zcov files produced across two runs\n", .{ step, all_zcov.len });

    var merged = coverage_mod.Builder.init(gpa);
    defer merged.deinit();
    for (all_zcov) |zcov_path| {
        var d = try zcov_format.read(gpa, io, zcov_path);
        defer d.deinit();
        var a = try analyze(gpa, io, &d);
        defer a.deinit();
        for (a.hits) |loc| {
            if (loc.line == 0) continue;
            try merged.recordHit(loc.file, loc.line);
        }
    }

    const merged_key = findFile(&merged, "src/math.zig") orelse {
        fail("math.zig absent from merged coverage");
    };
    const merged_map = merged.file_map.get(merged_key).?;
    const merged_add = merged_map.get(LINE_ADD) orelse {
        fail("add absent after merge");
    };
    const merged_mul = merged_map.get(LINE_MULTIPLY) orelse {
        fail("multiply absent after merge");
    };
    check(merged_add >= 2, "add hit count must be >= 2 after two runs");
    check(merged_mul >= 2, "multiply hit count must be >= 2 after two runs");
    step += 1;
    std.debug.print("PASS [{d}] merged hit counts >= 2 after two runs (add={d}, multiply={d})\n", .{ step, merged_add, merged_mul });

    // Step 10: coverable-line enumeration (resolver.analyze). subtract() is
    // compiled but never called, so analyze() must surface LINE_SUBTRACT as a
    // MISS (coverable, hit_count 0) — not absent — while add/multiply are hits.
    var cov = coverage_mod.Builder.init(gpa);
    defer cov.deinit();
    {
        var d = try zcov_format.read(gpa, io, all_zcov[0]);
        defer d.deinit();
        var analysis = try analyze(gpa, io, &d);
        defer analysis.deinit();
        for (analysis.coverable) |loc| {
            if (loc.line == 0) continue;
            try cov.recordCoverable(loc.file, loc.line);
        }
        for (analysis.hits) |loc| {
            if (loc.line == 0) continue;
            try cov.recordHit(loc.file, loc.line);
        }
    }
    const cov_key = findFile(&cov, "src/math.zig") orelse {
        fail("math.zig absent from analyze coverage");
    };
    const cov_map = cov.file_map.get(cov_key).?;
    const cov_sub = cov_map.get(LINE_SUBTRACT) orelse {
        fail("subtract must be a coverable MISS, but is absent — coverable enumeration failed");
    };
    check(cov_sub == 0, "subtract must be a miss (coverable, hit_count 0)");
    const cov_add = cov_map.get(LINE_ADD) orelse {
        fail("add absent from analyze coverage");
    };
    const cov_mul = cov_map.get(LINE_MULTIPLY) orelse {
        fail("multiply absent from analyze coverage");
    };
    check(cov_add >= 1, "add must be hit in analyze coverage");
    check(cov_mul >= 1, "multiply must be hit in analyze coverage");
    step += 1;
    std.debug.print("PASS [{d}] analyze() enumerates coverable lines: subtract is a MISS, add={d}, multiply={d}\n", .{ step, cov_add, cov_mul });

    // Step 11: a branch body that never runs must never be reported as covered.
    // The compiler places no coverage point inside it, so without evidence the
    // reporter has to decline the claim rather than inherit the enclosing code.
    const untaken = cov_map.get(LINE_UNTAKEN) orelse {
        fail("sumTo's loop body is absent — it should be a coverable miss");
    };
    check(untaken == 0, "a loop body that never runs must not be reported covered");

    // The same for a branch whose body ends in `return`. The compiler attributes
    // the point that resumes after the `if` to the body's last line, so this only
    // comes out right by reading the entry counter on the body's opening line.
    const untaken_ret = cov_map.get(LINE_UNTAKEN_RETURN) orelse {
        fail("clamp's untaken branch is absent — it should be a coverable miss");
    };
    check(untaken_ret == 0, "a never-taken branch ending in return must not be reported covered");
    step += 1;
    std.debug.print("PASS [{d}] never-executed branch bodies are misses, not false positives\n", .{step});

    // Step 12: every path the resolver hands out is absolute, and no line lies
    // past the end of its file. On Linux the std and compiler_rt compile units
    // use relative directory entries (`std`, `compiler_rt`), which used to come
    // out relative and be counted as project files. And Zig's inline-call debug
    // info puts rows such as root.zig:58 into the 28-line root.zig.
    {
        var d = try zcov_format.read(gpa, io, all_zcov[0]);
        defer d.deinit();
        var analysis = try analyze(gpa, io, &d);
        defer analysis.deinit();
        const sample_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.sample_dir, gpa);
        defer gpa.free(sample_abs);
        for ([_][]const resolver.ResolvedLocation{ analysis.coverable, analysis.hits }) |locs| {
            for (locs) |loc| {
                if (!std.fs.path.isAbsolute(loc.file)) {
                    std.debug.print("relative path from the resolver: {s}:{d}\n", .{ loc.file, loc.line });
                    fail("the resolver returned a relative path; comp_dir was not applied");
                }
                if (!std.mem.startsWith(u8, loc.file, sample_abs)) continue;
                const lines = try lineCount(gpa, io, loc.file);
                if (loc.line > lines) {
                    std.debug.print("{s}:{d} but the file has {d} lines\n", .{ loc.file, loc.line, lines });
                    fail("a line past the end of its file was reported");
                }
            }
        }
    }
    step += 1;
    std.debug.print("PASS [{d}] resolver paths are absolute and no line is past the end of its file\n", .{step});

    // The CLI looks for zig-cov-rt.o next to itself, so put the two together.
    const cli = try installCli(gpa, io, zcov_dir);
    defer gpa.free(cli);

    // Step 13: the CLI's default filter keeps the sample's own files only.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "sample.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.sample_dir, lcov_path);
        check(code == 0, "zig-cov test on the sample exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        for (report.files.items) |f| {
            const ok = std.mem.eql(u8, f, "src/math.zig") or std.mem.eql(u8, f, "src/root.zig");
            if (!ok) {
                std.debug.print("unexpected file in the sample report: {s}\n", .{f});
                fail("the sample report holds files from outside the project");
            }
        }
        check(report.files.items.len == 2, "the sample report should hold exactly src/math.zig and src/root.zig");
    }
    step += 1;
    std.debug.print("PASS [{d}] the sample report holds only the project's two files\n", .{step});

    // Step 14: failing and crashing tests still produce a report, the panicking
    // process keeps its coverage, and the failure is passed on.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "failing.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.failing_dir, lcov_path);
        check(code != 0, "zig-cov test must exit non-zero when tests fail");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const passing = report.hits("src/root.zig", 7) orelse fail("failing project: line 7 missing from the report");
        const before_panic = report.hits("src/root.zig", 11) orelse fail("failing project: line 11 missing from the report");
        const never = report.hits("src/root.zig", 15) orelse fail("failing project: line 15 missing from the report");
        check(passing > 0, "a line run by a passing test must be hit");
        check(before_panic > 0, "a line run only by the test that panicked must be hit (SIGABRT handler)");
        check(never == 0, "a function that is never called must be a miss");
    }
    step += 1;
    std.debug.print("PASS [{d}] failing and panicking tests still produce a report and a non-zero exit\n", .{step});

    // Steps 15-16: every marked line in test/accuracy/ comes out as marked,
    // in a Debug and in an optimised build.
    for ([_][]const u8{ "Debug", "ReleaseSafe" }) |mode| {
        const marked = try checkAccuracy(gpa, io, init.environ_map, zcov_dir, mode, null);
        step += 1;
        std.debug.print("PASS [{d}] all {d} marked lines in test/accuracy are reported as marked ({s})\n", .{ step, marked, mode });
    }
    // Zig 0.18 no longer accepts the AArch64 `generic` CPU. Disable LSE on
    // the baseline CPU to exercise the counter retry loop on macOS and Linux.
    // Zig's compiler_rt does not build for x86-64 `generic`.
    {
        const cpu = if (builtin.cpu.arch == .aarch64) "baseline-lse" else "baseline";
        const marked = try checkAccuracy(gpa, io, init.environ_map, zcov_dir, "Debug", cpu);
        step += 1;
        std.debug.print("PASS [{d}] all {d} marked lines in test/accuracy/src/cpu.zig are reported as marked (Debug, -Dcpu={s})\n", .{ step, marked, cpu });
    }

    // Whether a binary was optimised shows in its code, and the root module's
    // mode decides it for all modules.
    for ([_][]const u8{ "Debug", "ReleaseSafe" }) |mode| {
        for ([_][]const u8{ "Debug", "ReleaseSafe" }) |lib_mode| try checkOptimised(gpa, io, init.environ_map, zcov_dir, mode, lib_mode);
    }
    step += 1;
    std.debug.print("PASS [{d}] an optimised binary is told from its code, whatever the mode of a module other than the root\n", .{step});

    // No line after the point where a process stopped is reported as run.
    for ([_][]const u8{ "Debug", "ReleaseSafe" }) |mode| {
        try checkStops(gpa, io, init.environ_map, cli, zcov_dir, mode);
        step += 1;
        std.debug.print("PASS [{d}] no line after the point where a process stopped is run ({s})\n", .{ step, mode });
    }

    // An optimised build is noted as approximate, with the wrapper
    // (shared-module) and with the manual setup (accuracy); a Debug one is not.
    for ([_][]const u8{ build_options.shared_module_dir, build_options.accuracy_dir }) |dir| {
        for ([_][]const u8{ "Debug", "ReleaseSafe" }) |mode| {
            const optimised = !std.mem.eql(u8, mode, "Debug");
            check(try notesOptimised(gpa, io, init.environ_map, cli, dir, mode) == optimised, "the note about approximate line figures is for optimised builds only");
        }
    }
    step += 1;
    std.debug.print("PASS [{d}] an optimised build is noted as having approximate line figures\n", .{step});

    // Step 17: a project with nothing added to its build.zig is measured by
    // `zig-cov test` alone. It has two test binaries; both must be instrumented,
    // and the wrapper build script zig-cov writes into the project must be gone
    // afterwards.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "zero-setup.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.zero_setup_dir, lcov_path);
        check(code == 0, "zig-cov test on the zero-setup project exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const double = report.hits("src/lib.zig", 2) orelse fail("zero-setup: lib.zig:2 (double) missing from the report");
        const halve = report.hits("src/lib.zig", 6) orelse fail("zero-setup: lib.zig:6 (halve) missing from the report");
        const answer = report.hits("src/app.zig", 2) orelse fail("zero-setup: app.zig:2 (answer) missing; second test binary not measured?");
        check(double > 0, "zero-setup: double() was tested and must be hit");
        check(halve == 0, "zero-setup: halve() is never called and must be a miss");
        check(answer > 0, "zero-setup: answer() was tested and must be hit");

        check(!try wrapperPresent(io, build_options.zero_setup_dir), "zero-setup: the wrapper build script was left in the project");
    }
    step += 1;
    std.debug.print("PASS [{d}] a project with no build.zig setup is measured, both test binaries included\n", .{step});

    // Step 18: a project directory zig-cov cannot write to gets no wrapper, and
    // its own build.zig is run as before. A copy of the sample (which has the
    // manual setup) is made read-only and must still be measured.
    readonly: {
        const ro_dir = try std.fs.path.join(gpa, &.{ zcov_dir, "readonly" });
        defer gpa.free(ro_dir);
        try copyProject(gpa, io, build_options.sample_dir, ro_dir, &.{ "build.zig", "src/math.zig", "src/root.zig" });
        const cwd = std.Io.Dir.cwd();
        // Iterable, so Linux opens a real descriptor rather than an O_PATH one,
        // which fchmod rejects.
        var dir = try cwd.openDir(io, ro_dir, .{ .iterate = true });
        defer dir.close(io);
        try dir.setPermissions(io, .fromMode(0o555));
        // Writable again afterwards, so the scratch directory can be deleted.
        defer dir.setPermissions(io, .fromMode(0o755)) catch {};

        // Root ignores directory permissions; then there is nothing to test.
        if (dir.createFile(io, "probe", .{})) |f| {
            f.close(io);
            dir.deleteFile(io, "probe") catch {};
            std.debug.print("SKIP [{d}] read-only fallback: directory permissions are not enforced (running as root?)\n", .{step + 1});
            break :readonly;
        } else |_| {}

        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "readonly.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, ro_dir, lcov_path);
        check(code == 0, "zig-cov test on a read-only project with the manual setup exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const add = report.hits("src/math.zig", LINE_ADD) orelse fail("read-only: math.zig add() missing from the report");
        check(add > 0, "read-only: add() was tested and must be hit");
        step += 1;
        std.debug.print("PASS [{d}] a read-only project with the manual setup falls back to its own build.zig\n", .{step});
    }

    // Step 19: Ctrl-C while the build runs must not leave the wrapper behind,
    // and zig-cov must still die of SIGINT. The signal goes to the whole
    // process group, as a terminal sends it.
    {
        const term = try interruptCli(gpa, io, init.environ_map, cli, build_options.zero_setup_dir, zcov_dir);
        switch (term) {
            .signal => |sig| check(sig == .INT, "an interrupted zig-cov must die of SIGINT"),
            else => {
                std.debug.print("interrupted zig-cov ended with {any}\n", .{term});
                fail("an interrupted zig-cov must die of SIGINT");
            },
        }
        check(!try wrapperPresent(io, build_options.zero_setup_dir), "Ctrl-C left the wrapper build script in the project");
    }
    step += 1;
    std.debug.print("PASS [{d}] Ctrl-C removes the wrapper build script and the temp dir and still ends zig-cov with SIGINT\n", .{step});

    // Step 20: one test binary failing must not cost the coverage of another.
    // Ordering the run steps in the build graph would skip every run after a
    // failure ("transitive failure"); the runtime's lock does not.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "mixed.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.mixed_dir, lcov_path);
        check(code != 0, "zig-cov test must exit non-zero when one test binary fails");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const failing = report.hits("src/fails.zig", 2) orelse fail("mixed: fails.zig is missing from the report");
        const passing = report.hits("src/passes.zig", 2) orelse fail("mixed: passes.zig is missing; did the failure stop the other binary?");
        check(failing > 0, "mixed: the failing binary's code ran and must be hit");
        check(passing > 0, "mixed: the passing binary's code ran and must be hit");
    }
    step += 1;
    std.debug.print("PASS [{d}] a failing test binary does not stop another from being measured\n", .{step});

    // Step 21: a module shared between an exe, the exe's tests and a library's
    // tests (the `zig init` layout). Each test binary gets the runtime once,
    // and the exe, built and run in the same `zig build`, is left alone.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "shared-module.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.shared_module_dir, lcov_path);
        check(code == 0, "zig-cov test on the shared-module project exited non-zero (duplicate runtime symbols?)");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const add = report.hits("src/root.zig", 2) orelse fail("shared-module: root.zig:2 missing from the report");
        const twice = report.hits("src/main.zig", 8) orelse fail("shared-module: main.zig:8 missing; exe tests not measured?");
        check(add > 0 and twice > 0, "shared-module: both test binaries' code must be hit");
    }
    step += 1;
    std.debug.print("PASS [{d}] a module shared by an exe and two test binaries links once per test and leaves the exe alone\n", .{step});

    // Functions of several test binaries are matched up without ever counting
    // one that did not run.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "two-binaries.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.two_binaries_dir, lcov_path);
        check(code == 0, "zig-cov test on the two-binaries project exited non-zero");
        const text = try std.Io.Dir.cwd().readFileAlloc(io, lcov_path, gpa, .limited(1024 * 1024));
        defer gpa.free(text);
        const generics = lcovRecord(text, "src/g.zig");
        check(contains(generics, "FNF:3\nFNH:2\n"), "two-binaries: expected pick once and two instances of val, one of them missed");
        check(contains(generics, "FNDA:1,g.pick\n"), "two-binaries: the instance both binaries run must be listed once");
        check(std.mem.count(u8, generics, "FNDA:0,g.val") == 1 and std.mem.count(u8, generics, "FNDA:1,g.val") == 1, "two-binaries: the instance that never ran must stay a miss");
        const local = lcovRecord(text, "src/local.zig");
        for ([_][]const u8{ "local.Wrap.Helper.get", "local.pass.S.add" }) |name| {
            var ran: [64]u8 = undefined;
            var missed: [64]u8 = undefined;
            check(contains(local, try std.fmt.bufPrint(&ran, "FNDA:1,{s}\n", .{name})) and
                contains(local, try std.fmt.bufPrint(&missed, "FNDA:0,{s}#2\n", .{name})), "two-binaries: a local type's function that never ran was hidden by another binary's");
        }
        check(std.mem.count(u8, local, "Wrap.Plain.one") == 2, "two-binaries: a local type that captures nothing has one function");
        const shared = lcovRecord(text, "src/sub/x.zig");
        check(std.mem.count(u8, shared, "x.foo\n") == 2 and !contains(shared, "sub.x.foo"), "two-binaries: a function under two module paths must be listed once");
    }
    step += 1;
    std.debug.print("PASS [{d}] functions shared by test binaries are counted once and no miss is lost\n", .{step});

    // Step 22: a build.zig with the optional setup that calls b.lazyImport is
    // run directly; under the wrapper it would not compile.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "lazy-import.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.lazy_import_dir, lcov_path);
        check(code == 0, "zig-cov test on a project using b.lazyImport exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const hits = report.hits("src/root.zig", 4) orelse fail("lazy-import: root.zig:4 missing from the report");
        check(hits > 0, "lazy-import: the tested function must be hit");
    }
    step += 1;
    std.debug.print("PASS [{d}] a build.zig using b.lazyImport with the optional setup is measured\n", .{step});

    // Step 23: a test matrix with a target that cannot run here. Only the host
    // build is instrumented; the foreign one still links and is skipped.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "foreign-target.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.foreign_target_dir, lcov_path);
        check(code == 0, "zig-cov test on a project with a foreign-target test exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const hits = report.hits("src/root.zig", 2) orelse fail("foreign-target: root.zig:2 missing from the report");
        check(hits > 0, "foreign-target: the native tests' code must be hit");
    }
    step += 1;
    std.debug.print("PASS [{d}] a foreign-target test is left uninstrumented and the native one is measured\n", .{step});

    // Step 24: a SIGHUP that was ignored when zig-cov started (nohup) stays
    // ignored: the run finishes, reports and removes its wrapper.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "hup.lcov" });
        defer gpa.free(lcov_path);
        const term = try hangUpCli(gpa, io, init.environ_map, cli, build_options.zero_setup_dir, lcov_path);
        switch (term) {
            .exited => |c| check(c == 0, "zig-cov with SIGHUP ignored must still succeed"),
            else => {
                std.debug.print("zig-cov with SIGHUP ignored ended with {any}\n", .{term});
                fail("zig-cov with SIGHUP ignored must not be killed by SIGHUP");
            },
        }
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const hits = report.hits("src/lib.zig", 2) orelse fail("hup: lib.zig:2 missing from the report");
        check(hits > 0, "hup: the tested function must be hit");
        check(!try wrapperPresent(io, build_options.zero_setup_dir), "hup: the wrapper build script was left in the project");
    }
    step += 1;
    std.debug.print("PASS [{d}] SIGHUP ignored on entry stays ignored; the run reports and cleans up\n", .{step});

    // Step 25: test root modules reached again through their own imports: a
    // self-import, two modules importing each other (each a test root), and a
    // third test whose root imports one of them. Each test copies the whole
    // cycle, so no compile holds a file twice or links the runtime twice.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "import-cycle.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.import_cycle_dir, lcov_path);
        check(code == 0, "zig-cov test on the import-cycle project exited non-zero (file exists in two modules?)");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const lines = [_]struct { []const u8, u32 }{
            .{ "src/self.zig", 3 },
            .{ "src/lib.zig", 3 },
            .{ "src/lib.zig", 6 },
            .{ "src/helper.zig", 3 },
            .{ "src/app.zig", 3 },
        };
        for (lines) |l| {
            const hits = report.hits(l[0], l[1]) orelse {
                std.debug.print("import-cycle: {s}:{d} missing from the report\n", .{ l[0], l[1] });
                fail("import-cycle: a tested line is missing from the report");
            };
            if (hits == 0) std.debug.print("import-cycle: {s}:{d} not hit\n", .{ l[0], l[1] });
            check(hits > 0, "import-cycle: every tested line must be hit");
        }
    }
    step += 1;
    std.debug.print("PASS [{d}] self-importing and cyclic test root modules are measured\n", .{step});

    // Step 26: C sources in a test's root module and in a module it imports,
    // which imports a plain Zig module the root imports too. The C is
    // compiled without instrumentation; every Zig module is measured, the
    // plain one included (it used to inherit `fuzz = false` from the C
    // module and drop out of the report). An exe importing the C module is
    // built and run by the same test step, uninstrumented.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "c-source.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.c_source_dir, lcov_path);
        check(code == 0, "zig-cov test on a project with C sources exited non-zero (undefined __sanitizer_cov_trace_*, or the exe failed?)");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        const lines = [_]struct { []const u8, u32 }{
            .{ "src/root.zig", 5 },
            .{ "src/dep.zig", 4 },
            .{ "src/plain.zig", 2 },
        };
        for (lines) |l| {
            const hits = report.hits(l[0], l[1]) orelse {
                std.debug.print("c-source: {s}:{d} missing from the report\n", .{ l[0], l[1] });
                fail("c-source: a Zig line run by the test is missing from the report");
            };
            if (hits == 0) std.debug.print("c-source: {s}:{d} not hit\n", .{ l[0], l[1] });
            check(hits > 0, "c-source: every Zig line run by the test must be hit");
        }
    }
    step += 1;
    std.debug.print("PASS [{d}] C sources build uninstrumented and every Zig module around them is measured\n", .{step});

    try checkExcludeTests(gpa, io, init.environ_map, cli, zcov_dir);
    step += 1;
    std.debug.print("PASS [{d}] --exclude-tests leaves test blocks out of the report and --fail-under\n", .{step});

    // A test binary run by path keeps its coverage under a cleared
    // environment, another step's environment is left alone, and a
    // ReleaseSmall test keeps its debug info.
    {
        const lcov_path = try std.fs.path.join(gpa, &.{ zcov_dir, "wrapper-env.lcov" });
        defer gpa.free(lcov_path);
        const code = try runCli(gpa, io, init.environ_map, cli, build_options.wrapper_env_dir, lcov_path);
        check(code == 0, "zig-cov test on the wrapper-env project exited non-zero");
        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        for ([_][]const u8{ "src/modes.zig", "src/by_path.zig" }) |file| {
            const hits = report.hits(file, 2) orelse fail("wrapper-env: a tested file is missing from the report");
            check(hits > 0, "wrapper-env: the tested function must be hit");
        }
    }
    step += 1;
    std.debug.print("PASS [{d}] cleared environments and release test binaries are handled\n", .{step});

    try checkLostCaptures(gpa, io, init.environ_map, cli, zcov_dir);
    step += 1;
    std.debug.print("PASS [{d}] lost coverage is kept or reported, and fails --fail-under\n", .{step});

    try checkReportArgs(gpa, io, cli, zcov_dir, zcov_files[0]);
    step += 1;
    std.debug.print("PASS [{d}] report takes relative paths and reports input errors\n", .{step});

    try checkStatus(gpa, io, init.environ_map, cli, zcov_dir);
    step += 1;
    std.debug.print("PASS [{d}] --status-file and --fail-under say when another target went unmeasured or unchecked\n", .{step});

    try checkReportStatus(gpa, io, cli, zcov_dir, zcov_files[0]);
    try checkStaleCaptures(gpa, io, init.environ_map, cli, zcov_dir);
    step += 1;
    std.debug.print("PASS [{d}] report says completeness is unknown, and counts what it cannot read\n", .{step});

    try checkGeneratedSources(gpa, io, init.environ_map, cli, zcov_dir);
    step += 1;
    std.debug.print("PASS [{d}] report keeps captures of generated sources, and says how to recover from rewritten ones\n", .{step});

    std.debug.print("=== all {d} integration tests passed ===\n", .{step});
}

/// Run the two projects that lose coverage, each with a threshold the figures
/// that remain would meet.
fn checkLostCaptures(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    temp_dir: []const u8,
) !void {
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();
    // A cache directory of the user's must not hide the other-target list.
    const cache_dir = try std.fs.path.join(gpa, &.{ temp_dir, "user-cache" });
    defer gpa.free(cache_dir);

    for ([_][]const u8{ build_options.lost_captures_dir, build_options.manual_lost_dir }, [_]bool{ false, true }) |dir_path, manual| {
        const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{dir_path});
        defer gpa.free(project_arg);
        // With the manual setup, also give the build arguments of its own.
        const argv = [_][]const u8{ cli, "test", "--format=lcov", "--fail-under=1", project_arg, "--", "--cache-dir", cache_dir };
        const result = try std.process.run(gpa, io, .{
            .argv = argv[0..if (manual) argv.len else argv.len - 3],
            .environ_map = &env,
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        std.debug.print("[zig-cov stderr]\n{s}\n", .{result.stderr});

        // Coverage the cleared run step wrote into the project.
        var strays: usize = 0;
        var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!std.mem.endsWith(u8, entry.name, ".zcov")) continue;
            strays += 1;
            try dir.deleteFile(io, entry.name);
        }

        check(result.term == .exited and result.term.exited == 1, "lost captures: --fail-under must fail");
        if (manual) {
            check(strays == 1 and contains(result.stderr, "wrote coverage outside"), "manual setup: the capture in the project must be reported");
            check(contains(result.stderr, "zig-cov: not measuring 1 test compile(s)"), "manual setup: the other-target test must be listed");
            check(contains(result.stdout, "kept.zig"), "manual setup: the other capture must be reported");
        } else {
            check(strays == 0 and contains(result.stdout, "cleared.zig"), "a cleared environment must not lose coverage");
            check(contains(result.stderr, "no debug info"), "a test binary without debug info must be reported");
            check(contains(result.stderr, "1 test process(es) could not write their coverage"), "a capture that cannot be written must be reported");
            check(contains(result.stderr, "not known to be complete (2 gap(s)"), "a capture that cannot be written must count as lost");
        }
    }
}

const Status = struct {
    version: u32,
    complete: bool,
    tests_exit_code: ?u8,
    gaps: []const struct { kind: []const u8, class: []const u8, detail: []const u8 },

    fn has(status: Status, kind: []const u8) bool {
        for (status.gaps) |gap| {
            if (std.mem.eql(u8, gap.kind, kind)) return true;
        }
        return false;
    }
};

fn readStatus(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !std.json.Parsed(Status) {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20));
    defer gpa.free(text);
    return std.json.parseFromSlice(Status, gpa, text, .{ .allocate = .alloc_always });
}

/// Known and unchecked foreign targets, including a fuzz-enabled foreign
/// test in an ordinary manual setup and the same build with only host tests.
fn checkStatus(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    temp_dir: []const u8,
) !void {
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();
    const cwd = std.Io.Dir.cwd();

    const read_only = try std.fs.path.join(gpa, &.{ temp_dir, "manual-foreign-ro" });
    defer gpa.free(read_only);
    try copyProject(gpa, io, build_options.manual_foreign_dir, read_only, &.{ "build.zig", "src/root.zig" });
    var ro = try cwd.openDir(io, read_only, .{ .iterate = true });
    defer ro.close(io);
    try ro.setPermissions(io, .fromMode(0o555));
    defer ro.setPermissions(io, .fromMode(0o755)) catch {};

    const Case = struct {
        name: []const u8,
        dir: []const u8,
        build_arg: ?[]const u8 = null,
        gap: ?[]const u8,
        foreign_name: ?[]const u8 = null,
    };
    for ([_]Case{
        .{ .name = "read-only", .dir = read_only, .gap = "targets_unchecked" },
        .{ .name = "lazy-options", .dir = build_options.lazy_options_dir, .gap = "targets_unchecked" },
        .{ .name = "named-step", .dir = build_options.named_step_dir, .build_arg = "matrix", .gap = "foreign_target" },
        // The same project with nothing left out.
        .{ .name = "complete", .dir = build_options.named_step_dir, .gap = null },
        .{ .name = "manual-foreign", .dir = build_options.manual_foreign_dir, .gap = "foreign_target", .foreign_name = "foreign-fuzz (" },
        .{ .name = "manual-native", .dir = build_options.manual_foreign_dir, .build_arg = "-Dcross=false", .gap = null },
    }) |case| {
        // Root writes to a read-only directory, so the wrapper is written.
        if (std.mem.eql(u8, case.name, "read-only") and std.c.getuid() == 0) continue;
        const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{case.dir});
        defer gpa.free(project_arg);
        const status_path = try std.fmt.allocPrint(gpa, "{s}/{s}.status.json", .{ temp_dir, case.name });
        defer gpa.free(status_path);
        const status_arg = try std.fmt.allocPrint(gpa, "--status-file={s}", .{status_path});
        defer gpa.free(status_arg);
        const args = [_][]const u8{ cli, "test", "--format=lcov", "--fail-under=1", project_arg, status_arg, "--", "-j4", case.build_arg orelse "" };
        const argv = args[0 .. args.len - @intFromBool(case.build_arg == null)];
        const result = try std.process.run(gpa, io, .{ .argv = argv, .environ_map = &env });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        std.debug.print("[zig-cov stderr, {s}]\n{s}\n", .{ case.name, result.stderr });

        const status = try readStatus(gpa, io, status_path);
        defer status.deinit();
        check(status.value.version == 1 and status.value.tests_exit_code == 0, "status: the tests passed");
        if (case.foreign_name) |name| {
            check(contains(result.stderr, "zig-cov: not measuring 1 test compile(s)") and
                contains(result.stderr, name), "status: the fuzz-enabled foreign test must be listed");
        }
        if (case.gap) |gap| {
            check(result.term == .exited and result.term.exited == 1, "status: --fail-under must fail on an incomplete run");
            check(!status.value.complete and status.value.has(gap), "status: the gap is missing from the status file");
            continue;
        }
        check(result.term == .exited and result.term.exited == 0, "status: a complete run must meet the threshold");
        check(status.value.complete and status.value.gaps.len == 0, "status: a complete run has no gap");
        check(!contains(result.stderr, "zig-cov: not measuring "), "status: a complete run must have no foreign target warning");

        // A file already there could be an earlier run's.
        const again = try std.process.run(gpa, io, .{ .argv = argv, .environ_map = &env });
        defer gpa.free(again.stdout);
        defer gpa.free(again.stderr);
        check(again.term == .exited and again.term.exited == 125, "status: an existing status file must be refused");
    }

    // With a --cache-dir of the user's own, the second run must still run the
    // tests rather than find them cached there.
    const user_cache = try std.fs.path.join(gpa, &.{ temp_dir, "status-user-cache" });
    defer gpa.free(user_cache);
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{build_options.named_step_dir});
    defer gpa.free(project_arg);
    for ([_][]const u8{ "cache-1", "cache-2" }) |name| {
        const status_path = try std.fmt.allocPrint(gpa, "{s}/{s}.status.json", .{ temp_dir, name });
        defer gpa.free(status_path);
        const status_arg = try std.fmt.allocPrint(gpa, "--status-file={s}", .{status_path});
        defer gpa.free(status_arg);
        const argv = [_][]const u8{ cli, "test", "--format=lcov", "--fail-under=1", project_arg, status_arg, "--", "--cache-dir", user_cache };
        const result = try std.process.run(gpa, io, .{ .argv = &argv, .environ_map = &env });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        std.debug.print("[zig-cov stderr, {s}]\n{s}\n", .{ name, result.stderr });
        check(result.term == .exited and result.term.exited == 0, "status: a user's --cache-dir must not leave tests unrun");
        check(contains(result.stdout, "root.zig"), "status: the tests' coverage must be reported");
        const status = try readStatus(gpa, io, status_path);
        defer status.deinit();
        check(status.value.complete, "status: the run must be complete");
    }

    // A status file that could not be written is refused before the tests run.
    const no_parent = try std.fmt.allocPrint(gpa, "--status-file={s}/missing/status.json", .{temp_dir});
    defer gpa.free(no_parent);
    for ([_][]const u8{ "--status-file=", no_parent }) |status_arg| {
        const argv = [_][]const u8{ cli, "test", project_arg, status_arg };
        const result = try std.process.run(gpa, io, .{ .argv = &argv, .environ_map = &env });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        check(result.term == .exited and result.term.exited == 125, "status: an unusable path must be refused");
        check(!contains(result.stderr, "running tests"), "status: an unusable path must be refused before the tests");
    }
}

/// `report` on the sample's capture: whole, then, on Linux, with one of the
/// binary's line tables damaged.
fn checkReportStatus(
    gpa: std.mem.Allocator,
    io: std.Io,
    cli: []const u8,
    temp_dir: []const u8,
    zcov_path: []const u8,
) !void {
    var data = try zcov_format.read(gpa, io, zcov_path);
    defer data.deinit();
    const status_path = try std.fs.path.join(gpa, &.{ temp_dir, "report.status.json" });
    defer gpa.free(status_path);
    const status_arg = try std.fmt.allocPrint(gpa, "--status-file={s}", .{status_path});
    defer gpa.free(status_arg);
    const project = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.sample_dir, gpa);
    defer gpa.free(project);
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project});
    defer gpa.free(project_arg);
    const argv = [_][]const u8{ cli, "report", "--fail-under=1", project_arg, status_arg, zcov_path };

    {
        const result = try std.process.run(gpa, io, .{ .argv = &argv });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        check(result.term == .exited and result.term.exited == 0, "report: a threshold on whole files must pass");
        check(contains(result.stderr, "report cannot tell whether"), "report: must say completeness is unknown");
        const status = try readStatus(gpa, io, status_path);
        defer status.deinit();
        check(!status.value.complete and status.value.tests_exit_code == null, "report: completeness is unknown");
        check(status.value.gaps.len == 1 and status.value.has("completeness_unknown"), "report: unexpected gaps");
    }

    if (builtin.os.tag != .linux) return;
    const cwd = std.Io.Dir.cwd();
    const original = try cwd.readFileAlloc(io, data.bin_path, gpa, .limited(256 << 20));
    defer gpa.free(original);
    // `report` leaves out a capture older than its binary.
    const built = (try cwd.statFile(io, data.bin_path, .{})).mtime;
    defer {
        cwd.writeFile(io, .{ .sub_path = data.bin_path, .data = original }) catch {};
        setModified(io, data.bin_path, built) catch {};
    }
    const damaged = try gpa.dupe(u8, original);
    defer gpa.free(damaged);

    // One unit at a time: damaging the one the tests are in leaves no line to
    // report at all, which is the failure to read a capture instead.
    const lines = debugLine(original);
    var offset: usize = 0;
    while (offset < lines.len) {
        const length = std.mem.readInt(u32, lines[offset..][0..4], .little);
        const version = @intFromPtr(lines.ptr) - @intFromPtr(original.ptr) + offset + 4;
        offset += 4 + length;
        std.mem.writeInt(u16, damaged[version..][0..2], 0xff, .little);
        defer @memcpy(damaged[version..][0..2], original[version..][0..2]);
        try cwd.writeFile(io, .{ .sub_path = data.bin_path, .data = damaged });
        try setModified(io, data.bin_path, built);

        try cwd.deleteFile(io, status_path);
        const result = try std.process.run(gpa, io, .{ .argv = &argv });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        const status = try readStatus(gpa, io, status_path);
        defer status.deinit();
        if (!status.value.has("unreadable_line_table")) continue;
        check(result.term == .exited and result.term.exited == 1, "report: an unreadable line table must fail --fail-under");
        return;
    }
    fail("report: no damaged line table was reported");
}

/// The analysis of one capture, all of whose sources have to parse.
fn analyze(gpa: std.mem.Allocator, io: std.Io, data: *const zcov_format.ZcovData) !resolver.Analysis {
    var unparsed: std.BufSet = .init(gpa);
    defer unparsed.deinit();
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    const analysis = try resolver.analyze(gpa, &sources, data.bin_path, data.slide, data.pcs, data.counts, data.stops, &unparsed);
    check(unparsed.count() == 0, "a source of a test binary does not parse");
    return analysis;
}

fn setModified(io: std.Io, path: []const u8, time: std.Io.Timestamp) !void {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
}

/// `report` on captures of one copy of the sample: of two test binaries built
/// from the same sources, then with one left from before an edit, with a binary
/// replaced after its capture, and with a source gone.
fn checkStaleCaptures(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    temp_dir: []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    const project = try std.fs.path.join(arena, &.{ temp_dir, "stale" });
    try copyProject(gpa, io, build_options.sample_dir, project, &.{ "build.zig", "src/math.zig", "src/root.zig" });
    const project_arg = try std.fmt.allocPrint(arena, "--project={s}", .{project});

    var captures: [3][]const u8 = undefined;
    for (&captures, [_][]const u8{ "first", "second", "edited" }, 0..) |*capture, tag, i| {
        if (i == 2) {
            const math = try std.fs.path.join(arena, &.{ project, "src/math.zig" });
            const source = try cwd.readFileAlloc(io, math, arena, .limited(1 << 20));
            try cwd.writeFile(io, .{ .sub_path = math, .data = try std.mem.concat(arena, u8, &.{ "// edited\n", source }) });
        }
        const out = try std.fs.path.join(arena, &.{ temp_dir, try std.fmt.allocPrint(arena, "stale-{s}", .{tag}) });
        try cwd.createDirPath(io, out);
        try runWithCoverage(gpa, io, parent_env, project, out, tag, &.{});
        const found = try collectZcovFiles(arena, io, out);
        check(found.len == 1, "stale: expected one capture per run");
        capture.* = found[0];
        if (i == 1) {
            const result = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--fail-under=1", project_arg, captures[0], captures[1] } });
            check(result.term == .exited and result.term.exited == 0, "stale: two test binaries of the same sources must merge");
            check(!contains(result.stderr, "leaving out"), "stale: nothing to leave out before the edit");
        }
    }

    const mixed = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--format=lcov", "--fail-under=1", project_arg, captures[0], captures[2] } });
    check(mixed.term == .exited and mixed.term.exited == 1, "stale: a capture from before an edit must fail --fail-under");
    check(contains(mixed.stderr, "math.zig changed after its test binary was built"), "stale: the edited source must be named");
    const alone = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--format=lcov", project_arg, captures[2] } });
    check(std.mem.eql(u8, mixed.stdout, alone.stdout), "stale: nothing of the old capture must reach the report");
    const old_only = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", project_arg, captures[0] } });
    check(old_only.term == .exited and old_only.term.exited == 125, "stale: with every capture left out there is nothing to report");

    const fresh = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--fail-under=1", project_arg, captures[2] } });
    check(fresh.term == .exited and fresh.term.exited == 0, "stale: the capture of the current sources must pass");

    // As a rebuild at the same path leaves it: the binary newer than the capture.
    var data = try zcov_format.read(gpa, io, captures[2]);
    defer data.deinit();
    const built = (try cwd.statFile(io, data.bin_path, .{})).mtime;
    const written = (try cwd.statFile(io, captures[2], .{})).mtime;
    try setModified(io, data.bin_path, .{ .nanoseconds = written.nanoseconds + std.time.ns_per_s });
    const replaced = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", project_arg, captures[2] } });
    check(contains(replaced.stderr, "was rebuilt after it was written"), "stale: a replaced binary must be noticed");
    try setModified(io, data.bin_path, built);

    // A table of blocks of another size.
    const short = try std.fs.path.joinZ(arena, &.{ temp_dir, "stale-short.zcov" });
    try zcov_format.write(short, data.slide, data.bin_path, data.pcs[1..], data.counts[1..], data.stops);
    const resized = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", project_arg, short } });
    check(contains(resized.stderr, "blocks and its test binary"), "stale: a different block count must be noticed");

    // A source edited into one that does not parse.
    const math = try std.fs.path.join(arena, &.{ project, "src/math.zig" });
    const source = try cwd.readFileAlloc(io, math, arena, .limited(1 << 20));
    try cwd.writeFile(io, .{ .sub_path = math, .data = try std.mem.concat(arena, u8, &.{ source, "fn edited(a: bool) void { if (a) fn() }\n" }) });
    const unparsable = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", project_arg, captures[2] } });
    check(contains(unparsable.stderr, "math.zig changed after its test binary was built"), "stale: a source that no longer parses must be named");
    // With an older time the edit is missed, and only the parser notices.
    try setModified(io, math, .{ .nanoseconds = built.nanoseconds - std.time.ns_per_s });
    const status_path = try std.fs.path.join(arena, &.{ temp_dir, "unparsable.status.json" });
    const status_arg = try std.fmt.allocPrint(arena, "--status-file={s}", .{status_path});
    const unnoticed = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--format=lcov", status_arg, project_arg, captures[2], captures[2] } });
    check(unnoticed.term == .exited and unnoticed.term.exited == 0, "stale: a source that does not parse must not fail the report");
    check(std.mem.count(u8, unnoticed.stderr, "could not parse") == 1 and contains(unnoticed.stderr, "math.zig' with Zig "), "stale: a source that does not parse must be named once");
    const status = try readStatus(gpa, io, status_path);
    defer status.deinit();
    check(status.value.gaps.len == 2 and status.value.has("unchecked_source"), "stale: a source that does not parse must be in the status file once");
    const gated = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--fail-under=0.1", project_arg, captures[2] } });
    check(gated.term == .exited and gated.term.exited == 1, "stale: a source that does not parse must fail --fail-under");

    try cwd.deleteFile(io, math);
    const gone = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", project_arg, captures[2] } });
    check(contains(gone.stderr, "is gone or cannot be read"), "stale: a removed source must be noticed");
    std.debug.print("PASS report leaves out captures from another build, and merges those of this one\n", .{});
}

/// The gen.zig in the cache at `dir`.
fn findGenerated(arena: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const u8 {
    const outputs = try std.fs.path.join(arena, &.{ dir, "o" });
    var o = try std.Io.Dir.openDirAbsolute(io, outputs, .{ .iterate = true });
    defer o.close(io);
    var it = o.iterate();
    while (try it.next(io)) |entry| {
        const path = try std.fs.path.join(arena, &.{ outputs, entry.name, "gen.zig" });
        if (std.Io.Dir.cwd().access(io, path, .{})) return path else |_| {}
    }
    return error.FileNotFound;
}

/// `report` straight after the tests of a project with generated sources, with
/// its cache inside it, then with one of the sources written again by a build.
fn checkGeneratedSources(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    temp_dir: []const u8,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = std.Io.Dir.cwd();

    for ([_][]const u8{ ".zig-cache", ".cache" }) |cache| {
        // Without and then with a build that writes into the source tree.
        const plain: []const []const u8 = &.{ "--cache-dir", cache };
        const writing: []const []const u8 = &.{ "--cache-dir", cache, "-Dupdate-source=true" };
        for ([_][]const []const u8{ plain, writing }, [_][]const u8{ "plain", "writing" }) |extra, tag| {
            const project = try std.fs.path.join(arena, &.{ temp_dir, try std.fmt.allocPrint(arena, "generated-{s}{s}", .{ tag, cache }) });
            try copyProject(gpa, io, build_options.generated_dir, project, &.{ "build.zig", "src/root.zig", "src/gen.in", "src/written.zig", "lib/other.zig" });
            const project_arg = try std.fmt.allocPrint(arena, "--project={s}", .{project});

            const out = try std.fmt.allocPrint(arena, "{s}-{s}", .{ project, tag });
            try cwd.createDirPath(io, out);
            try runWithCoverage(gpa, io, parent_env, project, out, tag, extra);
            const captures = try collectZcovFiles(arena, io, out);
            const binaries: usize = if (std.mem.eql(u8, tag, "writing")) 1 else 3;
            check(captures.len == binaries, "generated: expected a capture from each test binary");
            const argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", "--fail-under=1", project_arg }, captures });
            const result = try std.process.run(arena, io, .{ .argv = argv });
            std.debug.print("[zig-cov stderr, {s} {s}]\n{s}\n", .{ cache, tag, result.stderr });
            check(result.term == .exited and result.term.exited == 0, "generated: a fresh run must be reported");
            check(!contains(result.stderr, "leaving out"), "generated: nothing of a fresh run may be left out");

            if (!std.mem.eql(u8, tag, "writing")) {
                // Another build's file where the debug info puts gen.zig. It is
                // not what was compiled, and has no line 5.
                const real = try findGenerated(arena, io, try std.fs.path.join(arena, &.{ project, cache }));
                const wrong = try std.fs.path.join(arena, &.{ project, "src", real[project.len + 1 ..] });
                try cwd.createDirPath(io, std.fs.path.dirname(wrong).?);
                try cwd.writeFile(io, .{ .sub_path = wrong, .data = "pub fn two() u32 {\n" });

                // The debug info puts gen.zig in a cache in src/ and in lib/. Either
                // path decides for the whole file, whichever capture is first.
                const options = [_][]const u8{ "--exclude-tests", "--include=/src/", "--include=/lib/", "--exclude=/src/", "--exclude=/lib/" };
                for (0..2 * options.len) |run| {
                    const option = options[run % options.len];
                    const kept = !std.mem.endsWith(u8, option, "/") or contains(option, "--include");
                    if (run == options.len) std.mem.reverse([]u8, captures);
                    const report = try std.fmt.allocPrint(arena, "{s}.lcov", .{project});
                    const status = try std.fmt.allocPrint(arena, "{s}-{d}.json", .{ project, run });
                    // With a capture that cannot be read.
                    const lcov_argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", project_arg, "--format=lcov", option, try std.fmt.allocPrint(arena, "--output={s}", .{report}), try std.fmt.allocPrint(arena, "--status-file={s}", .{status}), "/nonexistent.zcov" }, captures });
                    const made = try std.process.run(arena, io, .{ .argv = lcov_argv });
                    check(std.mem.count(u8, made.stderr, "resolving") == captures.len, "generated: each capture must be named once");
                    const gaps = try cwd.readFileAlloc(io, status, arena, .limited(1 << 20));
                    check(std.mem.count(u8, made.stderr, "failed to process") == 1 and std.mem.count(u8, gaps, "unreadable_capture") == 1, "generated: a capture that cannot be read must be named and recorded once");
                    check(made.term == .exited and made.term.exited == 0, "generated: a report with filters must be made");
                    const text = try cwd.readFileAlloc(io, report, arena, .limited(1 << 20));
                    check(std.mem.count(u8, text, "/gen.zig\n") == @intFromBool(kept), "generated: a file of two modules must be listed once, or left out");
                    if (!kept) continue;
                    // Only the test in lib/ runs line 5.
                    const of_file = text[std.mem.indexOf(u8, text, "/gen.zig\n").?..];
                    const lines = of_file[0..std.mem.indexOf(u8, of_file, "end_of_record").?];
                    check(contains(lines, "\nDA:5,") and !contains(lines, "\nDA:5,0\n"), "generated: the lines that either module ran must be run");
                    check(contains(text, try std.fmt.allocPrint(arena, "SF:{s}/o/", .{cache})), "generated: the file must have its own path");
                }

                // The same binaries, run from outside the cache.
                const installed = try arena.alloc([]const u8, captures.len);
                for (captures, installed, 0..) |capture, *moved, n| {
                    var data = try zcov_format.read(gpa, io, capture);
                    defer data.deinit();
                    const bin = try std.fs.path.join(arena, &.{ project, try std.fmt.allocPrint(arena, "zig-out/bin/test-{d}", .{n}) });
                    try cwd.createDirPath(io, std.fs.path.dirname(bin).?);
                    try std.Io.Dir.copyFileAbsolute(data.bin_path, bin, io, .{});
                    const path = try std.fmt.allocPrintSentinel(arena, "{s}-{d}.zcov", .{ project, n }, 0);
                    try zcov_format.write(path, data.slide, bin, data.pcs, data.counts, data.stops);
                    moved.* = path;
                }
                {
                    const report = try std.fmt.allocPrint(arena, "{s}.lcov", .{project});
                    const made = try std.process.run(arena, io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", project_arg, "--exclude-tests", "--fail-under=1", "--format=lcov", try std.fmt.allocPrint(arena, "--output={s}", .{report}) }, installed }) });
                    std.debug.print("[zig-cov stderr, {s} installed]\n{s}\n", .{ cache, made.stderr });
                    check(made.term == .exited and made.term.exited == 0, "generated: a binary run from outside the cache must be reported");
                    const text = try cwd.readFileAlloc(io, report, arena, .limited(1 << 20));
                    check(std.mem.count(u8, text, "/gen.zig\n") == 1 and contains(text, try std.fmt.allocPrint(arena, "SF:{s}\n", .{real[project.len + 1 ..]})), "generated: for a binary run from outside the cache, the file must have its own path");
                    const of_file = text[std.mem.indexOf(u8, text, "/gen.zig\n").?..];
                    const lines = of_file[0..std.mem.indexOf(u8, of_file, "end_of_record").?];
                    check(contains(lines, "\nDA:5,") and !contains(lines, "\nDA:5,0\n"), "generated: for a binary run from outside the cache, lines that ran must be run");
                }

                // The capture from lib/ is stale and left out, so what it calls
                // gen.zig is no reason to leave that out, in either order.
                const other = try std.fs.path.join(arena, &.{ project, "lib", "other.zig" });
                try cwd.writeFile(io, .{ .sub_path = other, .data = "test {}\n" });
                for (0..2) |_| {
                    std.mem.reverse([]u8, captures);
                    for ([_][]const u8{ "--exclude=/lib/", "--include=/src/" }) |option| {
                        const report = try std.fmt.allocPrint(arena, "{s}.lcov", .{project});
                        const stale_argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", project_arg, "--format=lcov", option, try std.fmt.allocPrint(arena, "--output={s}", .{report}) }, captures });
                        const made = try std.process.run(arena, io, .{ .argv = stale_argv });
                        check(std.mem.count(u8, made.stderr, "leaving out") == 1, "generated: the capture with a changed source must be left out");
                        const text = try cwd.readFileAlloc(io, report, arena, .limited(1 << 20));
                        check(std.mem.count(u8, text, "/gen.zig\n") == 1, "generated: a capture that is left out must not decide the filters");
                    }
                }

                // Without the real file, the wrong one is not read either.
                try cwd.deleteFile(io, real);
                const gone = try std.process.run(arena, io, .{ .argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", project_arg, "--exclude-tests" }, captures }) });
                check(gone.term == .exited and gone.term.exited == 125, "generated: --exclude-tests must stop at a source that is gone");
                check(contains(gone.stderr, try std.fmt.allocPrint(arena, "cannot read '{s}'", .{real})), "generated: the source that is gone must be named");

                // Without --exclude-tests there is a report, where nothing of it is
                // run. It is named once, and only where the report has the file.
                const named = try std.fmt.allocPrint(arena, "cannot read '{s}' (not found)", .{real});
                for ([_]bool{ true, false }) |kept| {
                    const report = try std.fmt.allocPrint(arena, "{s}.lcov", .{project});
                    const status = try std.fmt.allocPrint(arena, "{s}-gone-{}.json", .{ project, kept });
                    const gone_argv = try std.mem.concat(arena, []const u8, &.{ &.{ cli, "report", project_arg, "--format=lcov", if (kept) "--exclude=/none/" else "--exclude=/gen.zig", try std.fmt.allocPrint(arena, "--output={s}", .{report}), try std.fmt.allocPrint(arena, "--status-file={s}", .{status}) }, captures });
                    const made = try std.process.run(arena, io, .{ .argv = gone_argv });
                    check(made.term == .exited and made.term.exited == 0, "generated: a source that is gone must not fail the report");
                    check(std.mem.count(u8, made.stderr, named) == @intFromBool(kept), "generated: a source that is gone must be named once, if it is in the report");
                    const parsed = try readStatus(gpa, io, status);
                    defer parsed.deinit();
                    check(parsed.value.has("unchecked_source") == kept, "generated: a source that is gone must be in the status file, if it is in the report");
                    var files = std.mem.splitSequence(u8, try cwd.readFileAlloc(io, report, arena, .limited(1 << 20)), "SF:");
                    while (files.next()) |file| if (contains(file, "/gen.zig\n")) {
                        var lines = std.mem.splitScalar(u8, file, '\n');
                        while (lines.next()) |line| check(!std.mem.startsWith(u8, line, "DA:") or std.mem.endsWith(u8, line, ",0"), "generated: no line of a source that is gone may be run");
                    };
                }
                continue;
            }
            // The test run is cached, but the source is written again.
            const again = try std.fmt.allocPrint(arena, "{s}-again", .{project});
            try cwd.createDirPath(io, again);
            try runWithCoverage(gpa, io, parent_env, project, again, tag, extra);
            check((try collectZcovFiles(arena, io, again)).len == 0, "generated: expected the test run to be cached");
            const stale_result = try std.process.run(arena, io, .{ .argv = argv });
            check(stale_result.term == .exited and stale_result.term.exited == 125, "generated: a rewritten source leaves the captures out");
            check(contains(stale_result.stderr, "clear .zig-cache and run the tests again"), "generated: the way to recover must be said");

            // Following that advice gives a report again.
            try cwd.deleteTree(io, try std.fs.path.join(arena, &.{ project, cache }));
            const cleared = try std.fmt.allocPrint(arena, "{s}-cleared", .{project});
            try cwd.createDirPath(io, cleared);
            try runWithCoverage(gpa, io, parent_env, project, cleared, tag, extra);
            const fresh = try collectZcovFiles(arena, io, cleared);
            check(fresh.len == 1, "generated: expected a capture once the cache is cleared");
            const recovered = try std.process.run(arena, io, .{ .argv = &.{ cli, "report", "--fail-under=1", project_arg, fresh[0] } });
            check(recovered.term == .exited and recovered.term.exited == 0, "generated: clearing the cache must give a report");
        }
    }
}

/// The .debug_line section of a 64-bit little-endian ELF file.
fn debugLine(elf: []const u8) []const u8 {
    const table: usize = @intCast(std.mem.readInt(u64, elf[0x28..][0..8], .little));
    const size = std.mem.readInt(u16, elf[0x3a..][0..2], .little);
    const count = std.mem.readInt(u16, elf[0x3c..][0..2], .little);
    const names_index = std.mem.readInt(u16, elf[0x3e..][0..2], .little);
    const names: usize = @intCast(std.mem.readInt(u64, elf[table + names_index * size + 0x18 ..][0..8], .little));
    for (0..count) |i| {
        const header = elf[table + i * size ..];
        const name = std.mem.sliceTo(elf[names + std.mem.readInt(u32, header[0..4], .little) ..], 0);
        if (!std.mem.eql(u8, name, ".debug_line")) continue;
        const start: usize = @intCast(std.mem.readInt(u64, header[0x18..][0..8], .little));
        const length: usize = @intCast(std.mem.readInt(u64, header[0x20..][0..8], .little));
        return elf[start..][0..length];
    }
    fail("the test binary has no .debug_line");
}

/// Whether `zig-cov test`, building `project_dir` in `mode`, says that line
/// figures are approximate.
fn notesOptimised(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    project_dir: []const u8,
    mode: []const u8,
) !bool {
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project_dir});
    defer gpa.free(project_arg);
    const optimize_arg = try std.fmt.allocPrint(gpa, "-Doptimize={s}", .{mode});
    defer gpa.free(optimize_arg);
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ cli, "test", project_arg, "--", optimize_arg, "-j4" },
        .environ_map = &env,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("[zig-cov stderr]\n{s}\n", .{result.stderr});
        fail("zig-cov test failed");
    }
    return contains(result.stderr, "line figures are approximate");
}

/// Run `zig-cov report` from a directory above the test binary, naming the
/// .zcov and, inside it, the binary by relative paths.
fn checkReportArgs(
    gpa: std.mem.Allocator,
    io: std.Io,
    cli: []const u8,
    temp_dir: []const u8,
    zcov_path: []const u8,
) !void {
    var data = try zcov_format.read(gpa, io, zcov_path);
    defer data.deinit();
    const bin_dir = std.fs.path.dirname(data.bin_path).?;
    const bin_name = std.fs.path.basename(data.bin_path);
    const nested = try std.fs.path.join(gpa, &.{ std.fs.path.basename(bin_dir), bin_name });
    defer gpa.free(nested);
    // `report` runs outside the build root, which `sample_dir` is relative to.
    const project_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.sample_dir, gpa);
    defer gpa.free(project_abs);
    const abs_project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project_abs});
    defer gpa.free(abs_project_arg);

    // The binary as a bare file name, then with a directory.
    const cases = [_]struct { cwd: []const u8, bin: []const u8, zcov: [:0]const u8 }{
        .{ .cwd = bin_dir, .bin = bin_name, .zcov = "report-args-bare.zcov" },
        .{ .cwd = std.fs.path.dirname(bin_dir).?, .bin = nested, .zcov = "report-args-nested.zcov" },
    };
    for (cases) |case| {
        const path = try std.fs.path.joinZ(gpa, &.{ case.cwd, case.zcov });
        defer gpa.free(path);
        _ = std.c.unlink(path.ptr);
        try zcov_format.write(path, data.slide, case.bin, data.pcs, data.counts, data.stops);
        defer _ = std.c.unlink(path.ptr);

        const result = try std.process.run(gpa, io, .{
            .argv = &.{ cli, "report", "--format=lcov", "--color=auto", abs_project_arg, case.zcov },
            .cwd = .{ .path = case.cwd },
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        if (result.term != .exited or result.term.exited != 0) {
            std.debug.print("[zig-cov stderr]\n{s}\n", .{result.stderr});
            fail("report: relative paths must give a report");
        }
        check(contains(result.stdout, "SF:"), "report: the report must list source files");
    }

    // A capture or its binary that cannot be loaded fails a threshold the others meet.
    const broken = try std.fs.path.join(gpa, &.{ temp_dir, "broken.zcov" });
    defer gpa.free(broken);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = broken, .data = "not a capture" });
    const invalid_binary = try std.fs.path.joinZ(gpa, &.{ temp_dir, "invalid-binary.zcov" });
    defer gpa.free(invalid_binary);
    try zcov_format.write(invalid_binary, data.slide, temp_dir, data.pcs, data.counts, data.stops);
    const status_path = try std.fs.path.join(gpa, &.{ temp_dir, "report-args.status.json" });
    defer gpa.free(status_path);
    const status_arg = try std.fmt.allocPrint(gpa, "--status-file={s}", .{status_path});
    defer gpa.free(status_arg);
    for ([_][]const u8{ broken, invalid_binary }) |unreadable| {
        for ([_][]const u8{ "--fail-under=1", "--fail-under=0" }, [_]u8{ 1, 0 }) |threshold, want| {
            const lost = try std.process.run(gpa, io, .{
                .argv = &.{ cli, "report", threshold, abs_project_arg, status_arg, zcov_path, unreadable },
            });
            defer gpa.free(lost.stdout);
            defer gpa.free(lost.stderr);
            check(lost.term == .exited and lost.term.exited == want, "report: a lost capture must fail --fail-under, and only that");
            check(contains(lost.stderr, "failed to process") and contains(lost.stderr, unreadable), "report: a lost capture must be named");
            const status = try readStatus(gpa, io, status_path);
            defer status.deinit();
            check(!status.value.complete and status.value.has("unreadable_capture"), "report: status must record the unreadable capture");
            try std.Io.Dir.cwd().deleteFile(io, status_path);
            if (std.mem.eql(u8, unreadable, invalid_binary)) {
                check(contains(lost.stderr, "InvalidBinaryFile") and contains(lost.stderr, "run the tests again"), "report: explain the binary path error");
            }
        }
    }

    const result = try std.process.run(gpa, io, .{
        .argv = &.{ cli, "report", "--bogus", zcov_path },
        .cwd = .{ .path = temp_dir },
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    check(result.term == .exited and result.term.exited == 125, "report: an unknown option must exit 125");
    check(contains(result.stderr, "unknown option '--bogus'"), "report: an unknown option must be named");
}

/// Run test/exclude-tests with and without `--exclude-tests`. Its code ends at
/// line 10 and everything after is tests, so the two differ in which lines and
/// functions they report and on which side of a threshold they fall.
fn checkExcludeTests(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    temp_dir: []const u8,
) !void {
    const lcov_path = try std.fs.path.join(gpa, &.{ temp_dir, "exclude-tests.lcov" });
    defer gpa.free(lcov_path);
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{build_options.exclude_tests_dir});
    defer gpa.free(project_arg);
    const output_arg = try std.fmt.allocPrint(gpa, "--output={s}", .{lcov_path});
    defer gpa.free(output_arg);
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();

    for ([_]bool{ false, true }) |exclude| {
        const result = try std.process.run(gpa, io, .{
            .argv = &.{
                cli,
                "test",
                "--format=lcov",
                "--fail-under=70",
                project_arg,
                output_arg,
                // Unknown arguments before `--` go to `zig build`, so the
                // default run repeats a harmless one.
                if (exclude) "--exclude-tests" else "-j4",
                "--",
                "-j4",
            },
            .environ_map = &env,
        });
        defer gpa.free(result.stdout);
        defer gpa.free(result.stderr);
        if (result.stderr.len > 0) std.debug.print("[zig-cov stderr]\n{s}\n", .{result.stderr});
        const code = switch (result.term) {
            .exited => |c| c,
            else => fail("exclude-tests: zig-cov terminated abnormally"),
        };
        check(code == @as(u8, if (exclude) 1 else 0), "exclude-tests: --fail-under=70 must pass with the test lines and fail without them");

        var report = try Lcov.load(gpa, io, lcov_path);
        defer report.deinit();
        check((report.hits("src/root.zig", 4) orelse 0) > 0, "exclude-tests: code run by a test must stay a hit");
        check(report.hits("src/root.zig", 9) == 0, "exclude-tests: code no test runs must stay a miss");
        var test_lines: u32 = 0;
        var line: u32 = 12;
        while (line <= 32) : (line += 1) {
            if (report.hits("src/root.zig", line) != null) test_lines += 1;
        }
        check((test_lines == 0) == exclude, "exclude-tests: test lines must be reported exactly when not excluded");
        const text = try std.Io.Dir.cwd().readFileAlloc(io, lcov_path, gpa, .limited(1024 * 1024));
        defer gpa.free(text);
        check(contains(text, "root.test") != exclude, "exclude-tests: test functions must be reported exactly when not excluded");
    }
}

/// Copy the CLI and zig-cov-rt.o into `<dir>/bin/`. Returns the CLI's path.
fn installCli(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) ![]u8 {
    const bin_dir = try std.fs.path.join(gpa, &.{ dir, "bin" });
    defer gpa.free(bin_dir);
    std.Io.Dir.createDirAbsolute(io, bin_dir, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    const cwd = std.Io.Dir.cwd();
    const rt_dest = try std.fs.path.join(gpa, &.{ bin_dir, "zig-cov-rt.o" });
    defer gpa.free(rt_dest);
    try cwd.copyFile(build_options.rt_lib_path, cwd, rt_dest, io, .{});
    const cli_dest = try std.fs.path.join(gpa, &.{ bin_dir, "zig-cov" });
    errdefer gpa.free(cli_dest);
    try cwd.copyFile(build_options.zig_cov_exe, cwd, cli_dest, io, .{});
    return cli_dest;
}

/// Run `zig-cov test --format=lcov` on `project_dir`. Returns its exit code.
fn runCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    project_dir: []const u8,
    lcov_path: []const u8,
) !u8 {
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project_dir});
    defer gpa.free(project_arg);
    const output_arg = try std.fmt.allocPrint(gpa, "--output={s}", .{lcov_path});
    defer gpa.free(output_arg);

    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();

    std.debug.print("running: {s} test --format=lcov {s} {s}\n", .{ cli, project_arg, output_arg });
    const result = try std.process.run(gpa, io, .{
        .argv = &.{ cli, "test", "--format=lcov", project_arg, output_arg, "--", "-j4" },
        .environ_map = &env,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.stderr.len > 0) std.debug.print("[zig-cov stderr]\n{s}\n", .{result.stderr});
    return switch (result.term) {
        .exited => |code| code,
        else => fail("zig-cov terminated abnormally"),
    };
}

/// The LCOV record of the file whose path ends in `path`.
fn lcovRecord(text: []const u8, path: []const u8) []const u8 {
    var records = std.mem.splitSequence(u8, text, "end_of_record\n");
    while (records.next()) |record| {
        const at = std.mem.indexOf(u8, record, "SF:") orelse continue;
        const end = std.mem.indexOfScalarPos(u8, record, at, '\n') orelse continue;
        if (std.mem.endsWith(u8, record[at..end], path)) return record;
    }
    fail("a file is missing from the LCOV report");
}

/// The parent environment with the zig running this build first on PATH, since
/// zig-cov finds zig on PATH.
fn cliEnv(gpa: std.mem.Allocator, parent_env: *std.process.Environ.Map) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    var it = parent_env.iterator();
    while (it.next()) |entry| try env.put(entry.key_ptr.*, entry.value_ptr.*);
    const zig_dir = std.fs.path.dirname(build_options.zig_exe) orelse ".";
    const old_path = parent_env.get("PATH") orelse "";
    const new_path = try std.fmt.allocPrint(gpa, "{s}:{s}", .{ zig_dir, old_path });
    defer gpa.free(new_path);
    try env.put("PATH", new_path);
    return env;
}

/// Start `zig-cov test` on `project_dir` in a process group of its own, wait
/// until its wrapper build script exists and the build is under way, then send
/// SIGINT to the group. Returns how zig-cov ended.
fn interruptCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    project_dir: []const u8,
    scratch: []const u8,
) !std.process.Child.Term {
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();
    // zig-cov's own temp dir would outlive the interrupted run; keep it in a
    // directory of its own under the scratch directory, which is removed at
    // the end. Being alone there also lets buildStarted find it.
    const tmpdir = try std.fs.path.join(gpa, &.{ scratch, "sigint-tmp" });
    defer gpa.free(tmpdir);
    try std.Io.Dir.createDirAbsolute(io, tmpdir, .default_dir);
    try env.put("TMPDIR", tmpdir);
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project_dir});
    defer gpa.free(project_arg);

    std.debug.print("running and interrupting: {s} test {s}\n", .{ cli, project_arg });
    var child = try std.process.spawn(io, .{
        .argv = &.{ cli, "test", project_arg, "--", "-j4" },
        .environ_map = &env,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;

    try waitForBuild(io, &child, project_dir, tmpdir);
    try std.posix.kill(-pid, .INT);
    const term = try child.wait(io);
    // The signal handler removes zig-cov's private temp dir too (#8).
    var dir = try std.Io.Dir.cwd().openDir(io, tmpdir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, "zig-cov-")) fail("Ctrl-C left zig-cov's temp dir behind");
    }
    return term;
}

/// Start `zig-cov test --format=lcov` on `project_dir` with SIGHUP ignored, as
/// `nohup` starts it, send it SIGHUP once the build is under way, and return
/// how it ended.
fn hangUpCli(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    cli: []const u8,
    project_dir: []const u8,
    lcov_path: []const u8,
) !std.process.Child.Term {
    var env = try cliEnv(gpa, parent_env);
    defer env.deinit();
    // zig-cov's temp dir in a directory of its own, so buildStarted finds it.
    const tmpdir = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(lcov_path).?, "hup-tmp" });
    defer gpa.free(tmpdir);
    try std.Io.Dir.createDirAbsolute(io, tmpdir, .default_dir);
    try env.put("TMPDIR", tmpdir);
    const project_arg = try std.fmt.allocPrint(gpa, "--project={s}", .{project_dir});
    defer gpa.free(project_arg);
    const output_arg = try std.fmt.allocPrint(gpa, "--output={s}", .{lcov_path});
    defer gpa.free(output_arg);

    // An ignored disposition survives exec, so ignoring SIGHUP here while
    // spawning hands it to zig-cov ignored.
    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var prev: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, &ign, &prev);
    std.debug.print("running with SIGHUP ignored, then sending it: {s} test --format=lcov {s} {s}\n", .{ cli, project_arg, output_arg });
    var child = std.process.spawn(io, .{
        .argv = &.{ cli, "test", "--format=lcov", project_arg, output_arg, "--", "-j4" },
        .environ_map = &env,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |e| {
        std.posix.sigaction(.HUP, &prev, null);
        return e;
    };
    std.posix.sigaction(.HUP, &prev, null);

    try waitForBuild(io, &child, project_dir, tmpdir);
    try std.posix.kill(child.id.?, .HUP);
    return child.wait(io);
}

/// Create a private scratch directory under the absolute local cache path.
/// Never reuses a directory left by another run.
fn makeFreshDir(io: std.Io, cache_dir: []const u8, buf: []u8) ![]const u8 {
    var attempt: usize = 0;
    while (attempt < 16) : (attempt += 1) {
        var raw: [8]u8 = undefined;
        io.random(&raw);
        const name = std.fmt.bytesToHex(raw, .lower);
        const path = try std.fmt.bufPrint(buf, "{s}/zig-cov-itest-{s}", .{ cache_dir, &name });
        std.Io.Dir.createDirAbsolute(io, path, .fromMode(0o700)) catch |e| switch (e) {
            error.PathAlreadyExists => continue,
            else => return e,
        };
        return path;
    }
    return error.PathAlreadyExists;
}

/// Wait up to a minute until zig-cov has written its wrapper build script into
/// `project_dir` and `zig build` is running: zig-cov points the build's local
/// cache at `<its temp dir>/cache`, and only `zig build` itself creates it.
/// zig-cov's temp dir is the only entry in `tmpdir`.
fn waitForBuild(io: std.Io, child: *std.process.Child, project_dir: []const u8, tmpdir: []const u8) !void {
    var waited: usize = 0;
    while (!(try wrapperPresent(io, project_dir) and try buildStarted(io, tmpdir))) : (waited += 1) {
        if (waited == 1200) {
            child.kill(io);
            fail("zig-cov never started zig build with its wrapper build script");
        }
        // zig-cov ended before the build started (it failed early): report
        // how instead of polling out the rest of the minute.
        var status: c_int = 0;
        if (std.c.waitpid(child.id.?, &status, std.c.W.NOHANG) == child.id.?) {
            child.id = null;
            switch (std.Io.Threaded.statusToTerm(@bitCast(status))) {
                .exited => |code| std.debug.print("zig-cov exited with status {d} before zig build started\n", .{code}),
                .signal => |sig| std.debug.print("zig-cov died of signal {t} before zig build started\n", .{sig}),
                else => std.debug.print("zig-cov stopped before zig build started\n", .{}),
            }
            fail("zig-cov exited before starting zig build with its wrapper build script");
        }
        try std.Io.Clock.Duration.sleep(.{ .clock = .awake, .raw = .fromMilliseconds(50) }, io);
    }
}

/// Whether a `zig-cov-*/cache` directory is in `tmpdir`.
fn buildStarted(io: std.Io, tmpdir: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, tmpdir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory or !std.mem.startsWith(u8, entry.name, "zig-cov-")) continue;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const cache = try std.fmt.bufPrint(&buf, "{s}/cache", .{entry.name});
        dir.access(io, cache, .{}) catch continue;
        return true;
    }
    return false;
}

/// Whether a `.zig-cov-build-*` file is in `dir_path`.
fn wrapperPresent(io: std.Io, dir_path: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".zig-cov-build-")) return true;
    }
    return false;
}

/// Copy `files` (paths relative to `src`) from `src` into a new directory `dest`.
fn copyProject(gpa: std.mem.Allocator, io: std.Io, src: []const u8, dest: []const u8, files: []const []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    for (files) |f| {
        const from = try std.fs.path.join(gpa, &.{ src, f });
        defer gpa.free(from);
        const to = try std.fs.path.join(gpa, &.{ dest, f });
        defer gpa.free(to);
        try cwd.createDirPath(io, std.fs.path.dirname(to).?);
        try cwd.copyFile(from, cwd, to, io, .{});
    }
}

/// The parts of an LCOV tracefile the checks above need.
const Lcov = struct {
    arena: std.heap.ArenaAllocator,
    files: std.ArrayList([]const u8) = .empty,
    /// "path:line" -> hit count
    lines: std.StringHashMapUnmanaged(u64) = .empty,

    fn load(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !Lcov {
        var self: Lcov = .{ .arena = .init(gpa) };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 * 1024 * 1024));
        var current: []const u8 = "";
        var it = std.mem.tokenizeScalar(u8, text, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "SF:")) {
                current = line[3..];
                try self.files.append(a, current);
            } else if (std.mem.startsWith(u8, line, "DA:")) {
                var parts = std.mem.splitScalar(u8, line[3..], ',');
                const n = parts.next() orelse continue;
                const count = std.fmt.parseInt(u64, parts.next() orelse continue, 10) catch continue;
                try self.lines.put(a, try std.fmt.allocPrint(a, "{s}:{s}", .{ current, n }), count);
            }
        }
        return self;
    }

    fn deinit(self: *Lcov) void {
        self.arena.deinit();
    }

    fn hits(self: *Lcov, file: []const u8, line: u32) ?u64 {
        var buf: [std.fs.max_path_bytes + 16]u8 = undefined;
        const key = std.fmt.bufPrint(&buf, "{s}:{d}", .{ file, line }) catch return null;
        return self.lines.get(key);
    }
};

fn lineCount(gpa: std.mem.Allocator, io: std.Io, path: []const u8) !u32 {
    const src = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(64 * 1024 * 1024));
    defer gpa.free(src);
    var n: u32 = @intCast(std.mem.count(u8, src, "\n"));
    if (src.len > 0 and src[src.len - 1] != '\n') n += 1;
    return n;
}

fn checkFunctionCoverage(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    temp_dir: []const u8,
) !void {
    const dir = try std.fs.path.join(gpa, &.{ temp_dir, "functions" });
    defer gpa.free(dir);
    try std.Io.Dir.cwd().createDir(io, dir, .default_dir);
    try runWithCoverage(gpa, io, env, build_options.function_coverage_dir, dir, "functions", &.{});
    const files = try collectZcovFiles(gpa, io, dir);
    defer {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }
    check(files.len == 1, "function coverage fixture should produce one capture");
    var capture = try zcov_format.read(gpa, io, files[0]);
    defer capture.deinit();
    var analysis = try analyze(gpa, io, &capture);
    defer analysis.deinit();

    var pair = coverage_mod.Builder.init(gpa);
    defer pair.deinit();
    var advanced = coverage_mod.Builder.init(gpa);
    defer advanced.deinit();
    var generic = coverage_mod.Builder.init(gpa);
    defer generic.deinit();
    for (analysis.coverable) |loc| if (std.mem.endsWith(u8, loc.file, "/src/generic.zig")) {
        try generic.recordCoverable(loc.file, loc.line);
    };
    for (analysis.hits) |loc| if (std.mem.endsWith(u8, loc.file, "/src/generic.zig")) {
        try generic.recordHit(loc.file, loc.line);
    };
    for (analysis.functions) |f| {
        if (std.mem.endsWith(u8, f.file, "/src/pair.zig")) {
            try recordFunction(&pair, capture.bin_path, f);
        } else if (std.mem.endsWith(u8, f.file, "/src/generic.zig")) {
            try recordFunction(&generic, capture.bin_path, f);
        } else if (std.mem.endsWith(u8, f.file, "/src/advanced.zig") or
            std.mem.endsWith(u8, f.file, "/src/unmeasured.zig"))
        {
            try recordFunction(&advanced, capture.bin_path, f);
        }
    }

    try checkGenericLines(gpa, &generic);

    var pair_data = try pair.build();
    defer pair_data.deinit();
    check(pair_data.summary.functions_found == 2 and pair_data.summary.functions_hit == 1, "expected one of two concrete functions covered");
    var output = std.Io.Writer.Allocating.init(gpa);
    defer output.deinit();
    try lcov.write(gpa, &output.writer, &pair_data, .{});
    check(contains(output.written(), "FNF:2\nFNH:1\n"), "LCOV reports one of two functions covered");
    check(contains(output.written(), "FNDA:1,pair.called\n"), "LCOV reports the called function's entry count");
    check(contains(output.written(), "FNDA:0,pair.uncalled\n"), "LCOV reports the uncalled function's zero count");
    output.clearRetainingCapacity();
    try json.write(gpa, &output.writer, &pair_data, .{});
    check(contains(output.written(), "\"functions_found\": 2,") and
        contains(output.written(), "\"functions_hit\": 1,"), "JSON reports one of two functions covered");
    output.clearRetainingCapacity();
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    try html.write(gpa, &sources, &output.writer, &pair_data);
    check(contains(output.written(), "1/2 functions"), "HTML reports one of two functions covered");
    check(contains(output.written(), "<code>pair.uncalled</code>") and
        contains(output.written(), "src/pair.zig:5</span>"), "HTML names the uncovered function and its source location");

    var advanced_data = try advanced.build();
    defer advanced_data.deinit();
    check(advanced_data.summary.functions_found == 6 and advanced_data.summary.functions_hit == 3, "inline-only and unresolved functions must stay out of the measured totals");
    var generics_hit: usize = 0;
    var generics_missed: usize = 0;
    for (advanced_data.files) |file| for (file.functions) |f| {
        if (contains(f.name, "advanced.generic")) {
            const hits = f.hit_count orelse fail("generic instantiation lacks an entry count");
            if (hits > 0) generics_hit += 1 else generics_missed += 1;
        }
    };
    check(generics_hit == 1 and generics_missed == 1, "generic instances need separate entry verdicts");

    output.clearRetainingCapacity();
    try lcov.write(gpa, &output.writer, &advanced_data, .{});
    check(contains(output.written(), "FNDA:1,advanced.A.same\n") and
        contains(output.written(), "FNDA:0,advanced.B.same\n"), "same-named functions need separate entry counts");
    check(!contains(output.written(), "onlyInline") and !contains(output.written(), "withoutCounter"), "LCOV should omit inline and unresolved function records");
    output.clearRetainingCapacity();
    try json.write(gpa, &output.writer, &advanced_data, .{});
    check(contains(output.written(), "\"name\": \"onlyInline\", \"line\": 24, \"hits\": null"), "JSON reports the inline call site as unmeasured");
    check(contains(output.written(), "\"name\": \"withoutCounter\", \"line\": 1, \"hits\": null"), "JSON reports the function without an entry counter as unmeasured");
}

fn recordFunction(builder: *coverage_mod.Builder, binary: []const u8, f: resolver.ResolvedFunction) !void {
    try builder.recordFunction(f.file, .{
        .binary = binary,
        .address = f.address,
        .decl_name = f.decl_name,
        .copied = f.copied,
        .coverage = f.coverage,
    });
}

/// Each function of test/function-coverage/src/generic.zig starts on its own
/// line, and no line outside its bodies is reported. Zig 0.17's line table
/// says otherwise for the generic ones.
fn checkGenericLines(gpa: std.mem.Allocator, builder: *coverage_mod.Builder) !void {
    var data = try builder.build();
    defer data.deinit();
    check(data.files.len == 1 and data.files[0].functions.len == 5, "generic.zig should report five functions");
    for (data.files[0].functions) |f| {
        const want: u32 = if (contains(f.name, "generic.max"))
            4
        else if (contains(f.name, "generic.unused"))
            11
        else if (contains(f.name, "generic.same"))
            15
        else
            22; // generic.spread, whose body opens below its `fn` line
        check(f.start_line == want, "a function in generic.zig starts on the wrong line");
    }
    var output = std.Io.Writer.Allocating.init(gpa);
    defer output.deinit();
    try lcov.write(gpa, &output.writer, &data, .{});
    for ([_][]const u8{ "DA:4,", "DA:15,", "DA:22," }) |line| {
        const at = std.mem.indexOf(u8, output.written(), line) orelse fail("a generic function's first line is missing from generic.zig");
        check(output.written()[at + line.len] != '0', "a generic function that ran has a first line without hits");
    }
    check(contains(output.written(), "DA:11,0\n"), "the unused function's first line must be a miss");
    // Correcting the start lines must leave the statements' lines in place.
    for ([_][]const u8{ "DA:5,", "DA:16,", "DA:23," }) |line| {
        check(contains(output.written(), line), "a generic function's body line is missing from generic.zig");
    }
    var lines = std.mem.splitScalar(u8, output.written(), '\n');
    while (lines.next()) |text| {
        if (!std.mem.startsWith(u8, text, "DA:")) continue;
        const n = try std.fmt.parseInt(u32, text[3..std.mem.indexOfScalar(u8, text, ',').?], 10);
        switch (n) {
            4...6, 8, 11, 12, 15, 16, 22, 23 => {},
            else => fail("generic.zig reports a line that holds no code"),
        }
    }
}

/// The generic functions of test/function-coverage/src/loops.zig, built in
/// ReleaseSafe: each starts on its own line, its loop and return lines are
/// reported, and no line without code is.
fn checkLoopLines(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, temp_dir: []const u8) !void {
    const dir = try std.fs.path.join(gpa, &.{ temp_dir, "loops" });
    defer gpa.free(dir);
    try std.Io.Dir.cwd().createDir(io, dir, .default_dir);
    try runWithCoverage(gpa, io, env, build_options.function_coverage_dir, dir, "loops", &.{"-Doptimize=ReleaseSafe"});
    const files = try collectZcovFiles(gpa, io, dir);
    defer {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }
    check(files.len == 1, "the optimised function fixture should produce one capture");
    var capture = try zcov_format.read(gpa, io, files[0]);
    defer capture.deinit();
    var analysis = try analyze(gpa, io, &capture);
    defer analysis.deinit();

    var split_found = false;
    for (analysis.functions) |f| {
        if (!std.mem.endsWith(u8, f.file, "/src/loops.zig")) continue;
        if (contains(f.coverage.name, "loops.guard")) {
            check(f.coverage.start_line == 12, "loops.guard starts on the wrong line");
        } else if (contains(f.coverage.name, "loops.split")) {
            check(f.coverage.start_line == 25, "loops.split starts on the wrong line");
            split_found = true;
        }
    }
    check(split_found, "loops.split is missing from the report");

    var seen: std.StaticBitSet(64) = .empty;
    for (analysis.coverable) |loc| {
        if (!std.mem.endsWith(u8, loc.file, "/src/loops.zig")) continue;
        switch (loc.line) {
            // `pass`, the two loop functions and the naked one's instruction.
            6...9, 12...18, 20, 25...31, 33, 37 => seen.set(loc.line),
            else => fail("loops.zig reports a line that holds no code"),
        }
    }
    for ([_]u32{ 12, 14, 20, 25, 27, 33 }) |line| {
        check(seen.isSet(line), "a line of a generic loop function is missing from loops.zig");
    }
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, haystack, needle) != null;
}

/// Build and run test/modes in the modes given, and compare what its code says
/// about the optimiser with the mode of the root module.
fn checkOptimised(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, parent_dir: []const u8, mode: []const u8, lib_mode: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tag = try std.fmt.allocPrint(arena, "modes-{s}-{s}", .{ mode, lib_mode });
    const dir = try std.fs.path.join(arena, &.{ parent_dir, tag });
    std.Io.Dir.createDirAbsolute(io, dir, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    try runWithCoverage(gpa, io, env, build_options.modes_dir, dir, tag, &.{
        try std.fmt.allocPrint(arena, "-Doptimize={s}", .{mode}),
        try std.fmt.allocPrint(arena, "-Dlib-optimize={s}", .{lib_mode}),
    });
    const files = try collectZcovFiles(arena, io, dir);
    check(files.len > 0, "test/modes produced no .zcov file");
    for (files) |path| {
        var d = try zcov_format.read(gpa, io, path);
        defer d.deinit();
        var a = try analyze(gpa, io, &d);
        defer a.deinit();
        std.debug.print("test/modes, root {s}, lib {s}: optimised {}\n", .{ mode, lib_mode, a.optimised });
        check(a.optimised == !std.mem.eql(u8, mode, "Debug"), "test/modes: the code does not tell whether the binary was optimised");
    }
}

/// Run test/stops, merge its captures as `report` does, and judge every
/// `//@Y` (run) and `//@N` (not run) line.
fn checkStops(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, cli: []const u8, parent_dir: []const u8, mode: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tag = try std.fmt.allocPrint(arena, "stops-{s}", .{mode});
    const dir = try std.fs.path.join(arena, &.{ parent_dir, tag });
    std.Io.Dir.createDirAbsolute(io, dir, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    std.debug.print("test/stops, {s}:\n", .{mode});
    try runWithCoverage(gpa, io, env, build_options.stops_dir, dir, tag, &.{
        try std.fmt.allocPrint(arena, "-Doptimize={s}", .{mode}),
    });

    var cov = coverage_mod.Builder.init(gpa);
    defer cov.deinit();
    var unknown: usize = 0;
    const captures = try collectZcovFiles(arena, io, dir);
    for (captures) |path| {
        var d = try zcov_format.read(gpa, io, path);
        defer d.deinit();
        if (d.stops == null) unknown += 1;
        var a = try analyze(gpa, io, &d);
        defer a.deinit();
        for (a.hits) |loc| if (loc.line != 0) try cov.recordHit(loc.file, loc.line);
    }
    // Only the child with a thread still waiting cannot tell where it stopped.
    check(unknown == 1, "test/stops: one capture, no more and no less, should not know what had returned");
    var argv: std.ArrayList([]const u8) = .empty;
    const out = try std.fs.path.join(arena, &.{ dir, "stops.lcov" });
    try argv.appendSlice(arena, &.{ cli, "report", "--format=lcov", try std.fmt.allocPrint(arena, "--output={s}", .{out}) });
    for (captures) |path| try argv.append(arena, path);
    const report = try std.process.run(arena, io, .{ .argv = argv.items, .cwd = .{ .path = build_options.stops_dir } });
    check(std.mem.find(u8, report.stderr, "in 1 capture(s) it is not known which calls had returned") != null, "test/stops: report does not warn of the one capture that does not know");

    var wrong: usize = 0;
    for ([_][]const u8{ "src/many.zig", "src/one.zig" }) |rel| {
        const path = try std.fs.path.join(arena, &.{ build_options.stops_dir, rel });
        const src = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
        const lines = cov.file_map.get(findFile(&cov, rel) orelse fail("a test/stops source is missing from the report")).?;
        var it = std.mem.splitScalar(u8, src, '\n');
        var n: u32 = 0;
        while (it.next()) |text| {
            n += 1;
            const want = if (std.mem.endsWith(u8, text, "//@Y")) true else if (std.mem.endsWith(u8, text, "//@N")) false else continue;
            const run = (lines.get(n) orelse 0) > 0;
            if (run == want) continue;
            std.debug.print("  {s}:{d} is {s}run: {s}\n", .{ rel, n, if (run) "" else "not ", text });
            wrong += 1;
        }
    }
    check(wrong == 0, "test/stops: lines are not reported as marked");
}

/// Build and run test/accuracy with coverage, report it the way `zig-cov`
/// does, and compare every `//@H` / `//@M` / `//@U` / `//@X` line. Returns how
/// many were judged.
fn checkAccuracy(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map, parent_dir: []const u8, mode: []const u8, cpu: ?[]const u8) !usize {
    const tag = try std.fmt.allocPrint(gpa, "accuracy-{s}-{s}", .{ mode, cpu orelse "native" });
    defer gpa.free(tag);
    const optimize_arg = try std.fmt.allocPrint(gpa, "-Doptimize={s}", .{mode});
    defer gpa.free(optimize_arg);
    const dir = try std.fs.path.join(gpa, &.{ parent_dir, tag });
    defer gpa.free(dir);
    std.Io.Dir.createDirAbsolute(io, dir, .default_dir) catch |e| switch (e) {
        error.PathAlreadyExists => {},
        else => return e,
    };
    std.debug.print("test/accuracy, {s}:\n", .{mode});
    const cpu_arg = try std.fmt.allocPrint(gpa, "-Dcpu={s}", .{cpu orelse "native"});
    defer gpa.free(cpu_arg);
    try runWithCoverage(gpa, io, env, build_options.accuracy_dir, dir, tag, &.{ optimize_arg, cpu_arg });
    const files = try collectZcovFiles(gpa, io, dir);
    defer {
        for (files) |f| gpa.free(f);
        gpa.free(files);
    }
    check(files.len > 0, "test/accuracy produced no .zcov file");

    var cov = coverage_mod.Builder.init(gpa);
    defer cov.deinit();
    for (files) |path| {
        var d = try zcov_format.read(gpa, io, path);
        defer d.deinit();
        var a = try analyze(gpa, io, &d);
        defer a.deinit();
        for (a.coverable) |loc| if (loc.line != 0) try cov.recordCoverable(loc.file, loc.line);
        for (a.hits) |loc| if (loc.line != 0) try cov.recordHit(loc.file, loc.line);
        for (a.unsettled) |loc| try cov.recordUnsettled(loc.file, loc.line);
    }
    if (cpu == null and std.mem.eql(u8, mode, "Debug")) try checkOutOfMemory(gpa, io, files[0]);
    if (cpu == null) {
        // tryErr's lines after the failing `try` cannot be settled: they are
        // left out, and counted as such rather than silently dropped.
        var probe = try cov.build();
        defer probe.deinit();
        check(probe.summary.lines_unsettled > 0, "test/accuracy: no line was counted as not settled");
    }

    // The same again, as if no source could be read.
    var without = coverage_mod.Builder.init(gpa);
    defer without.deinit();
    if (cpu == null) for (files) |path| {
        var d = try zcov_format.read(gpa, io, path);
        defer d.deinit();
        var unparsed: std.BufSet = .init(gpa);
        defer unparsed.deinit();
        var sources: Sources = .init(gpa, io);
        defer sources.deinit();
        var it = cov.file_map.keyIterator();
        while (it.next()) |key| try sources.files.put(sources.arena.allocator(), key.*, .{ .unreadable = error.AccessDenied });
        var a = try resolver.analyze(gpa, &sources, d.bin_path, d.slide, d.pcs, d.counts, d.stops, &unparsed);
        defer a.deinit();
        for (a.hits) |loc| if (loc.line != 0) try without.recordHit(loc.file, loc.line);
    };

    var judged: usize = 0;
    var failures: usize = 0;
    for ([_][]const u8{ "src/cpu.zig", "src/bodies.zig", "src/cases.zig", "src/conditions.zig", "src/root.zig", "src/shared.zig" }) |rel| {
        // The extra CPU build judges only cpu.zig. The other files have
        // separate accuracy issues with the non-LSE counter sequence (#70).
        if (cpu != null and !std.mem.eql(u8, rel, "src/cpu.zig")) break;
        if (std.mem.eql(u8, rel, "src/shared.zig") and !std.mem.eql(u8, mode, "Debug")) continue;
        const src_path = try std.fs.path.join(gpa, &.{ build_options.accuracy_dir, rel });
        defer gpa.free(src_path);
        const src = try std.Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .limited(1 << 20));
        defer gpa.free(src);
        const key = findFile(&cov, rel) orelse {
            fail("an accuracy source is missing from the report");
        };
        const lines = cov.file_map.get(key).?;
        const lines_without: std.AutoHashMapUnmanaged(u32, u32) = without.file_map.get(key) orelse .empty;
        check(lines_without.count() == 0 or std.mem.eql(u8, mode, "Debug"), "test/accuracy: a line of an optimised build is run without its source");
        var it = std.mem.splitScalar(u8, src, '\n');
        var n: u32 = 0;
        while (it.next()) |text| {
            n += 1;
            const want_hit = std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " \r"), "//@H");
            const want_miss = std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " \r"), "//@M");
            // Ran, but may be left out as not settled.
            const want_unmissed = std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " \r"), "//@U");
            // Never ran, and may not be left out as not settled.
            const want_listed = std.mem.endsWith(u8, std.mem.trimEnd(u8, text, " \r"), "//@X");
            if (!want_hit and !want_miss and !want_unmissed and !want_listed) continue;
            const hits = lines.get(n) orelse 0;
            if ((want_miss or want_listed) and lines_without.contains(n)) {
                std.debug.print("  {s}:{d} never ran but is reported hit without its source: {s}\n", .{ rel, n, std.mem.trim(u8, text, " ") });
                failures += 1;
            }
            // An optimised build folds or drops some lines, and the analysis
            // leaves out what it cannot settle; there only a wrong verdict
            // counts. A Debug build must report every line that ran.
            const absent = !lines.contains(n);
            if (absent and (want_unmissed or !std.mem.eql(u8, mode, "Debug"))) continue;
            judged += 1;
            if ((want_hit or want_unmissed) and hits == 0) {
                std.debug.print("  {s}:{d} ran but is reported {s}: {s}\n", .{ rel, n, if (lines.contains(n)) "missed" else "absent", std.mem.trim(u8, text, " ") });
                failures += 1;
            } else if (want_listed and absent) {
                std.debug.print("  {s}:{d} never ran but is left out: {s}\n", .{ rel, n, std.mem.trim(u8, text, " ") });
                failures += 1;
            } else if ((want_miss or want_listed) and hits > 0) {
                std.debug.print("  {s}:{d} never ran but is reported hit: {s}\n", .{ rel, n, std.mem.trim(u8, text, " ") });
                failures += 1;
            }
        }
    }
    check(failures == 0, "test/accuracy lines are reported wrongly (listed above)");
    check(judged > 0, "test/accuracy has no marked lines");
    return judged;
}

/// Fail one allocation of an analysis, at several places: it must fail then, not
/// take what it could not work out for something that is not there.
fn checkOutOfMemory(gpa: std.mem.Allocator, io: std.Io, zcov_path: []const u8) !void {
    var d = try zcov_format.read(gpa, io, zcov_path);
    defer d.deinit();
    const binary = try std.Io.Dir.cwd().readFileAlloc(io, d.bin_path, gpa, .limited(1 << 30));
    defer gpa.free(binary);

    // What decoding the binary asks for tells where the analysis does that.
    var all: TestAllocator = .{ .gpa = gpa };
    defer all.sizes.deinit(gpa);
    try std.testing.expectEqual(null, try analyzeWith(gpa, io, &d, &all));
    var decoding: TestAllocator = .{ .gpa = gpa };
    defer decoding.sizes.deinit(gpa);
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        decoding.child = arena.allocator();
        _ = try cfg_binary.load(decoding.allocator(), binary);
    }
    const sizes = decoding.sizes.items[0..@min(decoding.sizes.items.len, 20)];
    const decode = std.mem.find(usize, all.sizes.items, sizes) orelse fail("out of memory: the analysis does not decode the binary");

    const samples = 8;
    for (0..samples + 1) |n| {
        const index = if (n == samples) decode else all.sizes.items.len * n / samples;
        var failing: TestAllocator = .{ .gpa = gpa, .fail_at = index };
        defer failing.sizes.deinit(gpa);
        const got = try analyzeWith(gpa, io, &d, &failing);
        if (got == null or got.? != error.OutOfMemory) {
            std.debug.print("  allocation {d} of {d} failed, and the analysis ended with {?}\n", .{ index, all.sizes.items.len, got });
            fail("out of memory: an analysis that runs out of memory must fail");
        }
    }
    std.debug.print("PASS an analysis that runs out of memory fails ({d} allocations)\n", .{all.sizes.items.len});
}

/// The error that analysing `d` ends with, if any.
fn analyzeWith(gpa: std.mem.Allocator, io: std.Io, d: *const zcov_format.ZcovData, allocator: *TestAllocator) !?anyerror {
    var arena: std.heap.ArenaAllocator = .init(gpa); // an analysis that fails may not free everything
    defer arena.deinit();
    allocator.child = arena.allocator();
    var unparsed: std.BufSet = .init(gpa);
    defer unparsed.deinit();
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    _ = resolver.analyze(allocator.allocator(), &sources, d.bin_path, d.slide, d.pcs, d.counts, d.stops, &unparsed) catch |err| return @as(?anyerror, err);
    return null;
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn check(ok: bool, msg: []const u8) void {
    if (!ok) fail(msg);
}

/// The run's temp dir, which fail() removes: it exits without running defers.
var fail_cleanup: ?struct { io: std.Io, dir: []const u8 } = null;

fn fail(msg: []const u8) noreturn {
    std.debug.print("FAIL: {s}\n", .{msg});
    if (fail_cleanup) |c| std.Io.Dir.deleteTree(.cwd(), c.io, c.dir) catch {};
    std.process.exit(1);
}

fn findFile(builder: *const coverage_mod.Builder, suffix: []const u8) ?[]const u8 {
    var it = builder.file_map.keyIterator();
    while (it.next()) |key| {
        if (std.mem.endsWith(u8, key.*, suffix)) return key.*;
    }
    return null;
}

fn runWithCoverage(
    gpa: std.mem.Allocator,
    io: std.Io,
    parent_env: *std.process.Environ.Map,
    project_dir: []const u8,
    zcov_dir: []const u8,
    tag: []const u8,
    /// Extra `zig build` options, such as `-Doptimize=ReleaseSafe`.
    extra: []const []const u8,
) !void {
    // Give the sample build its OWN throwaway local cache dir so `zig build test`
    // always recompiles AND re-runs the instrumented binary. With a warm cache the
    // test run is marked up-to-date and skipped, so no coverage-<pid>.zcov is
    // written (ZIG_COV_DIR is invisible to Zig's cache key). We can't just clear
    // test/sample/.zig-cache: CI (via setup-zig) sets ZIG_LOCAL_CACHE_DIR to a
    // shared, restored-across-runs cache, so the sample would cache there instead.
    // Overriding ZIG_LOCAL_CACHE_DIR to a fresh per-run dir is location-independent.
    // (ZIG_GLOBAL_CACHE_DIR is left inherited so the std lib stays cached — only
    // the project's build+run manifests are forced cold.)
    const cache_name = try std.fmt.allocPrint(gpa, "sample-cache-{s}", .{tag});
    defer gpa.free(cache_name);
    const sample_cache = try std.fs.path.join(gpa, &.{ zcov_dir, cache_name });
    defer gpa.free(sample_cache);

    // Build child environment: copy parent + set ZIG_COV_DIR and the private cache.
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    var it = parent_env.iterator();
    while (it.next()) |entry| try env.put(entry.key_ptr.*, entry.value_ptr.*);
    try env.put("ZIG_COV_DIR", zcov_dir);
    try env.put("ZIG_LOCAL_CACHE_DIR", sample_cache);
    try env.put("ZIG_COV_DEBUG", "1");

    // build_options.rt_lib_path is relative to the build root (this process's cwd).
    // The sample build below runs from a different cwd (test/sample), so resolve
    // it to an absolute path first.
    const rt_abs = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.rt_lib_path, gpa);
    defer gpa.free(rt_abs);
    const rt_arg = try std.fmt.allocPrint(gpa, "-Dcoverage-rt={s}", .{rt_abs});
    defer gpa.free(rt_arg);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, &.{ build_options.zig_exe, "build", "test", "-j4", "-Dcoverage=true", rt_arg });
    try argv.appendSlice(gpa, extra);
    std.debug.print("running: {s} build test -Dcoverage=true {s}\n", .{ build_options.zig_exe, rt_arg });

    const result = std.process.run(gpa, io, .{
        .argv = argv.items,
        .cwd = .{ .path = project_dir },
        .environ_map = &env,
    }) catch |e| {
        std.debug.print(
            "sample build failed to spawn: {}\n  zig_exe={s}\n  sample_dir={s}\n  ZIG_LOCAL_CACHE_DIR={s}\n",
            .{ e, build_options.zig_exe, project_dir, sample_cache },
        );
        return e;
    };
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);

    // Always echo the sample build's output — on CI it is the only window into
    // why coverage may not have been produced.
    if (result.stderr.len > 0) std.debug.print("[sample stderr]\n{s}\n", .{result.stderr});
    if (result.stdout.len > 0) std.debug.print("[sample stdout]\n{s}\n", .{result.stdout});

    switch (result.term) {
        .exited => |code| if (code != 0) fail("sample build exited with non-zero code"),
        else => fail("sample build terminated abnormally"),
    }
}

fn collectZcovFiles(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8) ![][]u8 {
    var dir = try std.Io.Dir.openDirAbsolute(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var files: std.ArrayList([]u8) = .empty;
    errdefer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }

    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".zcov")) continue;
        const full_path = try std.fs.path.join(gpa, &.{ dir_path, entry.name });
        try files.append(gpa, full_path);
    }
    return files.toOwnedSlice(gpa);
}
