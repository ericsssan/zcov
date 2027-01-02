//! Coverage runtime for zig-cov.
//!
//! When a Zig test binary is compiled with:
//!   unit_tests.root_module.fuzz = true;   // + use_llvm = true, link_libc = true
//!
//! ...LLVM emits inline 8-bit counters and a table of the program counters they
//! belong to, in two sections:
//!
//!   __sancov_cntrs   [*]u8     one byte per instrumented block, incremented in
//!                              line (no call); it wraps at 256, so a block
//!                              run 256·k times reads as 0
//!   __sancov_pcs1    [*]usize  the address of each block, index for index
//!
//! This runtime reads both at process exit and writes them to a .zcov file. It
//! also writes them when the process gets SIGABRT (a panic, a failed
//! assertion, a crash Zig's segfault handler turns into an abort) or SIGTERM,
//! so a test that crashes or is terminated keeps its coverage. SIGKILL, which
//! `zig build --test-timeout` uses, cannot be caught: a timed-out test process
//! loses its counters. It defines no `__sanitizer_cov_*` callbacks, which is
//! what lets it coexist with Zig's own fuzzer runtime that `fuzz = true` also
//! links in.
//!
//! Recording the whole table, not just what ran, is the point: a block with a
//! zero counter is a genuine miss, and the table's addresses mark block
//! boundaries so the reporter can expand an executed block across its lines.
//!
//! Environment variables:
//!   ZIG_COV_DIR     Output directory for .zcov files (default: current dir)
//!   ZIG_COV_DEBUG   Print what was recorded
//!   ZIG_COV_LOCK    A lock file; instrumented processes run one at a time
//!   ZCOV_NO_FSYNC   Set to 1 to skip fsync before publishing each .zcov
//!                   (see `serialize`). `zig-cov test` sets it.
//!
//! Build integration: users add to their build.zig:
//!   const coverage = b.option(bool, "coverage", "Enable zig-cov") orelse false;
//!   const rt_path  = b.option([]const u8, "coverage-rt", "zig-cov-rt.o path") orelse null;
//!   if (coverage) {
//!       unit_tests.use_llvm = true;
//!       unit_tests.root_module.fuzz = true;
//!       unit_tests.root_module.link_libc = true;
//!       if (rt_path) |p| unit_tests.root_module.addObjectFile(.{ .cwd_relative = p });
//!   }

const builtin = @import("builtin");
const std = @import("std");
const zcov = @import("zcov_format.zig");
const stops = @import("stops.zig");

// ---------------------------------------------------------------------------
// Instrumentation sections
// ---------------------------------------------------------------------------

/// The linker synthesises start/stop symbols for sections whose names are valid
/// C identifiers; Mach-O spells them differently from ELF.
const section_start_prefix = switch (builtin.object_format) {
    .elf => "__start_",
    .macho => "\x01section$start$__DATA$",
    else => "", // unsupported: bounds resolve empty and nothing is written
};
const section_end_prefix = switch (builtin.object_format) {
    .elf => "__stop_",
    .macho => "\x01section$end$__DATA$",
    else => "",
};

/// Bounds of a section, or an empty slice when the binary was not instrumented.
fn sectionBounds(comptime T: type, comptime name: []const u8) []T {
    if (section_start_prefix.len == 0) return &.{};
    // ELF only synthesises __start_/__stop_ symbols for sections that exist, so
    // referencing them at all fails to link in a binary with no instrumentation.
    // This file's own test binary is exactly that, hence the compile-time guard;
    // the shipped runtime object is not a test build and does reference them.
    if (builtin.is_test) return &.{};
    const start = @extern([*]T, .{ .name = section_start_prefix ++ name, .linkage = .weak }) orelse return &.{};
    const end = @extern([*]T, .{ .name = section_end_prefix ++ name, .linkage = .weak }) orelse return &.{};
    const bytes = @intFromPtr(end) - @intFromPtr(start);
    return start[0 .. bytes / @sizeOf(T)];
}

/// One byte per instrumented block, incremented inline by the instrumentation.
fn counters() []const u8 {
    return sectionBounds(u8, "__sancov_cntrs");
}

/// Runtime address of each instrumented block, parallel to `counters()`.
fn blockPcs() []const usize {
    return sectionBounds(usize, "__sancov_pcs1");
}

// ---------------------------------------------------------------------------
// Exit and signal handling
// ---------------------------------------------------------------------------

var registered: bool = false;

/// What the writer needs that is not safe to work out inside a signal handler
/// (it allocates, takes locks or reads files), worked out once at startup.
const Prepared = struct {
    slide: i64 = 0,
    bin_buf: [std.fs.max_path_bytes]u8 = undefined,
    bin_len: usize = 0,
    dir_buf: [std.fs.max_path_bytes]u8 = undefined,
    dir_len: usize = 0,

    fn binPath(p: *const Prepared) []const u8 {
        return if (p.bin_len > 0) p.bin_buf[0..p.bin_len] else "<unknown>";
    }
    fn outDir(p: *const Prepared) []const u8 {
        return if (p.dir_len > 0) p.dir_buf[0..p.dir_len] else ".";
    }
};
var prepared: Prepared = .{};

fn prepare() void {
    // Nothing to record in an uninstrumented binary; leave the process alone.
    if (counters().len == 0) return;

    prepared.slide = getAslrSlide();
    stops.prepare(blockPcs());

    // Our own executable path, so the reporter knows which binary's debug info
    // to resolve these addresses against.
    const io = std.Io.Threaded.global_single_threaded.io();
    prepared.bin_len = std.process.executablePath(io, &prepared.bin_buf) catch 0;

    if (std.c.getenv("ZIG_COV_DIR")) |cstr| {
        const dir = std.mem.span(cstr);
        if (dir.len <= prepared.dir_buf.len) {
            @memcpy(prepared.dir_buf[0..dir.len], dir);
            prepared.dir_len = dir.len;
        }
    }

    installSignalHandlers();
}

fn writeCoverageOnExit() callconv(.c) void {
    exitWrite(&exitWriteReport);
}

/// The exit-time write goes through the same once-only gate as the fatal
/// signal handler, so a SIGTERM/SIGABRT that arrives on another thread while
/// it runs waits for the .zcov to be complete before the process dies, and
/// does not write a second one. Fatal signals are blocked on this thread for
/// the duration, so one aimed at this thread is held until the write is done
/// and is then delivered (the handler sees the write finished and re-raises).
fn exitWrite(writeFn: *const fn () void) void {
    var mask = std.posix.sigemptyset();
    for (fatal_signals) |sig| std.posix.sigaddset(&mask, sig);
    var old = std.posix.sigemptyset();
    _ = std.c.pthread_sigmask(std.posix.SIG.BLOCK, &mask, &old);
    defer _ = std.c.pthread_sigmask(std.posix.SIG.SETMASK, &old, &old);
    _ = fatalWriteOnce(writeFn, fatal_wait_ns);
}

fn exitWriteReport() void {
    writeCoverage(@frameAddress()) catch |err| {
        markLost();
        switch (err) {
            error.FileExists => std.debug.print(
                "zig-cov: not writing coverage: {s}/coverage-{d}.zcov already exists (zig-cov never replaces a .zcov; delete it or use a clean directory)\n",
                .{ prepared.outDir(), std.c.getpid() },
            ),
            else => std.debug.print("zig-cov: failed to write coverage: {}\n", .{err}),
        }
    };
}

/// Leave `coverage-<pid>.lost` in zig-cov's directory, so that `zig-cov test`
/// knows this process's coverage is missing without reading what it printed.
/// The file is empty, so it can usually be made where the capture could not (a
/// file size limit, a full disk). Without ZIG_COV_DIR there is nobody to tell.
/// Async-signal-safe, like `writeRaw`.
fn markLost() void {
    if (prepared.dir_len == 0) return;
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(
        &path_buf,
        "{s}/coverage-{d}" ++ zcov.lost_suffix,
        .{ prepared.outDir(), std.c.getpid() },
        0,
    ) catch return;
    const fd = std.c.open(path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd >= 0) _ = std.c.close(fd);
}

noinline fn writeCoverage(frame: usize) !void {
    const cntrs = counters();
    const pcs = blockPcs();
    if (cntrs.len == 0 or pcs.len == 0) return; // not instrumented

    if (cntrs.len != pcs.len) {
        std.debug.print(
            "zig-cov: counter/PC table length mismatch ({d} != {d}); skipping\n",
            .{ cntrs.len, pcs.len },
        );
        markLost();
        return;
    }

    if (std.c.getenv("ZIG_COV_DEBUG") != null) {
        var hit: usize = 0;
        for (cntrs) |c| if (c != 0) {
            hit += 1;
        };
        std.debug.print(
            "zig-cov[debug]: {d}/{d} blocks executed; writing to {s}\n",
            .{ hit, cntrs.len, prepared.outDir() },
        );
    }

    try writeRaw(frame);
}

/// Write the .zcov file, with the calls that had not returned as the stack from
/// `frame` up shows them (see stops.zig). Async-signal-safe: no allocation, no
/// locks, no stdio.
noinline fn writeRaw(frame: usize) !void {
    const cntrs = counters();
    const pcs = blockPcs();
    if (cntrs.len == 0 or pcs.len == 0) return;
    if (cntrs.len != pcs.len) return error.CountMismatch;

    // The PID is taken now, not at startup, so a forked child that exits
    // writes its own file instead of overwriting its parent's.
    var path_buf: [std.fs.max_path_bytes + 1]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(
        &path_buf,
        "{s}/coverage-{d}.zcov",
        .{ prepared.outDir(), std.c.getpid() },
        0,
    );
    // `pcs` is []const usize; writeAddrs widens it to the format's u64 on
    // 32-bit targets.
    const found: ?[]const usize = switch (stops.atOnce(frame)) {
        .known => |addresses| addresses,
        .never_known => null,
        // Waiting for them to end comes after the file is there, as one of
        // them can end the process first.
        .others => return zcov.writeAddrsThen(path, prepared.slide, prepared.binPath(), pcs, cntrs, &stops.collect, frame),
    };
    try zcov.writeAddrs(path, prepared.slide, prepared.binPath(), pcs, cntrs, found);
}

const fatal_signals = [_]std.posix.SIG{ .ABRT, .TERM };

/// The once-only write gate, and who holds it: 0 = nobody has written yet,
/// `fatal_done` = the write has returned, anything else = pthread_self() of
/// the thread writing now (the exit path or a fatal signal handler). Taking
/// the gate and recording the writer is one cmpxchg, so there is no moment
/// when the gate is taken but the writer unknown. Never reset within a
/// process, so the file is written once; a later fatal signal on another
/// thread waits for that write to finish, so the process does not die
/// half-way through it. A forked child starts again at 0 (see
/// `resetFatalStateInChild`): it writes its own coverage-<pid>.zcov.
var fatal_state = std.atomic.Value(usize).init(0);
const fatal_done: usize = std.math.maxInt(usize);

extern "c" fn sched_yield() c_int;
// pthread_t is an opaque pointer on macOS and an unsigned long on glibc and
// musl Linux, the targets zig-cov supports; both fit a usize, and on these
// libcs two pthread_t values name the same thread exactly when they are
// bitwise equal, so == is a valid stand-in for pthread_equal. It is never 0
// or all-ones (a thread pointer / TCB address), so it cannot collide with the
// gate's 0 and `fatal_done` values.
extern "c" fn pthread_self() usize;
extern "c" fn pthread_atfork(
    prepare: ?*const fn () callconv(.c) void,
    parent: ?*const fn () callconv(.c) void,
    child: ?*const fn () callconv(.c) void,
) c_int;

/// How long a fatal signal handler on another thread waits for the writer
/// before it gives up. Long enough for a large .zcov on a slow disk or NFS;
/// bounded so a writer that is stuck turns into a crash, not a hang.
///
/// Worst case: a SIGTERM or SIGABRT on one thread while another thread's write
/// is blocked (a hung NFS mount, say) holds the process up for the full 5 s
/// before the signal's default action runs. The .zcov is then not written
/// (only its temporary `*.tmp` file may remain; see `zcov.tmp_suffix`), never truncated.
const fatal_wait_ns: u64 = 5 * std.time.ns_per_s;

/// CLOCK_MONOTONIC in nanoseconds, or null if the clock cannot be read.
/// clock_gettime is async-signal-safe.
fn monotonicNs() ?u64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts) != 0) return null;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Run `writeFn` for the first caller only. A later caller on the writing
/// thread (re-entered from inside the write) returns at once; one on another
/// thread waits until the write has returned or `max_wait_ns` has passed (or
/// at once if the clock cannot be read, so the wait is never unbounded).
/// Returns whether the write is known to be finished.
fn fatalWriteOnce(writeFn: *const fn () void, max_wait_ns: u64) bool {
    // pthread_self is not on POSIX's async-signal-safe list, but on the
    // supported libcs it only reads the thread pointer: no locks, no
    // allocation, so it is safe in this signal handler path.
    const self = pthread_self();
    if (fatal_state.cmpxchgStrong(0, self, .acq_rel, .acquire) == null) {
        writeFn();
        fatal_state.store(fatal_done, .release);
        return true;
    }
    const start = monotonicNs() orelse return fatal_state.load(.acquire) == fatal_done;
    while (true) {
        const state = fatal_state.load(.acquire);
        if (state == fatal_done) return true;
        if (state == self) return false; // re-entered on the writing thread
        const now = monotonicNs() orelse return false;
        if (now -% start >= max_wait_ns) return false;
        _ = sched_yield();
    }
}

/// pthread_atfork child handler: only the forking thread survives a fork, so
/// a write another thread had in progress will never finish in the child.
fn resetFatalStateInChild() callconv(.c) void {
    fatal_state.store(0, .monotonic);
    stops.inChild();
}

fn beforeFork() callconv(.c) void {
    stops.beforeFork();
}

fn fatalWrite() void {
    writeRaw(@frameAddress()) catch |err| {
        markLost();
        // stdio is not safe here; write(2) a fixed message to stderr.
        const msg = switch (err) {
            error.FileExists => "zig-cov: not writing coverage: the .zcov already exists (zig-cov never replaces one; delete it or use a clean directory)\n",
            else => "zig-cov: failed to write coverage\n",
        };
        _ = std.c.write(2, msg.ptr, msg.len);
    };
}
/// Install the handler only where the signal still has its default action. A
/// signal the program ignores stays ignored, and a handler the program (or a
/// library) set up first stays in charge.
fn installSignalHandlers() void {
    // Block every fatal signal while the handler runs, so a second one on
    // the same thread waits until the first handler has finished.
    var mask = std.posix.sigemptyset();
    for (fatal_signals) |sig| std.posix.sigaddset(&mask, sig);
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onFatalSignal },
        .mask = mask,
        // A write interrupted by SIGTERM-and-continue elsewhere in the
        // program should not see EINTR because of us.
        .flags = std.posix.SA.RESTART,
    };
    for (fatal_signals) |sig| {
        var old: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &old);
        if (!isDefaultAction(old)) continue;
        std.posix.sigaction(sig, &act, null);
    }
}

fn isDefaultAction(act: std.posix.Sigaction) bool {
    if (act.flags & std.posix.SA.SIGINFO != 0) return false; // a sigaction-style handler
    return act.handler.handler == std.posix.SIG.DFL;
}

/// Only ever installed over the default action (see installSignalHandlers).
/// Save the counters, then put the default action back and raise the signal
/// again, so the process ends exactly as it would have without zig-cov (the
/// exit status still says "killed by SIGABRT").
fn onFatalSignal(sig: std.posix.SIG) callconv(.c) void {
    // Whatever was interrupted may be about to read errno.
    const errno_ptr = std.c._errno();
    const saved_errno = errno_ptr.*;
    defer errno_ptr.* = saved_errno;

    _ = fatalWriteOnce(&fatalWrite, fatal_wait_ns);
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(sig, &dfl, null);
    // The signal is blocked while this handler runs, so the re-raised one is
    // delivered, with the default action, as soon as this returns.
    _ = std.c.raise(sig);
}

/// Registered as an ELF `.init_array` / Mach-O `__mod_init_func` entry, which
/// the C runtime calls before main. Using a constructor rather than a
/// `__sanitizer_cov_*` callback avoids clashing with Zig's fuzzer runtime.
fn registerAtExit() callconv(.c) void {
    if (registered) return;
    registered = true;
    // Only instrumented binaries take part; an uninstrumented one has no
    // fuzzer to race with and nothing to record.
    readEnvThenWait(counters().len != 0, &serialize);
    prepare();
    _ = atexit(&writeCoverageOnExit);
    _ = pthread_atfork(&beforeFork, null, &resetFatalStateInChild);
}

/// Read ZCOV_NO_FSYNC, then call `wait` (serialize) if `instrumented`. The
/// read comes first, before serialize() can block, and never in the exit or
/// signal path. Split out so a test can pin that order.
fn readEnvThenWait(instrumented: bool, wait: *const fn () void) void {
    if (std.c.getenv("ZCOV_NO_FSYNC")) |v| zcov.skip_fsync = std.mem.eql(u8, std.mem.span(v), "1");
    if (instrumented) wait();
}

/// Wait until no other instrumented process of this `zig-cov test` run is
/// alive, then hold that position until this process exits.
///
/// Two fuzz-instrumented test binaries starting together in one cache
/// directory race in Zig's fuzzer setup on macOS, and one dies with "failed to
/// create file 'tmp/libfuzzer.log': FileNotFound". Ordering the run steps in
/// the build graph would avoid that, but there a failed test marks every later
/// run "transitive failure", so those never run and their coverage is lost.
/// An exclusive flock taken here, before main and so before the fuzzer is set
/// up, orders the processes instead: the kernel releases it when the process
/// ends, whether it passed, failed or crashed, and the next one goes on.
///
/// The variable is removed once the lock is held, so a process this one
/// starts does not wait for it to finish.
fn serialize() void {
    const path = std.c.getenv("ZIG_COV_LOCK") orelse return;
    const debug = std.c.getenv("ZIG_COV_DEBUG") != null;
    const fd = std.c.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, @as(std.c.mode_t, 0o600));
    if (fd < 0) {
        if (debug) std.debug.print("zig-cov[debug]: cannot open ZIG_COV_LOCK {s}: {t}; not waiting for other test processes\n", .{ path, std.posix.errno(-1) });
        return;
    }
    while (std.c.flock(fd, std.c.LOCK.EX) != 0) {
        const err = std.posix.errno(-1);
        if (err == .INTR) continue;
        if (debug) std.debug.print("zig-cov[debug]: cannot lock ZIG_COV_LOCK {s}: {t}; not waiting for other test processes\n", .{ path, err });
        break;
    }
    _ = unsetenv("ZIG_COV_LOCK");
    // fd stays open: closing it would release the lock.
}

extern fn unsetenv(name: [*:0]const u8) c_int;

const ctor_section = switch (builtin.object_format) {
    .elf => ".init_array",
    .macho => "__DATA,__mod_init_func",
    else => ".init_array",
};

export const zig_cov_ctor: *const fn () callconv(.c) void linksection(ctor_section) = &registerAtExit;

/// Returns the ASLR slide for the current process.
/// The slide is subtracted from runtime PCs to get virtual addresses that
/// match the addresses stored in DWARF debug information.
fn getAslrSlide() i64 {
    const runtime_addr: usize = @intFromPtr(&registerAtExit);
    const io = std.Io.Threaded.global_single_threaded.io();
    const si = std.debug.getSelfDebugInfo() catch return 0;
    const slide = si.getModuleSlide(io, runtime_addr) catch return 0;
    return @intCast(slide);
}

extern fn atexit(callback: *const fn () callconv(.c) void) c_int;

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "section bounds are empty without instrumentation" {
    // In a test build the section lookup is compiled out (see sectionBounds),
    // which is also what an uninstrumented binary looks like at runtime: the
    // runtime must treat it as "nothing to record" rather than misbehaving.
    try std.testing.expectEqual(@as(usize, 0), counters().len);
    try std.testing.expectEqual(@as(usize, 0), blockPcs().len);
}

test {
    _ = stops;
}

test "a child forked while another thread is alive does not know its calls" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    registerAtExit(); // registers the fork handlers, if the constructor has not
    // Once the thread is gone: what the fork saw stays, and other tests call
    // the child's handler here.
    defer stops.beforeFork();
    var done: std.atomic.Value(bool) = .init(false);
    const thread = try std.Thread.spawn(.{}, struct {
        fn wait(d: *std.atomic.Value(bool)) void {
            while (!d.load(.acquire)) _ = sched_yield();
        }
    }.wait, .{&done});
    defer thread.join();
    defer done.store(true, .release);
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(if (stops.lostThreads()) 0 else 1);
    var status: c_int = 0;
    try std.testing.expectEqual(pid, std.c.waitpid(pid, &status, 0));
    try std.testing.expectEqual(0, status);
}

test "writeCoverage is a no-op without instrumentation" {
    // Must not write a file or fail when there is no coverage data.
    try writeCoverage(@frameAddress());
}

test "registerAtExit is idempotent" {
    const saved = registered;
    defer registered = saved;
    registered = false;
    registerAtExit();
    try std.testing.expect(registered);
    registerAtExit(); // must not register a second handler
    try std.testing.expect(registered);
}

var skip_fsync_seen_by_wait: ?bool = null;
fn recordSkipFsync() void {
    skip_fsync_seen_by_wait = zcov.skip_fsync;
}

extern fn setenv(name: [*:0]const u8, value: [*:0]const u8, overwrite: c_int) c_int;

test "ZCOV_NO_FSYNC is read before serialize() runs" {
    const saved = zcov.skip_fsync;
    defer zcov.skip_fsync = saved;
    defer _ = unsetenv("ZCOV_NO_FSYNC");
    zcov.skip_fsync = false;
    skip_fsync_seen_by_wait = null;
    try std.testing.expectEqual(@as(c_int, 0), setenv("ZCOV_NO_FSYNC", "1", 1));
    readEnvThenWait(true, &recordSkipFsync);
    try std.testing.expectEqual(@as(?bool, true), skip_fsync_seen_by_wait);
    // Uninstrumented: still read, but no wait.
    zcov.skip_fsync = false;
    skip_fsync_seen_by_wait = null;
    readEnvThenWait(false, &recordSkipFsync);
    try std.testing.expect(zcov.skip_fsync);
    try std.testing.expectEqual(@as(?bool, null), skip_fsync_seen_by_wait);
}

var fatal_test_writes = std.atomic.Value(u32).init(0);
fn countingWrite() void {
    _ = fatal_test_writes.fetchAdd(1, .monotonic);
    // Long enough that the other thread arrives while this one is writing.
    var i: u32 = 0;
    while (i < 1000) : (i += 1) _ = sched_yield();
}

test "two overlapping fatal signals write the .zcov only once" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(0, .monotonic);
    fatal_test_writes.store(0, .monotonic);

    const t = try std.Thread.spawn(.{}, signalWhileWriting, .{});
    try std.testing.expect(fatalWriteOnce(&countingWrite, fatal_wait_ns));
    // The second caller returns only after the write is finished.
    try std.testing.expectEqual(fatal_done, fatal_state.load(.acquire));
    t.join();
    try std.testing.expect(fatalWriteOnce(&countingWrite, fatal_wait_ns)); // a later signal does not write either
    try std.testing.expectEqual(@as(u32, 1), fatal_test_writes.load(.monotonic));
}

fn signalWhileWriting() void {
    _ = fatalWriteOnce(&countingWrite, fatal_wait_ns);
}

test "a fatal signal during the exit-time write waits for it and does not write again" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(0, .monotonic);
    fatal_test_writes.store(0, .monotonic);

    // The exit path takes the gate first; the "signal handler" on another
    // thread starts while the exit write is still yielding.
    exitWrite(&countingWrite);
    const t = try std.Thread.spawn(.{}, signalWhileWriting, .{});
    t.join();
    try std.testing.expectEqual(fatal_done, fatal_state.load(.acquire));
    try std.testing.expectEqual(@as(u32, 1), fatal_test_writes.load(.monotonic));

    // And the other order: the handler waits on an exit write in progress.
    fatal_state.store(0, .monotonic);
    fatal_test_writes.store(0, .monotonic);
    const w = try std.Thread.spawn(.{}, exitWrite, .{&countingWrite});
    while (fatal_state.load(.acquire) == 0) _ = sched_yield();
    try std.testing.expect(fatalWriteOnce(&countingWrite, fatal_wait_ns));
    try std.testing.expectEqual(fatal_done, fatal_state.load(.acquire));
    w.join();
    try std.testing.expectEqual(@as(u32, 1), fatal_test_writes.load(.monotonic));
}

test "the fatal-handler wait gives up on a writer that never finishes" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(1, .monotonic); // a writer on another thread that is stuck
    fatal_test_writes.store(0, .monotonic);
    try std.testing.expect(!fatalWriteOnce(&countingWrite, 10 * std.time.ns_per_ms));
    try std.testing.expectEqual(@as(u32, 0), fatal_test_writes.load(.monotonic));
}

test "a fatal signal re-entered on the writing thread does not wait" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(pthread_self(), .monotonic); // this thread is mid-write
    fatal_test_writes.store(0, .monotonic);
    const t0 = monotonicNs().?;
    // With a one-minute budget, only the same-thread check can return quickly.
    try std.testing.expect(!fatalWriteOnce(&countingWrite, 60 * std.time.ns_per_s));
    try std.testing.expect(monotonicNs().? - t0 < std.time.ns_per_s);
    try std.testing.expectEqual(@as(u32, 0), fatal_test_writes.load(.monotonic));
}

fn slowWrite() void {
    _ = fatal_test_writes.fetchAdd(1, .monotonic);
    const t0 = monotonicNs().?; // longer than the old ~0.1 s yield bound
    while (monotonicNs().? - t0 < 200 * std.time.ns_per_ms) _ = sched_yield();
}

test "a fatal signal on another thread waits for a slow write to finish" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(0, .monotonic);
    fatal_test_writes.store(0, .monotonic);
    const w = try std.Thread.spawn(.{}, fatalWriteOnceIgnore, .{&slowWrite});
    while (fatal_state.load(.acquire) == 0) _ = sched_yield();
    try std.testing.expect(fatalWriteOnce(&countingWrite, fatal_wait_ns));
    try std.testing.expectEqual(fatal_done, fatal_state.load(.acquire));
    w.join();
    try std.testing.expectEqual(@as(u32, 1), fatal_test_writes.load(.monotonic));
}

fn fatalWriteOnceIgnore(writeFn: *const fn () void) void {
    _ = fatalWriteOnce(writeFn, fatal_wait_ns);
}

test "a forked child resets the write gate" {
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(1, .monotonic); // a write in progress on some thread
    resetFatalStateInChild();
    try std.testing.expectEqual(@as(usize, 0), fatal_state.load(.monotonic));
}

test "fork() runs the registered pthread_atfork handler in the child" {
    // registerAtExit (the constructor) registered the handler at startup.
    const saved = fatal_state.load(.monotonic);
    defer fatal_state.store(saved, .monotonic);
    fatal_state.store(1, .monotonic); // the gate is busy in the parent
    const pid = std.c.fork();
    try std.testing.expect(pid >= 0);
    if (pid == 0) std.c._exit(@intFromBool(fatal_state.load(.monotonic) != 0));
    var status: c_int = 0;
    while (std.c.waitpid(pid, &status, 0) < 0) {
        if (std.posix.errno(-1) != .INTR) return error.WaitpidFailed;
    }
    const st: u32 = @bitCast(status);
    try std.testing.expect(std.posix.W.IFEXITED(st));
    try std.testing.expectEqual(@as(u32, 0), std.posix.W.EXITSTATUS(st));
    try std.testing.expectEqual(@as(usize, 1), fatal_state.load(.monotonic)); // parent untouched
}
