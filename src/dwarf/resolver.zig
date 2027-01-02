//! Resolves PC addresses to source file:line locations using DWARF debug info,
//! and enumerates all coverable lines from the DWARF line-number tables.
//!
//! Uses Zig's standard library (std.debug.Info) which supports ELF (Linux)
//! and Mach-O (macOS) out of the box.

const std = @import("std");
const builtin = @import("builtin");
const branches = @import("../branches.zig");
const cfg_binary = @import("../cfg/binary.zig");
const flow = @import("../cfg/flow.zig");
const Sources = @import("../sources.zig").Sources;
const stale = @import("../stale.zig");
const FunctionCoverage = @import("../coverage.zig").FunctionCoverage;
/// Whether this is 0.17. Development builds of 0.18 sort below 0.18.0, so
/// only the major and minor numbers are compared.
const is_0_17 = builtin.zig_version.major == 0 and builtin.zig_version.minor < 18;
/// Where the DWARF reader comes from: std, or on 0.17 the copy in `std/`.
const debug = if (is_0_17) @import("std/debug.zig") else std.debug;

pub const ResolvedLocation = struct {
    /// Absolute or relative path to the source file.
    file: []const u8,
    /// 1-based line number (0 = unknown).
    line: u32,
    /// 1-based column (0 = unknown).
    column: u32,
};

pub const ResolvedFunction = struct {
    file: []const u8,
    /// `DW_AT_name`: the declaration's own name, without its containers.
    decl_name: []const u8,
    /// Whether there may be several functions under this name
    /// (`branches.copiedFunctionLines`).
    copied: bool,
    /// Entry address in the binary. Null when there is no entry counter.
    address: ?u64,
    coverage: FunctionCoverage,
};

pub const ResolveError = debug.Info.LoadError || debug.Info.ResolveAddressesError || std.Io.Dir.StatFileError || error{
    InvalidBinaryPath,
    InvalidBinaryFile,
    AddressSlideOutOfRange,
    OutOfMemory,
    NoDebugInfo,
};

/// Resolves a batch of PC addresses (runtime, with ASLR slide applied) to
/// source locations.
///
/// `slide` is the ASLR slide stored in the .zcov file: subtract it from
/// each runtime PC to get the virtual address in the binary.
///
/// `pcs` should ideally be sorted ascending for best performance.
///
/// Returns a slice of ResolvedLocation parallel to `pcs`. Caller owns the
/// result; free with `allocator.free(result)` (and free each non-"<unknown>"
/// `.file`).
pub fn resolveAddresses(
    allocator: std.mem.Allocator,
    sources: *Sources,
    bin_path: []const u8,
    slide: i64,
    pcs: []const u64,
) ResolveError![]ResolvedLocation {
    if (pcs.len == 0) return &.{};
    const io = sources.io;

    // coverage and info must live in this frame: info.coverage points at coverage.
    var coverage: debug.Coverage = .init;
    defer coverage.deinit(allocator);
    var handle = try openBinary(io, bin_path);
    defer handle.dir.close(io);
    var info = try loadInfo(allocator, io, handle.path, &coverage);
    defer deinitDebugFile(&info, allocator, io);

    return resolvePcs(allocator, sources, &info, slide, pcs);
}

/// Line, block, and function records resolved from one coverage capture.
pub const Analysis = struct {
    /// How many counters the binary has, one per instrumented block. Null when
    /// its format does not say.
    counters_len: ?u64 = null,
    /// One entry per input PC, in input order.
    hits: []ResolvedLocation,
    /// One entry per coverable source line (whether hit or not). Feeding these
    /// through `Builder.recordCoverable` turns unhit lines into real misses.
    coverable: []ResolvedLocation,
    /// Where each instrumented block lives, parallel to the `block_pcs` passed
    /// in. This is a direct lookup of the block's own address, so callers can
    /// attribute exact block counts to files without any line inference.
    blocks: []ResolvedLocation,
    /// One entry per line left out of `coverable` because the counters could
    /// not settle whether it ran (an untested switch prong, code after a `try`
    /// whose error path ran). Reported as a count, so the figures do not hide
    /// how much they leave out.
    unsettled: []ResolvedLocation = &.{},
    functions: []ResolvedFunction = &.{},
    /// Line tables that could not be read, so their lines are missing from all
    /// of the above.
    unreadable_line_tables: usize = 0,
    /// See `flow.Result.optimised`.
    optimised: bool = false,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *Analysis) void {
        freeLocations(self.allocator, self.hits);
        freeLocations(self.allocator, self.coverable);
        freeLocations(self.allocator, self.blocks);
        freeLocations(self.allocator, self.unsettled);
        freeFunctions(self.allocator, self.functions);
        self.* = undefined;
    }
};

/// Resolve the hit PCs AND enumerate every coverable line from the binary's
/// DWARF line-number tables, in a single load of the debug info.
///
/// On ELF the whole binary is enumerated. On Mach-O debug info is split across
/// per-object-file DWARF that is loaded lazily while resolving `pcs`, so only
/// object files touched by `pcs` are enumerated — i.e. coverable lines are
/// reported for files that had at least one hit.
/// `block_pcs` is every instrumented block's runtime address and `counts` its
/// execution count, index for index — exactly what the runtime recorded.
///
/// Most code has no counter of its own, so whether a line ran is worked out
/// from the machine code: each instrumented function is decoded into basic
/// blocks, and the counters are propagated through its control flow (see
/// `cfg/flow.zig`). A line is hit when one of its line-table rows starts in a
/// block that ran, and missed when all of them start in blocks that did not.
/// Lines the control flow cannot settle (an untested `switch` prong has no
/// counter, for instance) are left out rather than guessed. Functions that
/// cannot be decoded fall back to address order: a row counts as run when the
/// last counter before it in memory fired.
pub fn analyze(
    allocator: std.mem.Allocator,
    sources: *Sources,
    bin_path: []const u8,
    slide: i64,
    block_pcs: []const u64,
    counts: []const u8,
    /// Runtime addresses where the calls that had not returned would have gone
    /// on, or null when that is not known.
    stops: ?[]const u64,
    /// Gets the path of each source that does not parse. What depends on
    /// reading it is left unsettled.
    unparsed: *std.BufSet,
) ResolveError!Analysis {
    const io = sources.io;
    sources.setBinary(bin_path);
    // Executed subset, in the same address space as `block_pcs`.
    var hit_list: std.ArrayList(u64) = .empty;
    defer hit_list.deinit(allocator);
    if (block_pcs.len == counts.len) {
        for (block_pcs, counts) |pc, c| {
            if (c != 0) try hit_list.append(allocator, pc);
        }
    }
    const pcs = hit_list.items;
    var coverage: debug.Coverage = .init;
    defer coverage.deinit(allocator);
    var handle = try openBinary(io, bin_path);
    defer handle.dir.close(io);
    var info = try loadInfo(allocator, io, handle.path, &coverage);
    defer deinitDebugFile(&info, allocator, io);

    // Before any line is looked up: 0.17's line tables need repair.
    if (is_0_17) {
        // Loads every Mach-O object file that the blocks lie in.
        for (block_pcs) |pc| _ = try translate(&info, allocator, io, try vaddrOf(pc, slide));
        try repairFunctionStarts(allocator, sources, &info, unparsed);
    }

    // Locations of the blocks that actually executed.
    const hit_starts = if (pcs.len == 0)
        try allocator.alloc(ResolvedLocation, 0)
    else
        try resolvePcs(allocator, sources, &info, slide, pcs);
    defer freeLocations(allocator, hit_starts);

    // Control flow of the instrumented functions, decoded from the machine
    // code. Best effort: without it every line falls back to address order.
    var image: ?cfg_binary.Image = if (block_pcs.len > 0 and block_pcs.len == counts.len)
        try cfg_binary.load(allocator, mappedBinary(&info))
    else
        null;
    defer if (image) |*im| im.deinit(allocator);
    var stopped: flow.Stops = .{ .at = null, .counts = if (block_pcs.len == counts.len) counts else &.{} };
    const stop_addrs = try allocator.dupe(u64, stops orelse &.{});
    defer allocator.free(stop_addrs);
    if (stops != null) {
        for (stop_addrs) |*a| a.* = try vaddrOf(a.*, slide);
        std.mem.sort(u64, stop_addrs, {}, std.sort.asc(u64));
        stopped.at = stop_addrs;
    }

    // Warm-up pass. On Mach-O, translating an address can load a new object
    // file into `mf.ofiles`, and that map's values move when it grows — which
    // would invalidate the `*Dwarf` pointers used below as object identity.
    // Touching every address first means no later step inserts, so the pointers
    // taken afterwards stay valid.
    for (block_pcs) |pc| _ = try translate(&info, allocator, io, try vaddrOf(pc, slide));
    if (image) |im| for (im.functions) |f| {
        _ = try translate(&info, allocator, io, f.addr);
    };

    // A malformed line program should not sink the whole report, but what it
    // leaves out is counted.
    var coverable_keys: std.ArrayList(AddrKey) = .empty;
    defer coverable_keys.deinit(allocator);
    var unreadable: usize = 0;
    var coverable = try enumerateCoverable(allocator, sources, &info, &coverable_keys, &unreadable);
    errdefer freeLocations(allocator, coverable);

    // Location of every block, in the order they were passed in.
    const blocks = if (block_pcs.len == 0)
        try allocator.alloc(ResolvedLocation, 0)
    else
        try resolvePcs(allocator, sources, &info, slide, block_pcs);
    errdefer freeLocations(allocator, blocks);

    // Record only probes at the linked function entry. A counter inside the
    // body cannot establish the entry count, even if its line is also the
    // first source line of the function.
    var function_entries: std.AutoHashMapUnmanaged(AddrKey, FunctionEntry) = .empty;
    defer function_entries.deinit(allocator);
    if (image) |im| for (block_pcs, counts) |pc, count| {
        const addr = try vaddrOf(pc, slide);
        const f = im.functions[cfg_binary.find(im.functions, addr) orelse continue];
        if (f.addr != addr or f.name.len == 0) continue;
        const key = try translate(&info, allocator, io, addr) orelse continue;
        const entry = try function_entries.getOrPut(allocator, key);
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .name = f.name, .count = count, .address = addr };
        } else {
            // A single physical entry must have a single counter.
            entry.value_ptr.count = null;
        }
    };
    const functions = try enumerateFunctions(allocator, sources, &info, &function_entries, unparsed);
    errdefer freeFunctions(allocator, functions);

    if (block_pcs.len == 0 or coverable.len != coverable_keys.items.len) {
        // No instrumentation found, an object format we cannot decode, or the
        // enumeration bailed part way: mark just the lines the PCs resolved to.
        var hits = try dupeLocations(allocator, hit_starts);
        errdefer freeLocations(allocator, hits);
        hits = try dropPastEof(allocator, sources, hits);
        coverable = try dropPastEof(allocator, sources, coverable);
        return .{ .counters_len = countersLen(image), .hits = hits, .coverable = coverable, .blocks = blocks, .functions = functions, .unreadable_line_tables = unreadable, .allocator = allocator };
    }

    const within = if (image) |im| try otherCopies(allocator, &info, io, im, stop_addrs, coverable, coverable_keys.items) else try allocator.alloc([2]u64, 0);
    defer allocator.free(within);
    stopped.within = within;
    var flow_result: ?flow.Result = null;
    defer if (flow_result) |*r| r.deinit(allocator);
    var flow_fns: std.ArrayList(u32) = .empty; // functions the flow analysis covered
    defer flow_fns.deinit(allocator);
    if (image) |im| {
        const probes = try allocator.alloc(flow.Probe, block_pcs.len);
        defer allocator.free(probes);
        for (block_pcs, counts, probes) |pc, c, *pr| pr.* = .{ .addr = try vaddrOf(pc, slide), .executed = c != 0 };
        std.mem.sort(flow.Probe, probes, {}, flow.Probe.lessThan);
        flow_result = try flow.analyze(allocator, im, probes, stopped);
        for (flow_result.?.regions, 0..) |r, i| {
            if (r.function != i) continue;
            try flow_fns.append(allocator, @intCast(cfg_binary.find(im.functions, r.start) orelse continue));
        }
    }

    // Map both the executed PCs and every block start into DWARF address space.
    var exec_keys: std.ArrayList(AddrKey) = .empty;
    defer exec_keys.deinit(allocator);
    for (pcs) |pc| {
        if (try translate(&info, allocator, io, try vaddrOf(pc, slide))) |k| try exec_keys.append(allocator, k);
    }

    var block_keys: std.ArrayList(AddrKey) = .empty;
    defer block_keys.deinit(allocator);
    for (block_pcs) |pc| {
        if (try translate(&info, allocator, io, try vaddrOf(pc, slide))) |k| try block_keys.append(allocator, k);
    }

    // Where each analysed function's code sits in DWARF address space, so a
    // line-table row can be traced back to the machine code it describes.
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);
    if (image) |im| for (flow_fns.items) |fi| {
        const f = im.functions[fi];
        const k = try translate(&info, allocator, io, f.addr) orelse continue;
        try spans.append(allocator, .{ .obj = k.obj, .addr = k.addr, .len = f.code.len, .vaddr = f.addr });
    };
    std.mem.sort(Span, spans.items, {}, Span.lessThan);

    const input: AttributionInput = .{
        .image = if (image) |im| im else null,
        .flow_fns = flow_fns.items,
        .spans = spans.items,
        .exec_keys = exec_keys.items,
        .block_keys = block_keys.items,
        .coverable = coverable,
        .coverable_keys = coverable_keys.items,
        .block_pcs = block_pcs,
        .counts = counts,
        .blocks = blocks,
        .slide = slide,
        .stops = stopped,
        .unparsed = unparsed,
    };
    var unsettled: std.ArrayList(ResolvedLocation) = .empty;
    errdefer {
        for (unsettled.items) |loc| allocator.free(loc.file);
        unsettled.deinit(allocator);
    }
    const lines = try judgeLines(allocator, sources, &info, input, flow_result, &unsettled);
    coverable = lines.coverable;
    var hits = lines.hits;
    errdefer freeLocations(allocator, hits);
    var left_out = try unsettled.toOwnedSlice(allocator);
    errdefer freeLocations(allocator, left_out);
    // Only now: `coverable` must stay parallel to `coverable_keys` until the
    // attribution above is done.
    hits = try dropPastEof(allocator, sources, hits);
    coverable = try dropPastEof(allocator, sources, coverable);
    left_out = try dropPastEof(allocator, sources, left_out);
    return .{ .counters_len = countersLen(image), .hits = hits, .coverable = coverable, .blocks = blocks, .unsettled = left_out, .functions = functions, .unreadable_line_tables = unreadable, .optimised = lines.optimised, .allocator = allocator };
}

/// A runtime address in the binary's own address space.
pub fn vaddrOf(pc: u64, slide: i64) error{AddressSlideOutOfRange}!u64 {
    // LLVM uses 1 for a discarded block's address. It is a placeholder in
    // the PC table and has no virtual address to rebase.
    if (pc == 1) return 0;
    // @abs returns an unsigned magnitude, including for the minimum i64.
    return if (slide >= 0)
        std.math.sub(u64, pc, @abs(slide)) catch error.AddressSlideOutOfRange
    else
        std.math.add(u64, pc, @abs(slide)) catch error.AddressSlideOutOfRange;
}

// ---------------------------------------------------------------------------
// Internals
// ---------------------------------------------------------------------------

/// What `attribute` works from, the same for every reading of the counters.
const AttributionInput = struct {
    image: ?cfg_binary.Image,
    flow_fns: []const u32,
    spans: []const Span,
    exec_keys: []const AddrKey,
    block_keys: []const AddrKey,
    coverable: []ResolvedLocation,
    coverable_keys: []const AddrKey,
    block_pcs: []const u64,
    counts: []const u8,
    blocks: []const ResolvedLocation,
    slide: i64,
    stops: flow.Stops,
    unparsed: *std.BufSet,
};

/// The lines that ran, and the rows of every line that has a verdict. Each line
/// left without one is appended to `unsettled`. Takes ownership of
/// `in.coverable` on success.
fn judgeLines(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    in: AttributionInput,
    flow_result: ?flow.Result,
    unsettled: *std.ArrayList(ResolvedLocation),
) ResolveError!struct { coverable: []ResolvedLocation, hits: []ResolvedLocation, optimised: bool } {
    // The optimiser can merge the increments of several paths into one, or
    // leave the table naming other code than the increment's, and then lines
    // that ran come out missed. Read the counters a second time, from the code
    // that increments them, and leave out the missed lines which that finds to
    // have run. It is no proof that they ran: where a jump table's edge is not
    // known, an increment can be taken for another counter's.
    var by_increment: ?flow.Result = if (in.image) |im| try followIncrements(allocator, im, in) else null;
    defer if (by_increment) |*result| result.deinit(allocator);

    const by_table = try attribute(allocator, sources, info, in, flow_result, .{ .table = if (by_increment) |*result| result else null }, unsettled);
    defer allocator.free(by_table.states);
    errdefer freeLocations(allocator, by_table.hits);

    const followed_hits = hits: {
        const result = by_increment orelse break :hits try allocator.alloc(ResolvedLocation, 0);
        if (!result.followed) break :hits try allocator.alloc(ResolvedLocation, 0);
        const attributed = try attribute(allocator, sources, info, in, result, .increments, unsettled);
        allocator.free(attributed.states);
        break :hits attributed.hits;
    };
    defer freeLocations(allocator, followed_hits);
    try doubtMissed(allocator, in.coverable, by_table.states, followed_hits);

    const coverable = try dropUnsettledRows(allocator, in.coverable, by_table.states, by_table.hits, unsettled);
    return .{ .coverable = coverable, .hits = by_table.hits, .optimised = if (by_increment) |r| r.optimised else false };
}

/// How `attribute` reads the counters.
const Reading = union(enum) {
    /// From the addresses in the compiler's table. Holds the other reading,
    /// where there is one, to check this one against.
    table: ?*const flow.Result,
    /// From the code that increments them. The lines it finds are not reported
    /// as run, they only unsettle misses.
    increments,
};

/// The lines that ran, and each line-table row's state, under one reading of
/// the counters. The caller owns both.
fn attribute(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    in: AttributionInput,
    flow_result: ?flow.Result,
    reading: Reading,
    /// Gets the lines without a row whose source is needed to tell.
    unsettled: *std.ArrayList(ResolvedLocation),
) ResolveError!struct { states: []RowState, hits: []ResolvedLocation } {
    const flow_input: ?FlowInput = if (flow_result) |r| .{ .result = r, .spans = in.spans } else null;
    const row_regions = try allocator.alloc(u32, in.coverable.len);
    defer allocator.free(row_regions);
    const states = try attributeRows(allocator, in.exec_keys, in.block_keys, in.coverable_keys, flow_input, row_regions);
    errdefer allocator.free(states);
    switch (reading) {
        .table => |by_increment| if (by_increment) |other| dropDisputed(other.*, states, row_regions),
        .increments => {},
    }
    // Judged now, on what the counters show, and applied to the rows still
    // counted as run once `dropUnprovenBranches` has had its say.
    const doubted = try allocator.alloc(bool, in.coverable.len);
    defer allocator.free(doubted);
    @memset(doubted, false);
    var bodies: ?Bodies = null;
    defer if (bodies) |*b| b.deinit();
    if (flow_input) |fl| {
        switch (reading) {
            .table => |by_increment| {
                try doubtSharedRows(allocator, sources, fl.result, in, states, row_regions, doubted);
                bodies = try .init(allocator, sources, fl.result, by_increment, in.coverable, states, row_regions, in.unparsed);
                try doubtBodyRows(&bodies.?, states, doubted);
            },
            .increments => {},
        }
    }
    if (flow_input) |fl| try settleChoices(allocator, fl.result, in.coverable, states, row_regions);

    // The first line each counter block really executes, which tells which
    // conditional body the counter is the entry of.
    var entries: std.ArrayList(BodyEntry) = .empty;
    defer entries.deinit(allocator);
    if (flow_input) |fl| try findBodyEntries(allocator, fl, in.coverable, in.coverable_keys, states, row_regions, &entries);

    var hits = hits: {
        var list: std.ArrayList(ResolvedLocation) = .empty;
        var from_flow: std.ArrayList(bool) = .empty;
        defer from_flow.deinit(allocator);
        var hit_rows: std.ArrayList(u32) = .empty; // the row behind each of `list`
        defer hit_rows.deinit(allocator);
        errdefer {
            for (list.items) |loc| allocator.free(loc.file);
            list.deinit(allocator);
        }
        for (in.coverable, states, 0..) |row, state, i| {
            switch (state) {
                .hit, .hit_by_order => {},
                else => continue,
            }
            try list.append(allocator, .{ .file = try allocator.dupe(u8, row.file), .line = row.line, .column = row.column });
            try from_flow.append(allocator, state == .hit);
            try hit_rows.append(allocator, @intCast(i));
        }
        const owned = try list.toOwnedSlice(allocator);
        const doubt: Doubt = .{ .rows = hit_rows.items, .doubted = doubted, .states = states, .only_unsettles = reading == .increments };
        break :hits try dropUnprovenBranches(allocator, sources, owned, from_flow.items, in.blocks, in.counts, entries.items, doubt);
    };
    errdefer freeLocations(allocator, hits);
    // After the rules above: a call inlined into code that ran did happen,
    // whatever its line's own rows say.
    if (flow_input) |fl| {
        const calls = try flow.runCalls(allocator, in.image.?, fl.result, in.flow_fns);
        defer allocator.free(calls);
        var unproven: std.ArrayList(ResolvedLocation) = .empty;
        defer {
            for (unproven.items) |loc| allocator.free(loc.file);
            unproven.deinit(allocator);
        }
        hits = try addInlinedCallHits(allocator, sources, info, fl, calls, if (bodies) |*b| b else null, hits, &unproven);
        try doubtMissed(allocator, in.coverable, states, unproven.items);
        // That leaves out a line that has a row. One without would vanish, and
        // its source with it.
        for (unproven.items) |loc| {
            if (try sources.text(loc.file) != null) continue;
            try unsettled.ensureUnusedCapacity(allocator, 1);
            unsettled.appendAssumeCapacity(.{ .file = try allocator.dupe(u8, loc.file), .line = loc.line, .column = loc.column });
        }
    }
    return .{ .states = states, .hits = hits };
}

/// Leaves open the code that ran by the compiler's table alone. The table names
/// one place for each counter. In optimised code another path can add to it too,
/// as when a `break` out of a loop shares an increment with the loop's body, and
/// then the code at the place named did not have to run.
fn dropDisputed(by_increment: flow.Result, states: []RowState, row_regions: []const u32) void {
    if (!by_increment.followed) return;
    for (states, row_regions) |*state, r| {
        if (state.* == .hit and by_increment.regions[r].status != .executed) state.* = .unknown;
    }
}

/// The control flow with each counter applied to the code that increments it,
/// or null when the binary does not say where the counters are.
fn followIncrements(allocator: std.mem.Allocator, image: cfg_binary.Image, in: AttributionInput) ResolveError!?flow.Result {
    const c = image.counters orelse return null;
    // A table that does not match, or wraps the address space, is damaged.
    if (c.len != in.block_pcs.len or c.len > std.math.maxInt(u64) - c.addr) return null;
    const probes = try allocator.alloc(flow.Probe, in.block_pcs.len);
    defer allocator.free(probes);
    // The table lists the blocks in the order of their counters.
    for (in.block_pcs, in.counts, probes, 0..) |pc, count, *pr, i| pr.* = .{
        .addr = try vaddrOf(pc, in.slide),
        .executed = count != 0,
        .counter = c.addr + i,
    };
    std.mem.sort(flow.Probe, probes, {}, flow.Probe.lessThan);
    return try flow.analyze(allocator, image, probes, in.stops);
}

/// The last byte of the call that would have gone on at `stop`. Null for a
/// function's entry: that is what a pointer to it holds, and no call of it has
/// got anywhere from there.
fn callSite(functions: []const cfg_binary.Function, stop: u64) ?u64 {
    if (cfg_binary.find(functions, stop)) |f| if (functions[f].addr == stop) return null;
    return stop -| 1;
}

test "a function's entry is not where a call went on" {
    const functions = [_]cfg_binary.Function{ .{ .addr = 0x100, .code = &@as([16]u8, @splat(0)) }, .{ .addr = 0x110, .code = &@as([16]u8, @splat(0)) } };
    try std.testing.expectEqual(null, callSite(&functions, 0x110));
    try std.testing.expectEqual(0x103, callSite(&functions, 0x104));
}

/// The code of the other copies of each function that has a call which stopped:
/// the functions and inlined functions the debug info puts around each of
/// `stops`, wherever else their code is. Counters are placed before inlining, so
/// that a copy that did not run can read as run, and nothing in it says that a
/// call stopped. Copies are told by their name and by a line they share, which
/// can take one function for another and leave more lines not settled. `rows`
/// and `keys` are the line table. Caller owns the result, ranges of linked
/// addresses.
fn otherCopies(
    allocator: std.mem.Allocator,
    info: *debug.Info,
    io: std.Io,
    image: cfg_binary.Image,
    stops: []const u64,
    rows: []const ResolvedLocation,
    keys: []const AddrKey,
) ResolveError![][2]u64 {
    var out: std.ArrayList([2]u64) = .empty;
    errdefer out.deinit(allocator);
    if (stops.len == 0 or rows.len != keys.len) return out.toOwnedSlice(allocator);

    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Each stop's last instruction, by object and DWARF address.
    var objects: std.array_hash_map.Auto(usize, std.ArrayList(u64)) = .empty;
    for (stops) |s| {
        const site = callSite(image.functions, s) orelse continue;
        const k = try translate(info, allocator, io, site) orelse continue;
        const list = try objects.getOrPut(arena, k.obj);
        if (!list.found_existing) list.value_ptr.* = .empty;
        try list.value_ptr.append(arena, k.addr);
    }
    var spans: std.ArrayList(Span) = .empty;
    for (image.functions) |f| {
        const k = try translate(info, allocator, io, f.addr) orelse continue;
        try spans.append(arena, .{ .obj = k.obj, .addr = k.addr, .len = f.code.len, .vaddr = f.addr });
    }
    std.mem.sort(Span, spans.items, {}, Span.lessThan);

    // The rows by address, to find the lines of a piece of code.
    const by_address = try arena.alloc(u32, keys.len);
    for (by_address, 0..) |*r, i| r.* = @intCast(i);
    const Order = struct {
        keys: []const AddrKey,
        fn lessThan(o: @This(), a: u32, b: u32) bool {
            const x = o.keys[a];
            const y = o.keys[b];
            return if (x.obj != y.obj) x.obj < y.obj else x.addr < y.addr;
        }
        fn order(ctx: struct { []const AddrKey, AddrKey }, row: u32) std.math.Order {
            const k = ctx[0][row];
            if (ctx[1].obj != k.obj) return std.math.order(ctx[1].obj, k.obj);
            return std.math.order(ctx[1].addr, k.addr);
        }
    };
    std.mem.sort(u32, by_address, Order{ .keys = keys }, Order.lessThan);

    const Copy = struct { cu: usize, func: usize };
    for (objects.keys(), objects.values()) |obj, *addrs| {
        std.mem.sort(u64, addrs.items, {}, std.sort.asc(u64));
        const d: *debug.Dwarf = @ptrFromInt(obj);
        // The names of the functions around the stops, and each with its lines.
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var lines: std.AutoHashMapUnmanaged(u64, void) = .empty;
        var holds_stop: std.AutoHashMapUnmanaged(Copy, void) = .empty;
        for ([_]bool{ true, false }) |finding| {
            for (d.compile_units.items(.compile_unit), 0..) |*cu, c| {
                for (cu.funcs_by_pc.items(.low_pc), cu.funcs_by_pc.items(.high_pc), cu.funcs_by_pc.items(.func)) |low, high, fi| {
                    if (low >= high) continue;
                    const name = std.mem.span(cu.funcs.items[@backingInt(fi)].name orelse continue);
                    const copy: Copy = .{ .cu = c, .func = @backingInt(fi) };
                    if (finding) {
                        const n = std.sort.lowerBound(u64, addrs.items, low, debug.Dwarf.order_u64);
                        if (n == addrs.items.len or addrs.items[n] >= high) continue;
                        try names.put(arena, name, {});
                        try holds_stop.put(arena, copy, {});
                    } else if (!names.contains(name) or holds_stop.contains(copy)) continue;

                    const first: AddrKey = .{ .obj = obj, .addr = low };
                    var i = std.sort.lowerBound(u32, by_address, .{ keys, first }, Order.order);
                    while (i < by_address.len) : (i += 1) {
                        const k = keys[by_address[i]];
                        if (k.obj != obj or k.addr >= high) break;
                        const row = rows[by_address[i]];
                        var h: std.hash.Wyhash = .init(row.line);
                        h.update(name);
                        h.update(&.{0});
                        h.update(row.file);
                        if (finding) {
                            try lines.put(arena, h.final(), {});
                        } else if (lines.contains(h.final())) {
                            const start = Span.vaddrOf(spans.items, first) orelse break;
                            try out.append(allocator, .{ start, start + (high - low) });
                            break;
                        }
                    }
                }
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Marks as unknown the rows of the lines in `found`, so that such a line is
/// left out unless the first reading shows that it ran.
fn doubtMissed(
    allocator: std.mem.Allocator,
    coverable: []const ResolvedLocation,
    states: []RowState,
    found: []const ResolvedLocation,
) error{OutOfMemory}!void {
    var lines: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer lines.deinit(allocator);
    for (found) |loc| try lines.put(allocator, .{ .file = loc.file, .line = loc.line }, {});
    for (coverable, states) |row, *state| {
        if (state.* != .inherited and lines.contains(.{ .file = row.file, .line = row.line })) state.* = .unknown;
    }
}

fn countersLen(image: ?cfg_binary.Image) ?u64 {
    const counters = (image orelse return null).counters orelse return null;
    return counters.len;
}

const OpenedBinary = struct { dir: std.Io.Dir, path: std.Build.Cache.Path };

/// Check the captured path before passing it to filesystem APIs or splitting it.
pub fn validateBinaryPath(bin_path: []const u8) error{InvalidBinaryPath}!void {
    if (bin_path.len == 0 or std.fs.path.isSep(bin_path[bin_path.len - 1]) or
        std.mem.indexOfScalar(u8, bin_path, 0) != null)
    {
        return error.InvalidBinaryPath;
    }
}

fn openBinary(io: std.Io, bin_path: []const u8) !OpenedBinary {
    try validateBinaryPath(bin_path);
    const stat = try std.Io.Dir.cwd().statFile(io, bin_path, .{});
    if (stat.kind != .file or stat.size == 0) return error.InvalidBinaryFile;

    const dirname = std.fs.path.dirname(bin_path) orelse ".";
    const dir_handle = try std.Io.Dir.cwd().openDir(io, dirname, .{});
    return .{
        .dir = dir_handle,
        .path = .{
            .root_dir = .{
                .handle = dir_handle,
                // Must be non-null so Cache.Path.toString() produces the whole
                // path. With path=null, toString() emits only the
                // basename, which can accidentally open a same-named directory
                // in CWD and cause mmap(EINVAL) on macOS.
                .path = dirname,
            },
            .sub_path = std.fs.path.basename(bin_path),
        },
    };
}

/// Resolve `pcs` against already-loaded debug info. Returns locations in input
/// order; an address no debug info covers comes back as "<unknown>", line 0.
///
/// This does its own compile-unit lookup instead of going through
/// `std.debug.Info.resolveAddresses`, because that drops the compile unit's
/// `DW_AT_comp_dir`: a relative directory entry (Linux builds of Zig's std and
/// compiler_rt use `std`, `compiler_rt`) would come back relative and look
/// like a project file. `sourcePath` is shared with `enumerateDwarf`, so a hit
/// and a coverable line for the same row always get the same path.
fn resolvePcs(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    slide: i64,
    pcs: []const u64,
) ResolveError![]ResolvedLocation {
    const result = try allocator.alloc(ResolvedLocation, pcs.len);
    var done: usize = 0;
    errdefer {
        for (result[0..done]) |loc| {
            if (!std.mem.eql(u8, loc.file, "<unknown>")) allocator.free(loc.file);
        }
        allocator.free(result);
    }

    for (pcs, result) |pc, *out| {
        const vaddr = try vaddrOf(pc, slide);
        out.* = try locate(allocator, sources, info, vaddr);
        done += 1;
    }
    return result;
}

const unknown_location: ResolvedLocation = .{ .file = "<unknown>", .line = 0, .column = 0 };

/// Source location of one virtual address, or `unknown_location`.
fn locate(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    vaddr: u64,
) error{OutOfMemory}!ResolvedLocation {
    const key = try translate(info, allocator, sources.io, vaddr) orelse return unknown_location;
    const d: *debug.Dwarf = @ptrFromInt(key.obj);
    if (d.compile_units_by_pc.len == 0) {
        d.populateRanges(allocator) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unknown_location;
        if (d.compile_units_by_pc.len == 0) return unknown_location;
    }
    const cui = d.findCompileUnit(key.addr) orelse return unknown_location;
    const cu = cui.ptr(d);
    if (cu.src_loc_cache == null) d.populateSrcLocCache(allocator, cui) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else unknown_location;
    const slc = &cu.src_loc_cache.?;
    const entry = slc.findSource(key.addr) catch return unknown_location;
    if (entry.isInvalid()) return unknown_location;
    const path = try sourcePath(allocator, sources, cu, slc, entry.file) orelse return unknown_location;
    return .{ .file = path, .line = entry.line, .column = entry.column };
}

/// An address, qualified by which DWARF object it belongs to.
///
/// On ELF one DWARF covers the whole binary, so `obj` is constant. On Mach-O
/// debug info is split per object file and each uses its *own* address space, so
/// an address is only meaningful together with the object it came from.
const AddrKey = struct { obj: usize, addr: u64 };

/// An instrumented block start, and whether that block executed.
const Block = struct {
    addr: u64,
    executed: bool,

    fn lessThan(_: void, a: Block, b: Block) bool {
        return a.addr < b.addr;
    }
};

/// Translate a virtual address in the binary into the DWARF object and address
/// that describe it. Returns null when no debug info covers the address.
fn translate(info: *debug.Info, gpa: std.mem.Allocator, io: std.Io, vaddr: u64) error{OutOfMemory}!?AddrKey {
    switch (info.impl) {
        .elf => |*ef| {
            const d = &(ef.dwarf orelse return null);
            return .{ .obj = @intFromPtr(d), .addr = vaddr };
        },
        .macho => |*mf| {
            // std's MachOFile does not compile for 32-bit hosts, and macOS
            // has none; skip it there so 32-bit Linux builds work.
            if (@sizeOf(usize) < 8) return null;
            const res = mf.getDwarfForAddress(gpa, io, vaddr) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
            return .{ .obj = @intFromPtr(res[0]), .addr = res[1] };
        },
    }
}

/// A function's code: its address in DWARF space (`obj`, `addr`) and in the
/// linked binary (`vaddr`). The two differ on Mach-O, where debug info stays in
/// the object files.
const Span = struct {
    obj: usize,
    addr: u64,
    len: usize,
    vaddr: u64,

    fn lessThan(_: void, a: Span, b: Span) bool {
        return if (a.obj != b.obj) a.obj < b.obj else a.addr < b.addr;
    }

    /// The linked address of DWARF address `k`, if an analysed function holds it.
    fn vaddrOf(spans: []const Span, k: AddrKey) ?u64 {
        const idx = std.sort.upperBound(Span, spans, k, struct {
            fn order(ctx: AddrKey, s: Span) std.math.Order {
                if (ctx.obj != s.obj) return std.math.order(ctx.obj, s.obj);
                return std.math.order(ctx.addr, s.addr);
            }
        }.order);
        if (idx == 0) return null;
        const s = spans[idx - 1];
        if (s.obj != k.obj or k.addr - s.addr >= s.len) return null;
        return s.vaddr + (k.addr - s.addr);
    }
};

const RowState = enum {
    missed,
    /// Ran, as shown by the control flow.
    hit,
    /// Ran, judged only by address order (the fallback).
    hit_by_order,
    /// The control flow cannot tell whether it ran.
    unknown,
    /// Starts on a counter increment, whose line is left over from whatever
    /// the compiler generated before it: no evidence either way.
    inherited,
};

const no_region = std.math.maxInt(u32);

/// A counter block that opens a body, identified by the first line it runs.
const BodyEntry = struct { file: []const u8, line: u32, column: u32, executed: bool };

/// For every counter block (other than a function entry), the first row past
/// the counter increment. The counter's own address often resolves to line 0
/// or to a line from another branch, so this is what places it in the source.
fn findBodyEntries(
    allocator: std.mem.Allocator,
    fl: FlowInput,
    coverable: []const ResolvedLocation,
    coverable_keys: []const AddrKey,
    states: []const RowState,
    row_regions: []const u32,
    out: *std.ArrayList(BodyEntry),
) !void {
    // region -> (address, row) of its earliest own row.
    const First = struct { va: u64, row: usize };
    var first: std.AutoHashMapUnmanaged(u32, First) = .empty;
    defer first.deinit(allocator);
    for (coverable, coverable_keys, states, row_regions, 0..) |row, key, state, ri, i| {
        if (ri == no_region or state == .inherited or row.line == 0) continue;
        const r = fl.result.regions[ri];
        if (r.counter_end == r.start) continue; // no counter here
        const va = Span.vaddrOf(fl.spans, key) orelse continue;
        const gop = try first.getOrPut(allocator, ri);
        if (!gop.found_existing or va < gop.value_ptr.va) gop.value_ptr.* = .{ .va = va, .row = i };
    }
    var it = first.iterator();
    while (it.next()) |e| {
        const row = coverable[e.value_ptr.row];
        try out.append(allocator, .{
            .file = row.file,
            .line = row.line,
            .column = row.column,
            .executed = fl.result.regions[e.key_ptr.*].status == .executed,
        });
    }
}

const FlowInput = struct { result: flow.Result, spans: []const Span };

/// The optimiser can leave an inlined call's line without a row in any code
/// that runs, while the DWARF inline record still names that line. Append to
/// `hits` the call line of every inlined range holding a call that ran (see
/// `flow.runCalls`). The range having run is not enough: it may hold only code
/// moved out of a branch that was not taken.
///
/// With `bodies`, the call has to prove its line (`Bodies.proves`): calls of
/// two paths can be merged into one that keeps the record of either. The lines
/// where none does are appended to `unproven`.
///
/// Takes ownership of `hits` on success.
fn addInlinedCallHits(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    flow_input: FlowInput,
    calls: []const u64,
    bodies: ?*Bodies,
    hits: []ResolvedLocation,
    unproven: *std.ArrayList(ResolvedLocation),
) Sources.Error![]ResolvedLocation {
    var seen: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer seen.deinit(allocator);
    for (hits) |h| try seen.put(allocator, .{ .file = h.file, .line = h.line }, {});

    var list: std.ArrayList(ResolvedLocation) = .empty;
    defer list.deinit(allocator);
    errdefer for (list.items) |loc| allocator.free(loc.file);
    switch (info.impl) {
        .elf => |*ef| if (ef.dwarf) |*d| try inlinedCalls(allocator, sources, d, flow_input, calls, bodies, &seen, &list, unproven),
        .macho => |*mf| for (mf.ofiles.values()) |*maybe_of| {
            const of = &(maybe_of.* catch continue);
            try inlinedCalls(allocator, sources, &of.dwarf, flow_input, calls, bodies, &seen, &list, unproven);
        },
    }
    if (list.items.len == 0) return hits;
    const out = try std.mem.concat(allocator, ResolvedLocation, &.{ hits, list.items });
    allocator.free(hits);
    return out;
}

fn inlinedCalls(
    allocator: std.mem.Allocator,
    sources: *Sources,
    d: *const debug.Dwarf,
    flow_input: FlowInput,
    calls: []const u64,
    bodies: ?*Bodies,
    seen: *std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80),
    out: *std.ArrayList(ResolvedLocation),
    unproven: *std.ArrayList(ResolvedLocation),
) Sources.Error!void {
    for (d.compile_units.items(.compile_unit)) |*cu| {
        // The line enumeration has already populated these caches.
        const slc = if (cu.src_loc_cache) |*cache| cache else continue;
        for (cu.funcs_by_pc.items(.low_pc), cu.funcs_by_pc.items(.high_pc), cu.funcs_by_pc.items(.func)) |low, high, fi| {
            if (low >= high) continue;
            // Only an inline instance has a call site. Line 0 is what merged
            // calls from different lines are left with.
            const call = cu.funcs.items[@backingInt(fi)].call_loc orelse continue;
            if (call.line == 0) continue;
            const start = Span.vaddrOf(flow_input.spans, .{ .obj = @intFromPtr(d), .addr = low }) orelse continue;
            var n = std.sort.lowerBound(u64, calls, start, debug.Dwarf.order_u64);
            if (n == calls.len or calls[n] - start >= high - low) continue;
            const file = try sourcePath(allocator, sources, cu, slc, call.file) orelse continue;
            errdefer allocator.free(file);
            if (bodies) |b| {
                while (n < calls.len and calls[n] - start < high - low) : (n += 1) {
                    if (try b.proves(@intCast(flow_input.result.regionAt(calls[n]).?), file, call.line)) break;
                } else {
                    try unproven.append(allocator, .{ .file = file, .line = call.line, .column = call.column });
                    continue;
                }
            }
            const gop = try seen.getOrPut(allocator, .{ .file = file, .line = call.line });
            if (gop.found_existing) {
                allocator.free(file);
                continue;
            }
            try out.append(allocator, .{ .file = file, .line = call.line, .column = call.column });
        }
    }
}

/// A line-table row says where an instruction came from, not that the line ran.
/// Code with no source of its own (the join after a `switch`, the test of an
/// `and`'s result) carries the line written last, and runs when that line
/// did not. So on the lines where that happens (`branches.sharedCodeLines`), a
/// function with rows of a line in code not shown to have run keeps its rows in
/// code that did run only if each of the former is in a block dominated by one
/// of the latter. A call leads to its error path; a join does not lead back to
/// the prong before it. The rows that fail this are marked in `doubted`.
///
/// A source that does not parse does not say which lines those are, so every
/// line has to pass. Not for the reading from the increments: that only unsettles
/// misses, and a row it lost would leave a line that ran missed.
///
/// Not applied to other lines: a `defer`'s copies sit on paths that do not
/// dominate one another, and would all be left unsettled.
fn doubtSharedRows(
    allocator: std.mem.Allocator,
    sources: *Sources,
    result: flow.Result,
    in: AttributionInput,
    states: []const RowState,
    row_regions: []const u32,
    doubted: []bool,
) !void {
    const coverable = in.coverable;
    // Parsed once per file, and only for files with a line in question.
    var arena_state: std.heap.ArenaAllocator = .init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var files: std.StringHashMapUnmanaged(?std.AutoHashMapUnmanaged(u32, bool)) = .empty;

    var lines: LineRows = try .init(allocator, result, coverable, null, row_regions);
    defer lines.deinit(allocator);
    while (lines.next()) |rows| {
        // Rows on a counter say nothing of most lines, but something of some.
        var led_to = true;
        var led_to_counters = true;
        for (rows) |row| {
            const region = row_regions[row];
            if (states[row] == .hit or !result.reachable(region)) continue;
            const counts = states[row] == .inherited or result.regions[region].counting;
            if (counts and result.regions[region].status == .executed) continue;
            for (rows) |other| {
                if (states[other] == .hit and result.dominates(row_regions[other], region)) break;
            } else if (counts) {
                led_to_counters = false;
            } else {
                led_to = false;
                break;
            }
        }
        if (led_to and led_to_counters) continue;
        const first = coverable[rows[0]];
        const file = try files.getOrPut(arena, first.file);
        if (!file.found_existing) {
            // For one that cannot be read, `dropUnprovenBranches` doubts every row.
            file.value_ptr.* = if (try sources.text(first.file)) |src| try branches.sharedCodeLines(arena, src) else @as(std.AutoHashMapUnmanaged(u32, bool), .empty);
            if (file.value_ptr.* == null) try in.unparsed.insert(first.file);
        }
        if (file.value_ptr.*) |shared| {
            const own_counters = shared.get(first.line) orelse continue;
            if (led_to and !own_counters) continue;
        } else if (led_to) continue;
        for (rows) |row| {
            if (states[row] == .hit) doubted[row] = true;
        }
    }
}

/// The rows of each line in each function.
const LineRows = struct {
    result: flow.Result,
    coverable: []const ResolvedLocation,
    row_regions: []const u32,
    order: []u32,
    at: usize = 0,

    fn init(
        allocator: std.mem.Allocator,
        result: flow.Result,
        coverable: []const ResolvedLocation,
        /// Leaves out the rows that say nothing about their line, unless null.
        states: ?[]const RowState,
        row_regions: []const u32,
    ) !LineRows {
        var order: std.ArrayList(u32) = .empty;
        errdefer order.deinit(allocator);
        for (row_regions, coverable, 0..) |region, row, i| {
            if (region == no_region or row.line == 0) continue;
            if (states == null or states.?[i] != .inherited) try order.append(allocator, @intCast(i));
        }
        const self: LineRows = .{
            .result = result,
            .coverable = coverable,
            .row_regions = row_regions,
            .order = try order.toOwnedSlice(allocator),
        };
        std.mem.sort(u32, self.order, self, lessThan);
        return self;
    }

    fn deinit(self: *LineRows, allocator: std.mem.Allocator) void {
        allocator.free(self.order);
        self.* = undefined;
    }

    fn next(self: *LineRows) ?[]const u32 {
        const start = self.at;
        if (start == self.order.len) return null;
        self.at += 1;
        while (self.at < self.order.len and self.compare(self.order[start], self.order[self.at]) == .eq) self.at += 1;
        return self.order[start..self.at];
    }

    /// The rows of line `line` of file `path` in the function whose first
    /// region is `function`.
    fn ofLine(self: LineRows, function: u32, path: []const u8, line: u32) []const u32 {
        const Key = struct {
            rows: LineRows,
            function: u32,
            path: []const u8,
            line: u32,

            fn order(k: @This(), other: u32) std.math.Order {
                const theirs = k.rows.result.regions[k.rows.row_regions[other]].function;
                if (k.function != theirs) return std.math.order(k.function, theirs);
                if (k.line != k.rows.coverable[other].line) return std.math.order(k.line, k.rows.coverable[other].line);
                return std.mem.order(u8, k.path, k.rows.coverable[other].file);
            }
        };
        const first, const end = std.sort.equalRange(u32, self.order, Key{ .rows = self, .function = function, .path = path, .line = line }, Key.order);
        return self.order[first..end];
    }

    fn compare(self: LineRows, a: u32, b: u32) std.math.Order {
        const fa = self.result.regions[self.row_regions[a]].function;
        const fb = self.result.regions[self.row_regions[b]].function;
        if (fa != fb) return std.math.order(fa, fb);
        if (self.coverable[a].line != self.coverable[b].line) return std.math.order(self.coverable[a].line, self.coverable[b].line);
        return std.mem.order(u8, self.coverable[a].file, self.coverable[b].file);
    }

    fn lessThan(self: LineRows, a: u32, b: u32) bool {
        return self.compare(a, b) == .lt;
    }
};

/// An optimised build can move the code of an `if` body to where the paths
/// join, or give its line to the path around the body, on that path's counter
/// for one, so that code of the line runs when the body did not. What the code
/// does tells little: any instruction can be moved. So a line of a body
/// (`branches.IfBodies`) counts as run only when some of its code that ran
/// is in a block only that body leads to (`Bodies.wayTo`), and both readings of
/// the counters show that block to have run. The table alone does not: it names
/// one copy of a block for a counter that every copy adds to, and one address
/// for blocks folded into one.
///
/// Where no code of a line proves it, its rows are marked in `doubted`. Where
/// all of them are on the other arm's path, those that did not run say as
/// little, and become `unknown` unless the condition did not run either.
///
/// In a source that cannot be read or does not parse, any line can be one of a
/// body, and nothing proves it.
fn doubtBodyRows(bodies: *Bodies, states: []RowState, doubted: []bool) !void {
    while (bodies.lines.next()) |rows| {
        const row_regions = bodies.lines.row_regions;
        if (!bodies.judged(row_regions[rows[0]])) continue;
        const at = bodies.lines.coverable[rows[0]];
        const file = try bodies.ofFile(at.file) orelse {
            for (rows) |row| doubted[row] = true;
            continue;
        };
        const arm = bodies.armAt(file, row_regions[rows[0]], at.file, at.line) orelse continue;
        var elsewhere = true;
        const unproven = for (rows) |row| {
            const way = try bodies.wayTo(row_regions[row], arm, at.file);
            if (way == .other) continue;
            elsewhere = false;
            if (states[row] == .hit and way == .body and bodies.agrees(row_regions[row])) break false;
        } else true;
        if (!unproven) continue;
        for (rows) |row| {
            doubted[row] = true;
            if (elsewhere and states[row] == .missed and !neverRan(bodies.lines, states, row, arm)) states[row] = .unknown;
        }
    }
}

/// What code shows about the lines of `if` bodies.
const Bodies = struct {
    /// For what is kept of each source file.
    arena: std.heap.ArenaAllocator,
    sources: *Sources,
    lines: LineRows,
    /// With the rows that say nothing about their line.
    all: LineRows,
    /// The reading from the increments, which has the same regions. Null where
    /// there is none, and then nothing is proved.
    increments: ?*const flow.Result,
    files: std.StringHashMapUnmanaged(?branches.IfBodies) = .empty,
    unparsed: *std.BufSet,
    /// What `waysOf` found last. Lines come in order, so an arm is seldom asked
    /// for again after another, and to keep them all takes too much memory.
    ways: struct { function: u32 = no_region, arm: *const Arm = undefined, found: []const flow.Way = &.{} } = .{},
    ways_arena: std.heap.ArenaAllocator,

    const Arm = branches.IfBodies.Arm;

    fn init(
        allocator: std.mem.Allocator,
        sources: *Sources,
        result: flow.Result,
        by_increment: ?*const flow.Result,
        coverable: []const ResolvedLocation,
        states: []const RowState,
        row_regions: []const u32,
        unparsed: *std.BufSet,
    ) !Bodies {
        var lines: LineRows = try .init(allocator, result, coverable, states, row_regions);
        errdefer lines.deinit(allocator);
        var all: LineRows = try .init(allocator, result, coverable, null, row_regions);
        errdefer all.deinit(allocator);
        return .{
            .arena = .init(allocator),
            .sources = sources,
            .lines = lines,
            .all = all,
            .increments = by_increment,
            .unparsed = unparsed,
            .ways_arena = .init(allocator),
        };
    }

    fn deinit(self: *Bodies) void {
        self.lines.deinit(self.arena.child_allocator);
        self.all.deinit(self.arena.child_allocator);
        self.ways_arena.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    /// Whether the lines of `if` bodies in the function of region `r` have to be
    /// proved: in optimised code, and where the increments cannot be read, as in
    /// Debug builds for a CPU without atomic adds. Other Debug code stays where
    /// its counters are.
    fn judged(self: *const Bodies, r: u32) bool {
        const by_increment = self.increments orelse return true;
        const entry = by_increment.regions[by_increment.regions[r].function];
        return by_increment.optimised or entry.rearranged or entry.unread;
    }

    /// The bodies in the source at `path`, null when it cannot be read or does
    /// not parse.
    fn ofFile(self: *Bodies, path: []const u8) !?*const branches.IfBodies {
        const arena = self.arena.allocator();
        const file = try self.files.getOrPut(arena, path);
        if (!file.found_existing) {
            file.key_ptr.* = try arena.dupe(u8, path);
            file.value_ptr.* = null;
            if (try self.sources.text(path)) |src| {
                file.value_ptr.* = try branches.IfBodies.parse(arena, src);
                if (file.value_ptr.* == null) try self.unparsed.insert(path);
            }
        }
        return if (file.value_ptr.*) |*bodies| bodies else null;
    }

    /// The innermost arm that `line` is in the body of, among those whose
    /// condition has code in the function of region `r`. A condition known at
    /// compile time has none, nor has one around the function's declaration.
    /// One that an optimised build reduced to a choice of values can have none
    /// either, so where blocks are not as generated every arm counts.
    fn armAt(self: *Bodies, file: *const branches.IfBodies, r: u32, path: []const u8, line: u32) ?*const Arm {
        const function = self.lines.result.regions[r].function;
        const as_generated = if (self.increments) |i| !i.regions[function].rearranged else false;
        var next = file.lines.get(line);
        while (next) |i| {
            const arm = &file.arms[i];
            if (!as_generated) return arm;
            next = arm.outer;
            // The code of a line that only closes the body is that of what
            // follows, such as the next round of a loop.
            if (arm.brace == line) continue;
            for (arm.first..arm.last + 1) |l| for (self.all.ofLine(function, path, @intCast(l))) |row| {
                if (inCondition(arm, self.all.coverable[row])) return arm;
            };
        }
        return null;
    }

    /// Whether a call of `line` in region `r`, which the table says ran, shows
    /// that the line did.
    fn proves(self: *Bodies, r: u32, path: []const u8, line: u32) !bool {
        if (!self.judged(r)) return true;
        const file = try self.ofFile(path) orelse return false;
        const arm = self.armAt(file, r, path, line) orelse return true;
        return try self.wayTo(r, arm, path) == .body and self.agrees(r);
    }

    /// Whether the increments show region `r` to have run too.
    fn agrees(self: Bodies, r: u32) bool {
        return if (self.increments) |i| i.regions[r].status == .executed else false;
    }

    const Way = enum { unknown, body, other };

    /// Whether control always gets to region `r` from the condition of `arm` by
    /// the way to the body, or always by the way to the other arm: on every
    /// path, the last branch of the condition left it that way. The compiler
    /// can copy the condition, and then the copies have to agree. `unknown`
    /// where a path has no such branch, as when its code lost its line.
    fn wayTo(self: *Bodies, r: u32, arm: *const Arm, path: []const u8) !Way {
        const by_increment = self.increments orelse return .unknown;
        const function = by_increment.regions[r].function;
        if (self.ways.function != function or self.ways.arm != arm) {
            _ = self.ways_arena.reset(.retain_capacity);
            self.ways = .{ .function = function, .arm = arm, .found = try self.waysOf(by_increment, function, arm, path) };
        }
        return switch (self.ways.found[r - function]) {
            .then => if (arm.otherwise) .other else .body,
            .otherwise => if (arm.otherwise) .body else .other,
            .unreached, .unknown => .unknown,
        };
    }

    /// Per region of `function`, the way control last left the condition of
    /// `arm`. A branch is one of the condition if it has code between its first
    /// and last token: others can share its line.
    ///
    /// Which way is which comes from the order of the counters. This relies on
    /// Zig numbering them as it generates the blocks, and generating the `then`
    /// arm before the `else` arm. Nothing in the binary says so. Counters that
    /// are not all before or all after those of the other way tell nothing.
    /// If Zig swapped the arms, code of a body would be taken for the other
    /// arm's, and the lines that ran would be left out. On AArch64 the
    /// integration test fails then: it wants such lines of `cpu.zig` run in a
    /// Debug build without atomic adds.
    ///
    /// The operands of `and` and `or` have counters too, in the same order as
    /// long as none is negated: that of the way on which more is true is lower.
    /// They matter only in optimised code, where an operand can lead straight to
    /// an arm. Elsewhere the operands meet before the arms part.
    fn waysOf(self: *Bodies, by_increment: *const flow.Result, function: u32, arm: *const Arm, path: []const u8) ![]const flow.Way {
        const arena = self.ways_arena.allocator();
        const left = try arena.alloc(?[2]flow.Way, by_increment.regionCount(function));
        const operands = arm.parts != .none and (by_increment.optimised or by_increment.regions[function].rearranged);
        // A branch without code of the condition or body may be the rest of the
        // condition, without its line. One of the condition is looked at below.
        for (left, function..) |*l, r| l.* = if (operands and by_increment.nextOf(@intCast(r)).len > 1) @splat(.unknown) else null;
        if (operands and arm.parts == .other) return by_increment.lastWays(arena, function, left);
        for (arm.body[0]..arm.body[1] + 1) |line| for (self.lines.ofLine(function, path, @intCast(line))) |row| {
            left[self.lines.row_regions[row] - function] = null;
        };
        for (arm.first..arm.last + 1) |line| for (self.lines.ofLine(function, path, @intCast(line))) |row| {
            if (!inCondition(arm, self.lines.coverable[row])) continue;
            const r = self.lines.row_regions[row];
            left[r - function] = null;
            const next = by_increment.nextOf(r);
            if (next.len != 2) continue;
            // Without counters, as at a bounds check, it tells no arm.
            const a = firstCounters(by_increment, next[0]) orelse continue;
            const b = firstCounters(by_increment, next[1]) orelse continue;
            left[r - function] = if (a[1] < b[0]) .{ .then, .otherwise } else if (b[1] < a[0]) .{ .otherwise, .then } else @splat(.unknown);
        };
        return by_increment.lastWays(arena, function, left);
    }

    fn inCondition(arm: *const Arm, row: ResolvedLocation) bool {
        const at: branches.Pos = .{ .line = row.line, .column = @intCast(row.column) };
        return !branches.Pos.lessThan({}, at, arm.condition[0]) and !branches.Pos.lessThan({}, arm.condition[1], at);
    }

    /// The counters of region `r`, or of the one it jumps to: unoptimised code
    /// branches to a jump of its own for each arm.
    fn firstCounters(result: *const flow.Result, r: u32) ?[2]u64 {
        if (result.regions[r].counters) |c| return c;
        const next = result.nextOf(r);
        return if (next.len == 1) result.regions[next[0]].counters else null;
    }
};

/// Whether `lines` has rows, in the function and file of `row`, that all did
/// not run.
fn neverRan(rows: LineRows, states: []const RowState, row: u32, lines: *const branches.IfBodies.Arm) bool {
    var any = false;
    var line = lines.first;
    while (line <= lines.last) : (line += 1) {
        for (rows.ofLine(rows.result.regions[rows.row_regions[row]].function, rows.coverable[row].file, line)) |other| {
            if (states[other] != .missed) return false;
            any = true;
        }
    }
    return any;
}

/// Marks as hit the lines that certainly ran although no single block of
/// theirs did: for each set of regions at least one of which ran (see
/// `flow.Choice`), a line with a row in every region of the set.
fn settleChoices(
    allocator: std.mem.Allocator,
    result: flow.Result,
    coverable: []const ResolvedLocation,
    states: []RowState,
    row_regions: []const u32,
) !void {
    if (result.choices.len == 0) return;

    // Row indices grouped by region (a counting sort): the rows of region `r`
    // are `order[first[r]..first[r + 1]]`.
    const first = try allocator.alloc(u32, result.regions.len + 1);
    defer allocator.free(first);
    @memset(first, 0);
    for (row_regions) |r| if (r != no_region) {
        first[r + 1] += 1;
    };
    for (1..first.len) |i| first[i] += first[i - 1];
    const order = try allocator.alloc(u32, first[first.len - 1]);
    defer allocator.free(order);
    const cursor = try allocator.dupe(u32, first[0 .. first.len - 1]);
    defer allocator.free(cursor);
    for (row_regions, 0..) |r, i| if (r != no_region) {
        order[cursor[r]] = @intCast(i);
        cursor[r] += 1;
    };

    for (0..result.choices.len) |c| {
        const members = result.choiceRegions(c);
        const lead = members[0];
        for (order[first[lead]..first[lead + 1]]) |row| {
            if (states[row] != .unknown) continue;
            const key: LineKey = .{ .file = coverable[row].file, .line = coverable[row].line };
            const in_all = for (members[1..]) |m| {
                if (!regionHasLine(order[first[m]..first[m + 1]], coverable, states, key)) break false;
            } else true;
            if (!in_all) continue;
            for (members) |m| for (order[first[m]..first[m + 1]]) |other| {
                if (states[other] == .unknown and LineKey.Context.eql(.{}, key, .{ .file = coverable[other].file, .line = coverable[other].line }))
                    states[other] = .hit;
            };
        }
    }
}

fn regionHasLine(rows: []const u32, coverable: []const ResolvedLocation, states: []const RowState, key: LineKey) bool {
    for (rows) |row| {
        if (states[row] != .unknown and states[row] != .hit) continue;
        if (LineKey.Context.eql(.{}, key, .{ .file = coverable[row].file, .line = coverable[row].line })) return true;
    }
    return false;
}

/// Decide, for every line-table row, whether its code ran.
///
/// Rows inside a function whose control flow was analysed take the status of
/// the basic block they start in. Anything else falls back to address order:
/// a row belongs to the last block starting at or before its address, and ran
/// if that block did. Address order must be compared in address space, not
/// line space: a Debug build emits panic/overflow handlers that carry the
/// *same line* as the arithmetic they guard but live at distant addresses.
fn attributeRows(
    allocator: std.mem.Allocator,
    exec_keys: []const AddrKey,
    block_keys: []const AddrKey,
    coverable_keys: []const AddrKey,
    flow_input: ?FlowInput,
    /// Out: per row, the index of its flow region, or `no_region`.
    row_regions: []u32,
) ![]RowState {
    // obj -> sorted block starts, flagged with whether they executed.
    var by_obj: std.AutoHashMapUnmanaged(usize, std.ArrayList(Block)) = .empty;
    defer {
        var it = by_obj.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        by_obj.deinit(allocator);
    }

    for (block_keys) |b| {
        const gop = try by_obj.getOrPut(allocator, b.obj);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, .{ .addr = b.addr, .executed = false });
    }

    var it = by_obj.valueIterator();
    while (it.next()) |list| std.mem.sort(Block, list.items, {}, Block.lessThan);

    // Flag the blocks that ran. An executed PC is itself a block start, so it
    // matches an entry exactly.
    for (exec_keys) |e| {
        const list = by_obj.getPtr(e.obj) orelse continue;
        const idx = std.sort.lowerBound(Block, list.items, e.addr, struct {
            fn order(ctx: u64, item: Block) std.math.Order {
                return std.math.order(ctx, item.addr);
            }
        }.order);
        if (idx < list.items.len and list.items[idx].addr == e.addr) list.items[idx].executed = true;
    }

    const states = try allocator.alloc(RowState, coverable_keys.len);
    errdefer allocator.free(states);

    for (coverable_keys, states, row_regions) |key, *state, *region| {
        region.* = no_region;
        if (flow_input) |fl| if (Span.vaddrOf(fl.spans, key)) |va| if (fl.result.regionAt(va)) |ri| {
            const r = fl.result.regions[ri];
            region.* = @intCast(ri);
            state.* = if (va < r.counter_end) .inherited else switch (r.status) {
                .executed => .hit,
                .not_executed => .missed,
                .unknown => .unknown,
            };
            continue;
        };
        state.* = .missed;
        const list = by_obj.get(key.obj) orelse continue;
        const idx = std.sort.upperBound(Block, list.items, key.addr, struct {
            fn order(ctx: u64, item: Block) std.math.Order {
                return std.math.order(ctx, item.addr);
            }
        }.order);
        if (idx == 0) continue; // before the first instrumented block
        if (list.items[idx - 1].executed) state.* = .hit_by_order;
    }
    return states;
}

/// Coverable rows that carry a verdict. Drops rows that start on a counter
/// increment, and every row of a line that was not hit but has a row the
/// control flow could not settle: such a line is neither proven to run nor
/// proven not to, so reporting it either way would be a guess. Each line that
/// disappears entirely is appended to `unsettled`, which takes ownership of
/// one of its rows.
fn dropUnsettledRows(
    allocator: std.mem.Allocator,
    coverable: []ResolvedLocation,
    states: []const RowState,
    hits: []const ResolvedLocation,
    unsettled: *std.ArrayList(ResolvedLocation),
) ![]ResolvedLocation {
    var hit_lines: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer hit_lines.deinit(allocator);
    for (hits) |h| try hit_lines.put(allocator, .{ .file = h.file, .line = h.line }, {});

    var unknown: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer unknown.deinit(allocator);
    var any_inherited = false;
    for (coverable, states) |row, state| {
        if (state == .inherited) any_inherited = true;
        if (state != .unknown) continue;
        const k: LineKey = .{ .file = row.file, .line = row.line };
        if (!hit_lines.contains(k)) try unknown.put(allocator, k, {});
    }
    if (unknown.count() == 0 and !any_inherited) return coverable;

    var kept: std.ArrayList(ResolvedLocation) = .empty;
    errdefer kept.deinit(allocator);
    var dropped: std.ArrayList(ResolvedLocation) = .empty;
    defer dropped.deinit(allocator);
    for (coverable, states) |row, state| {
        if (state == .inherited or unknown.contains(.{ .file = row.file, .line = row.line })) {
            try dropped.append(allocator, row);
        } else {
            try kept.append(allocator, row);
        }
    }

    // Lines that lost every row. A line that keeps a row elsewhere, or that
    // was hit, is still reported and so is not counted.
    var kept_lines: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer kept_lines.deinit(allocator);
    for (kept.items) |row| try kept_lines.put(allocator, .{ .file = row.file, .line = row.line }, {});
    var gone: std.HashMapUnmanaged(LineKey, void, LineKey.Context, 80) = .empty;
    defer gone.deinit(allocator);
    const keep_row = try allocator.alloc(bool, dropped.items.len);
    defer allocator.free(keep_row);
    @memset(keep_row, false);
    for (dropped.items, 0..) |row, i| {
        const k: LineKey = .{ .file = row.file, .line = row.line };
        if (row.line == 0 or kept_lines.contains(k) or hit_lines.contains(k)) continue;
        const gop = try gone.getOrPut(allocator, k);
        if (!gop.found_existing) keep_row[i] = true;
    }
    try unsettled.ensureUnusedCapacity(allocator, gone.count());
    const out = try kept.toOwnedSlice(allocator);

    // Nothing below can fail, so no row changes owner on an error path.
    for (dropped.items, keep_row) |row, moved| {
        if (moved) unsettled.appendAssumeCapacity(row) else allocator.free(row.file);
    }
    allocator.free(coverable);
    return out;
}

const LineKey = struct {
    file: []const u8,
    line: u32,

    const Context = struct {
        pub fn hash(_: Context, k: LineKey) u64 {
            return std.hash.Wyhash.hash(k.line, k.file);
        }
        pub fn eql(_: Context, a: LineKey, b: LineKey) bool {
            return a.line == b.line and std.mem.eql(u8, a.file, b.file);
        }
    };
};

/// `std.debug.Info.load`, except on 32-bit hosts: there std's MachOFile does
/// not compile, so load ELF directly and never reference the Mach-O path.
fn loadInfo(gpa: std.mem.Allocator, io: std.Io, path: std.Build.Cache.Path, coverage: *debug.Coverage) debug.Info.LoadError!debug.Info {
    if (@sizeOf(usize) >= 8) return debug.Info.load(gpa, io, path, coverage, builtin.object_format, builtin.cpu.arch);
    if (builtin.object_format != .elf) return error.UnsupportedDebugInfo;
    var file = try path.root_dir.handle.openFile(io, path.sub_path, .{});
    defer file.close(io);
    var elf_file: debug.ElfFile = try .load(gpa, io, file, null, &.none);
    errdefer deinitDebugFile(&elf_file, gpa, io);
    if (elf_file.dwarf == null) return error.MissingDebugInfo;
    try elf_file.dwarf.?.open(gpa, .{});
    return .{ .impl = .{ .elf = elf_file }, .coverage = coverage };
}

// Zig master added an I/O parameter when debug files moved to MemoryMap.
fn deinitDebugFile(file: anytype, gpa: std.mem.Allocator, io: std.Io) void {
    const File = @typeInfo(@TypeOf(file)).pointer.child;
    if (@typeInfo(@TypeOf(File.deinit)).@"fn".param_types.len == 3) {
        file.deinit(gpa, io);
    } else {
        file.deinit(gpa);
    }
}

/// The executable's bytes, as already mapped by the debug-info loader.
fn mappedBinary(info: *debug.Info) []const u8 {
    return switch (info.impl) {
        .elf => |*ef| if (@typeInfo(@TypeOf(ef.mapped_file)) == .pointer) ef.mapped_file else ef.mapped_file.memory,
        .macho => |*mf| if (@hasField(debug.MachOFile, "mapped_file")) mf.mapped_file.memory else mf.mapped_memory,
    };
}

/// The rows `doubtSharedRows` marked, and what is needed to unsettle them.
const Doubt = struct {
    /// The row behind each hit.
    rows: []const u32,
    doubted: []const bool,
    states: []RowState,
    /// As in `Reading.increments`. A row that nothing shows to have run or not is
    /// kept then, or its line would stay missed.
    only_unsettles: bool = false,
};

/// Withdraw covered claims that the evidence does not actually reach.
///
/// The compiler places coverage points where fuzzing benefits, not at every
/// branch, so a conditional body often has none of its own and would otherwise
/// inherit the status of the code before it — reporting a never-taken branch as
/// covered. A line inside such a body is only claimed when a coverage point
/// *within that body* executed. Erring towards "not covered" is deliberate: an
/// overstated line hides untested code, an understated one merely understates.
///
/// Takes ownership of `hits` and returns the surviving subset.
fn dropUnprovenBranches(
    allocator: std.mem.Allocator,
    sources: *Sources,
    hits: []ResolvedLocation,
    /// Per hit: proven by control flow rather than inferred from address order.
    from_flow: []const bool,
    blocks: []const ResolvedLocation,
    counts: []const u8,
    entries: []const BodyEntry,
    /// A doubted row that survives the checks here becomes `unknown`. One that
    /// does not is left as it is, and so stays missed.
    doubt: Doubt,
) ![]ResolvedLocation {
    if (blocks.len != counts.len or hits.len == 0) return hits;

    // Body entries per file.
    const Entry = struct {
        line: u32,
        column: u32,
        executed: bool,
        /// Whether it can be the entry of the body around it.
        opens: bool = true,
        /// The line of the `and` or `or` it is in the right side of, if zero
        /// there. It is not the entry of a body that holds the operator.
        operator: u32 = 0,
    };
    var entry_map: std.StringHashMapUnmanaged(std.ArrayList(Entry)) = .empty;
    defer {
        var it = entry_map.valueIterator();
        while (it.next()) |v| v.deinit(allocator);
        entry_map.deinit(allocator);
    }
    for (entries) |e| {
        const gop = try entry_map.getOrPut(allocator, e.file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, .{ .line = e.line, .column = e.column, .executed = e.executed });
    }
    // A counter inside a nested conditional of a body's statement (the early
    // return of `if (len < 2) return -1;`, or a `try`'s error path) is not
    // that body's entry, nor is one that is zero in the right side of an `and`
    // or `or`. Mark those, reading each file once.
    {
        var it = entry_map.iterator();
        while (it.next()) |fe| {
            const list = fe.value_ptr;
            const src = try sources.text(fe.key_ptr.*) orelse continue; // unreadable: keep the entries as they are
            std.mem.sort(Entry, list.items, {}, struct {
                fn lt(_: void, a: Entry, b: Entry) bool {
                    return branches.Pos.lessThan({}, .{ .line = a.line, .column = a.column }, .{ .line = b.line, .column = b.column });
                }
            }.lt);
            const pos = try allocator.alloc(branches.Pos, list.items.len);
            defer allocator.free(pos);
            const places = try allocator.alloc(branches.Place, list.items.len);
            defer allocator.free(places);
            for (list.items, pos) |e, *p| p.* = .{ .line = e.line, .column = e.column };
            branches.markNested(src, pos, places);
            for (list.items, places) |*e, place| switch (place) {
                .entry => {},
                .operand => |at| if (!e.executed) {
                    e.operator = at;
                },
                .nested => e.opens = false,
            };
        }
    }

    // Coverage points per file, with whether each one fired.
    const Point = struct { line: u32, executed: bool };
    var points: std.StringHashMapUnmanaged(std.ArrayList(Point)) = .empty;
    defer {
        var it = points.valueIterator();
        while (it.next()) |v| v.deinit(allocator);
        points.deinit(allocator);
    }
    for (blocks, counts) |loc, count| {
        if (loc.line == 0) continue;
        const gop = try points.getOrPut(allocator, loc.file);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, .{ .line = loc.line, .executed = count != 0 });
    }

    // Conditional body spans, parsed once per file. The keys are owned copies:
    // a dropped hit's path is freed below, and a map keyed on it would be left
    // hashing freed memory. Null for a source that cannot be read.
    var spans: std.StringHashMapUnmanaged(?[]const branches.Span) = .empty;
    defer {
        var it = spans.iterator();
        while (it.next()) |e| {
            allocator.free(e.key_ptr.*);
            if (e.value_ptr.*) |parsed| allocator.free(parsed);
        }
        spans.deinit(allocator);
    }

    var kept: std.ArrayList(ResolvedLocation) = .empty;
    errdefer kept.deinit(allocator);

    for (hits, from_flow, doubt.rows) |loc, flow_proven, row| {
        const read_spans = spans.get(loc.file) orelse blk: {
            const parsed: ?[]const branches.Span = if (try sources.text(loc.file)) |src| try branches.conditionalBodies(allocator, src) else null;
            errdefer if (parsed) |p| allocator.free(p);
            const key = try allocator.dupe(u8, loc.file);
            errdefer allocator.free(key);
            try spans.put(allocator, key, parsed);
            break :blk parsed;
        };
        const file_spans = read_spans orelse &.{};

        // Without the source, nothing shows that a line ran: its code can be that
        // of another line, in Debug builds too.
        var unsure = read_spans == null and !doubt.only_unsettles;
        const keep = if (branches.innermost(file_spans, loc.line)) |body| inside: {
            if (flow_proven) {
                // The control flow says this row ran, but Zig sometimes stamps
                // code after a body with the body's last line. If the body has
                // an entry counter and none of its copies ran, the body never
                // ran, and the row belongs to the code that follows it.
                const es = entry_map.get(loc.file) orelse break :inside true;
                var any = false;
                var skipped = false;
                // When the body before the brace never ran, what is past the
                // brace is judged by its own counters. The code after the whole
                // statement can carry that line too, so the first counter past
                // the brace, which runs before the rest, must have run as well.
                const after = loc.line == body.end_line and loc.column > body.end_column;
                var first: u32 = 0;
                var first_ran = false;
                var counted = false;
                var ran = false;
                for (es.items) |e| {
                    if (after and e.line == loc.line and e.column > body.end_column) {
                        if (first == 0) first = e.column; // sorted
                        if (e.column == first and e.executed) first_ran = true;
                        if (e.column == loc.column) {
                            counted = true;
                            if (e.executed) ran = true;
                        }
                    }
                    if (!e.opens) continue;
                    const s = branches.innermost(file_spans, e.line) orelse continue;
                    if (s.start_line != body.start_line or s.end_line != body.end_line) continue;
                    // A body's entry counter sits on its first statement. One
                    // further in belongs to code after an early exit, such as
                    // the rest of a prong whose first statement is a guard.
                    if (s.first_line != 0 and e.line > s.first_line) continue;
                    // With no other entry, nothing shows that the body ran.
                    if (e.operator > s.start_line) {
                        skipped = true;
                        continue;
                    }
                    if (e.executed) break :inside true;
                    any = true;
                }
                if (ran and first_ran) break :inside true;
                unsure = if (any) after and (ran or !counted) else skipped and !doubt.only_unsettles;
                break :inside !any or unsure;
            }
            const pts = points.get(loc.file) orelse break :inside false;

            // The compiler puts a coverage point on the body's opening line that
            // counts entries into the body — it stays at zero when a loop never
            // iterates or a branch is never taken. That is a verdict, not an
            // inference, so prefer it when present. Any zero means "not entered".
            var saw_entry = false;
            for (pts.items) |p| {
                if (p.line != body.start_line) continue;
                if (!p.executed) break :inside false;
                saw_entry = true;
            }
            if (saw_entry) break :inside true;

            // No entry counter: fall back to requiring proof from strictly
            // inside. The opening line carries the condition and the closing
            // line is where control merges again, so neither proves anything.
            for (pts.items) |p| {
                if (p.executed and p.line > body.start_line and p.line < body.end_line) break :inside true;
            }
            break :inside false;
        } else true;

        if (keep and !unsure and !doubt.doubted[row]) {
            try kept.append(allocator, loc);
        } else {
            if (keep) doubt.states[row] = .unknown;
            allocator.free(loc.file);
        }
    }

    allocator.free(hits);
    return kept.toOwnedSlice(allocator);
}

fn dupeLocations(allocator: std.mem.Allocator, locs: []const ResolvedLocation) ![]ResolvedLocation {
    var out: std.ArrayList(ResolvedLocation) = .empty;
    errdefer {
        for (out.items) |loc| allocator.free(loc.file);
        out.deinit(allocator);
    }
    for (locs) |loc| {
        if (loc.line == 0) continue;
        try out.append(allocator, .{
            .file = try allocator.dupe(u8, loc.file),
            .line = loc.line,
            .column = loc.column,
        });
    }
    return out.toOwnedSlice(allocator);
}

/// Walk every compile unit's line-number table and collect one ResolvedLocation
/// per coverable source line. Paths are reconstructed from the same DWARF
/// directory/file strings the address resolver uses, so they match hit paths.
fn enumerateCoverable(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    keys: *std.ArrayList(AddrKey),
    unreadable: *usize,
) ![]ResolvedLocation {
    var out: std.ArrayList(ResolvedLocation) = .empty;
    errdefer {
        for (out.items) |loc| allocator.free(loc.file);
        out.deinit(allocator);
    }

    switch (info.impl) {
        .elf => |*ef| try enumerateDwarf(allocator, sources, &ef.dwarf.?, &out, keys, unreadable),
        .macho => |*mf| {
            // Mach-O debug info is split per object file, loaded lazily during
            // address resolution.
            for (mf.ofiles.values()) |*maybe_of| {
                const of = &(maybe_of.* catch {
                    unreadable.* += 1;
                    continue;
                });
                try enumerateDwarf(allocator, sources, &of.dwarf, &out, keys, unreadable);
            }
        },
    }

    return out.toOwnedSlice(allocator);
}

fn enumerateDwarf(
    allocator: std.mem.Allocator,
    sources: *Sources,
    d: *debug.Dwarf,
    out: *std.ArrayList(ResolvedLocation),
    keys: *std.ArrayList(AddrKey),
    unreadable: *usize,
) !void {
    const obj = @intFromPtr(d);
    for (d.compile_units.items(.compile_unit), 0..) |*cu, i| {
        // Address resolution may already have populated this CU's cache, and
        // populateSrcLocCache asserts it has not.
        if (cu.src_loc_cache == null) d.populateSrcLocCache(allocator, @fromBackingInt(i)) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // A unit with no line table has nothing to lose.
            if (cu.stmt_list != null) unreadable.* += 1;
            continue;
        };
        const slc = &cu.src_loc_cache.?;
        for (slc.line_table.keys(), slc.line_table.values()) |addr, entry| {
            if (entry.isInvalid()) continue; // end_sequence marker
            if (entry.line == 0) continue;
            const path = try sourcePath(allocator, sources, cu, slc, entry.file) orelse continue;
            try out.append(allocator, .{ .file = path, .line = entry.line, .column = entry.column });
            try keys.append(allocator, .{ .obj = obj, .addr = addr });
        }
    }
}

/// Zig 0.17 can give a function's own rows, those not for any statement, a line
/// from somewhere else, seen with generic functions: another function's, or one
/// past the end of the file. The statements' rows and `DW_AT_decl_line` are
/// right. Put the wrong rows back on the line of the body's opening brace,
/// where a correct table (and 0.18) has them.
fn repairFunctionStarts(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    unparsed: *std.BufSet,
) Sources.Error!void {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var files: BodyLines = .empty;
    switch (info.impl) {
        .elf => |*ef| if (ef.dwarf) |*d| try repairDwarf(arena.allocator(), allocator, sources, d, &files, unparsed),
        .macho => |*mf| for (mf.ofiles.values()) |*maybe_of| {
            const of = &(maybe_of.* catch continue);
            try repairDwarf(arena.allocator(), allocator, sources, &of.dwarf, &files, unparsed);
        },
    }
}

/// Source path -> `branches.functionBodyLines` of that file.
const BodyLines = std.StringHashMapUnmanaged(?std.AutoHashMapUnmanaged(u32, u32));

fn repairDwarf(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    sources: *Sources,
    d: *debug.Dwarf,
    files: *BodyLines,
    unparsed: *std.BufSet,
) Sources.Error!void {
    for (d.compile_units.items(.compile_unit), 0..) |*cu, i| {
        if (cu.funcs_by_pc.len == 0) continue;
        if (cu.src_loc_cache == null) d.populateSrcLocCache(allocator, @fromBackingInt(i)) catch |err| if (err == error.OutOfMemory) return error.OutOfMemory else continue;
        const slc = &cu.src_loc_cache.?;
        const addrs = slc.line_table.keys();
        const rows = slc.line_table.values();
        // Only concrete functions: an inline instance starts inside its caller.
        const top = @backingInt(cu.funcs_start);
        for (cu.funcs_by_pc.items(.low_pc)[top..], cu.funcs_by_pc.items(.high_pc)[top..], cu.funcs_by_pc.items(.func)[top..]) |low, high, fi| {
            const decl_line = cu.funcs.items[@backingInt(fi)].decl_line orelse continue;
            const n = std.sort.lowerBound(u64, addrs, low, debug.Dwarf.order_u64);
            if (n == addrs.len or addrs[n] != low) continue;
            const first = rows[n];
            if (first.isInvalid()) continue;
            const path = try sourcePath(arena, sources, cu, slc, first.file) orelse continue;
            if (!std.mem.endsWith(u8, path, ".zig")) continue;
            const file = try files.getOrPut(arena, path);
            if (!file.found_existing) {
                file.value_ptr.* = @as(std.AutoHashMapUnmanaged(u32, u32), .empty);
                if (try sources.text(path)) |src| {
                    file.value_ptr.* = try branches.functionBodyLines(arena, src);
                    if (file.value_ptr.* == null) try unparsed.insert(path);
                } // unreadable: keep the rows as they are
            }
            const line = startLine(file.value_ptr.*, decl_line) orelse continue;
            var end = n;
            while (end < addrs.len and addrs[end] < high) end += 1;
            repairRows(rows[n..end], line);
        }
    }
}

/// The line for the start of the function declared on `decl_line`, or null to
/// leave its rows alone. Without `lines`, as the source does not parse, it is
/// that of the declaration: the line of its rows may be another function's.
fn startLine(lines: ?std.AutoHashMapUnmanaged(u32, u32), decl_line: u32) ?u32 {
    return if (lines) |l| l.get(decl_line) else decl_line;
}

/// Move the wrong rows among `rows`, one function's in address order, to
/// `line`. The first row's line is the wrong one, if it is not `line` already.
fn repairRows(rows: anytype, line: u32) void {
    if (rows.len == 0) return;
    const first = rows[0];
    // A function that starts with a column starts with code, as a naked one
    // does: its line table is right.
    if (first.line == line or first.line == 0 or first.column != 0) return;
    // The rows before the first statement can have any column. After it, the
    // wrong line comes back (epilogues, spills); only rows without a column are
    // moved, so one that carries a column keeps the wrong line.
    var leading = true;
    for (rows) |*row| {
        if (row.isInvalid() or row.file != first.file) {
            leading = false;
        } else if (row.line == first.line) {
            if (leading or row.column == 0) row.line = line;
        } else if (row.line != 0) {
            leading = false;
        }
    }
}

const FunctionEntry = struct {
    name: []const u8,
    count: ?u32,
    address: u64,
};

fn freeFunctions(allocator: std.mem.Allocator, functions: []ResolvedFunction) void {
    for (functions) |f| {
        allocator.free(f.file);
        allocator.free(f.decl_name);
        allocator.free(f.coverage.name);
    }
    allocator.free(functions);
}

/// Source path -> `branches.copiedFunctionLines` of that file; null when it
/// cannot be read or does not parse.
const CopiedLines = struct {
    sources: *Sources,
    arena: std.mem.Allocator,
    unparsed: *std.BufSet,
    files: std.StringHashMapUnmanaged(?std.AutoHashMapUnmanaged(u32, void)) = .empty,

    /// Whether the function with code of `line` of `path` may have copies. True
    /// when there is no source to tell by, which can only lower what is hit.
    fn has(self: *CopiedLines, path: []const u8, line: u32) Sources.Error!bool {
        if (!std.mem.endsWith(u8, path, ".zig")) return false;
        const file = try self.files.getOrPut(self.arena, path);
        if (!file.found_existing) {
            file.key_ptr.* = try self.arena.dupe(u8, path);
            file.value_ptr.* = null;
            if (try self.sources.text(path)) |src| {
                file.value_ptr.* = try branches.copiedFunctionLines(self.arena, src);
                if (file.value_ptr.* == null) try self.unparsed.insert(path);
            }
        }
        const lines = file.value_ptr.* orelse return true;
        return lines.contains(line);
    }
};

fn enumerateFunctions(
    allocator: std.mem.Allocator,
    sources: *Sources,
    info: *debug.Info,
    entries: *const std.AutoHashMapUnmanaged(AddrKey, FunctionEntry),
    unparsed: *std.BufSet,
) Sources.Error![]ResolvedFunction {
    var out: std.ArrayList(ResolvedFunction) = .empty;
    errdefer {
        for (out.items) |f| {
            allocator.free(f.file);
            allocator.free(f.decl_name);
            allocator.free(f.coverage.name);
        }
        out.deinit(allocator);
    }
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    var copied: CopiedLines = .{ .sources = sources, .arena = arena.allocator(), .unparsed = unparsed };
    switch (info.impl) {
        .elf => |*ef| if (ef.dwarf) |*d| try enumerateDwarfFunctions(allocator, sources, d, entries, &copied, &out),
        .macho => |*mf| for (mf.ofiles.values()) |*maybe_of| {
            const of = &(maybe_of.* catch continue);
            try enumerateDwarfFunctions(allocator, sources, &of.dwarf, entries, &copied, &out);
        },
    }
    return out.toOwnedSlice(allocator);
}

fn enumerateDwarfFunctions(
    allocator: std.mem.Allocator,
    sources: *Sources,
    d: *const debug.Dwarf,
    entries: *const std.AutoHashMapUnmanaged(AddrKey, FunctionEntry),
    copied: *CopiedLines,
    out: *std.ArrayList(ResolvedFunction),
) Sources.Error!void {
    for (d.compile_units.items(.compile_unit)) |*cu| {
        // The line enumeration has already populated these caches.
        const slc = if (cu.src_loc_cache) |*cache| cache else continue;
        if (cu.funcs_by_pc.len == 0) continue;
        const top_level_start = @backingInt(cu.funcs_start);
        for (cu.funcs_by_pc.items(.low_pc), cu.funcs_by_pc.items(.high_pc), cu.funcs_by_pc.items(.func), 0..) |low, high, fi, i| {
            if (low >= high) continue;
            const f = cu.funcs.items[@backingInt(fi)];
            const debug_name = std.mem.span(f.name) orelse continue;
            const concrete = i >= top_level_start;
            const entry = if (concrete) entries.get(.{ .obj = @intFromPtr(d), .addr = low }) else null;
            const row = if (concrete) row: {
                // Require a row inside the body. A lookup backwards across
                // the boundary could land in a different function.
                var n = std.sort.lowerBound(u64, slc.line_table.keys(), low, debug.Dwarf.order_u64);
                while (n < slc.line_table.count() and slc.line_table.keys()[n] < high) : (n += 1) {
                    const row = slc.line_table.values()[n];
                    if (!row.isInvalid() and row.line != 0) break :row row;
                }
                continue;
            } else f.call_loc orelse continue;
            // For inline instances use the DWARF call site. Zig can stamp the
            // inline body's first line-table row with the caller's line number
            // paired with the callee's file.
            if (row.isInvalid() or row.line == 0) continue;
            const file = try sourcePath(allocator, sources, cu, slc, row.file) orelse continue;
            errdefer allocator.free(file);
            const name = try allocator.dupe(u8, if (entry) |e| e.name else debug_name);
            errdefer allocator.free(name);
            const decl_name = try allocator.dupe(u8, debug_name);
            errdefer allocator.free(decl_name);
            try out.append(allocator, .{
                .file = file,
                .decl_name = decl_name,
                .copied = try copied.has(file, row.line),
                .address = if (entry) |e| e.address else null,
                .coverage = .{
                    .name = name,
                    .start_line = row.line,
                    .hit_count = if (entry) |e| e.count else null,
                },
            });
        }
    }
}

/// The path of line-table file `file` in compile unit `cu`, or null when the
/// index is out of range. Caller owns the result.
fn sourcePath(
    allocator: std.mem.Allocator,
    sources: *Sources,
    cu: *const debug.Dwarf.CompileUnit,
    slc: *const debug.Dwarf.CompileUnit.SrcLocCache,
    file: u32,
) error{OutOfMemory}!?[]u8 {
    // DWARF < 5 file indices are 1-based; >= 5 are 0-based.
    const shift: u32 = if (slc.version < 5) 1 else 0;
    if (file < shift) return null;
    const fi = file - shift;
    if (fi >= slc.files.len) return null;
    const fe = slc.files[fi];
    if (fe.dir_index >= slc.directories.len) return null;
    // DWARF 5 also records the compilation directory as directory 0.
    const comp_dir: []const u8 = cu.comp_dir orelse
        if (slc.directories.len > 0) slc.directories[0].path else "";
    return try joinSourcePath(allocator, sources, comp_dir, slc.directories[fe.dir_index].path, fe.path, buildRoot(comp_dir, slc, fi));
}

/// The directory that the relative path of file `fi` starts from, null if the
/// debug info does not say. Zig names a source by where it ran and the path from
/// there, so that directory is listed with the sources in `comp_dir`, which is
/// the one of the root module and can be further down.
fn buildRoot(comp_dir: []const u8, slc: *const debug.Dwarf.CompileUnit.SrcLocCache, fi: usize) ?[]const u8 {
    const isAbs = std.fs.path.isAbsolute;
    if (isAbs(slc.files[fi].path) or isAbs(slc.directories[slc.files[fi].dir_index].path)) return null;
    for (slc.files) |source| {
        if (source.dir_index >= slc.directories.len) continue;
        const dir = slc.directories[source.dir_index].path;
        if (!isAbs(dir)) {
            // The root module is in the cache too, so `comp_dir` ends with its hash.
            const cache = stale.cacheOf(comp_dir) orelse continue;
            const own = std.fs.path.dirname(source.path) orelse continue;
            if (!std.mem.eql(u8, comp_dir[cache.len..], own) or !std.mem.endsWith(u8, cache[0 .. cache.len - 1], dir)) continue;
            const root = cache[0 .. cache.len - 1 - dir.len];
            if (std.mem.endsWith(u8, root, "/")) return root;
            continue;
        }
        if (comp_dir.len <= dir.len or comp_dir[dir.len] != '/' or !std.mem.startsWith(u8, comp_dir, dir)) continue;
        const below = comp_dir[dir.len + 1 ..];
        if (source.path.len > below.len and source.path[below.len] == '/' and std.mem.startsWith(u8, source.path, below)) return dir;
    }
    return null;
}

/// Build a source path the way DWARF defines it: a relative file name is
/// relative to its directory entry, and a relative directory entry is relative
/// to the compile unit's compilation directory (`DW_AT_comp_dir`).
///
/// Skipping the last step is what made Linux reports list ~140 files of Zig's
/// std and compiler_rt as project files: their compile units use the directory
/// entries `std` and `compiler_rt`, relative to the Zig lib directory.
///
/// A source in a Zig cache is given the path it has (`Sources.locate`).
pub fn joinSourcePath(
    allocator: std.mem.Allocator,
    sources: *Sources,
    comp_dir: []const u8,
    dir: []const u8,
    file: []const u8,
    build_root: ?[]const u8,
) error{OutOfMemory}![]u8 {
    const isAbs = std.fs.path.isAbsolute;
    const joined = if (isAbs(file))
        try allocator.dupe(u8, file)
    else if (dir.len > 0 and isAbs(dir))
        try std.fs.path.join(allocator, &.{ dir, file })
    else if (comp_dir.len > 0 and dir.len > 0)
        try std.fs.path.join(allocator, &.{ comp_dir, dir, file })
    else if (comp_dir.len > 0)
        try std.fs.path.join(allocator, &.{ comp_dir, file })
    else if (dir.len > 0)
        try std.fs.path.join(allocator, &.{ dir, file })
    else
        try allocator.dupe(u8, file);
    if (!isAbs(joined)) return joined;
    // Resolve `.` and `..` so the path names the file it really is: the
    // project filter compares prefixes, and `<project>/../x` is not in it.
    defer allocator.free(joined);
    const given = try std.fs.path.resolveAlloc(allocator, &.{joined});
    errdefer allocator.free(given);
    const path = try sources.locate(given, dir, file, build_root);
    if (path.ptr == given.ptr) return given;
    const copy = try allocator.dupe(u8, path);
    allocator.free(given);
    return copy;
}

/// Drop locations whose line lies past the end of their source file.
///
/// Stop-gap for a Zig compiler bug, not a zcov one: in the LLVM backend,
/// `genBodyDebugScope` (src/codegen/llvm/FuncGen.zig, around lines 644-717 at
/// 99ab0934a) switches to an inline callee's file without updating
/// `prev_dbg_line`/`prev_dbg_column`, and does not restore them on the way
/// out. The line table then holds rows that pair one file with another file's
/// line number, e.g. `src/root.zig:58` in a 28-line file (the 58 is
/// `std/testing.zig:58`, inside `expectEqual`). Rows past the end of the file
/// are certainly wrong, so they are dropped. Wrong rows that happen to land
/// inside the file cannot be told apart and are kept.
///
/// A file that cannot be read keeps all its rows. On success `locs` is
/// consumed and the surviving rows are returned; on error it is left untouched.
fn dropPastEof(
    allocator: std.mem.Allocator,
    sources: *Sources,
    locs: []ResolvedLocation,
) ![]ResolvedLocation {
    // Line count per file, read once. null = unreadable, keep everything.
    var line_counts: std.StringHashMapUnmanaged(?u32) = .empty;
    defer {
        var it = line_counts.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        line_counts.deinit(allocator);
    }

    // Everything that can fail happens before `locs` is touched.
    for (locs) |loc| {
        if (loc.line == 0 or line_counts.contains(loc.file)) continue;
        const count: ?u32 = if (try sources.text(loc.file)) |src| countLines(src) else null;
        const key = try allocator.dupe(u8, loc.file);
        line_counts.put(allocator, key, count) catch |e| {
            allocator.free(key);
            return e;
        };
    }
    var keep: usize = 0;
    for (locs) |loc| {
        if (!pastEof(loc, &line_counts)) keep += 1;
    }

    const out = try allocator.alloc(ResolvedLocation, keep);
    var n: usize = 0;
    for (locs) |loc| {
        if (pastEof(loc, &line_counts)) {
            if (!std.mem.eql(u8, loc.file, "<unknown>")) allocator.free(loc.file);
        } else {
            out[n] = loc;
            n += 1;
        }
    }
    std.debug.assert(n == keep);
    allocator.free(locs);
    return out;
}

fn pastEof(loc: ResolvedLocation, line_counts: *const std.StringHashMapUnmanaged(?u32)) bool {
    const count = line_counts.get(loc.file) orelse return false;
    return loc.line > (count orelse return false);
}

/// Number of lines in `src`, counting a last line without a newline.
fn countLines(src: []const u8) u32 {
    var n: u32 = @intCast(std.mem.count(u8, src, "\n"));
    if (src.len > 0 and src[src.len - 1] != '\n') n += 1;
    return n;
}

fn freeLocations(allocator: std.mem.Allocator, locs: []ResolvedLocation) void {
    for (locs) |loc| {
        if (!std.mem.eql(u8, loc.file, "<unknown>")) allocator.free(loc.file);
    }
    allocator.free(locs);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "report binary paths must name a file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    try validateBinaryPath("test-bin");
    try validateBinaryPath("out/test-bin");
    try validateBinaryPath("/out/test-bin");
    for ([_][]const u8{ "", "out/test-bin/", "test\x00bin" }) |path| {
        try std.testing.expectError(error.InvalidBinaryPath, openBinary(io, path));
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "directory", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "empty", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "test-bin", .data = "test" });
    for ([_][]const u8{ "directory", "empty" }) |name| {
        const path = try tmp.dir.realPathFileAlloc(io, name, gpa);
        defer gpa.free(path);
        try std.testing.expectError(error.InvalidBinaryFile, openBinary(io, path));
    }
    const missing = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(missing);
    const missing_bin = try std.fs.path.join(gpa, &.{ missing, "missing-bin" });
    defer gpa.free(missing_bin);
    try std.testing.expectError(error.FileNotFound, openBinary(io, missing_bin));
    const path = try tmp.dir.realPathFileAlloc(io, "test-bin", gpa);
    defer gpa.free(path);
    const binary = try openBinary(io, path);
    defer binary.dir.close(io);
    try std.testing.expectEqualStrings("test-bin", binary.path.sub_path);
}

test "report address slides must fit in a virtual address" {
    const max = std.math.maxInt(u64);
    const min_slide = std.math.minInt(i64);
    const half = @as(u64, 1) << 63;
    try std.testing.expectEqual(max, try vaddrOf(max, 0));
    try std.testing.expectEqual(@as(u64, 0), try vaddrOf(2, 2));
    try std.testing.expectError(error.AddressSlideOutOfRange, vaddrOf(0, 1));
    try std.testing.expectError(error.AddressSlideOutOfRange, vaddrOf(2, 3));
    try std.testing.expectEqual(max, try vaddrOf(max - 1, -1));
    try std.testing.expectError(error.AddressSlideOutOfRange, vaddrOf(max, -1));
    try std.testing.expectEqual(half, try vaddrOf(0, min_slide));
    try std.testing.expectEqual(max, try vaddrOf(half - 1, min_slide));
    try std.testing.expectError(error.AddressSlideOutOfRange, vaddrOf(half, min_slide));
}

test "report address slides preserve discarded PC entries" {
    for ([_]i64{ -4096, 0, 4096 }) |slide| {
        try std.testing.expectEqual(@as(u64, 0), try vaddrOf(1, slide));
    }
}

test "joinSourcePath resolves a relative directory against comp_dir (Linux std/compiler_rt)" {
    const a = std.testing.allocator;
    var sources: Sources = .init(a, std.testing.io);
    defer sources.deinit();
    // What Linux builds emit for Zig's prebuilt fuzzer runtime and compiler_rt:
    // a relative directory entry, relative to the Zig lib directory.
    const p = try joinSourcePath(a, &sources, "/opt/zig/lib", "std", "mem.zig", null);
    defer a.free(p);
    try std.testing.expectEqualStrings("/opt/zig/lib/std/mem.zig", p);

    const q = try joinSourcePath(a, &sources, "/opt/zig/lib", "compiler_rt", "absv.zig", null);
    defer a.free(q);
    try std.testing.expectEqualStrings("/opt/zig/lib/compiler_rt/absv.zig", q);
}

test "joinSourcePath keeps absolute directories and files as they are" {
    const a = std.testing.allocator;
    var sources: Sources = .init(a, std.testing.io);
    defer sources.deinit();
    const p = try joinSourcePath(a, &sources, "/home/u/proj", "/home/u/proj/src", "main.zig", null);
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/u/proj/src/main.zig", p);

    const q = try joinSourcePath(a, &sources, "/home/u/proj", "src", "/abs/file.zig", null);
    defer a.free(q);
    try std.testing.expectEqualStrings("/abs/file.zig", q);
}

test "joinSourcePath with an empty directory entry uses comp_dir" {
    const a = std.testing.allocator;
    var sources: Sources = .init(a, std.testing.io);
    defer sources.deinit();
    const p = try joinSourcePath(a, &sources, "/home/u/proj", "", "build.zig", null);
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/u/proj/build.zig", p);

    // Without any directory information the name is all there is.
    const q = try joinSourcePath(a, &sources, "", "", "build.zig", null);
    defer a.free(q);
    try std.testing.expectEqualStrings("build.zig", q);
}

test "joinSourcePath resolves . and .. in the result" {
    const a = std.testing.allocator;
    var sources: Sources = .init(a, std.testing.io);
    defer sources.deinit();
    const p = try joinSourcePath(a, &sources, "/home/u/proj", "../other/./src", "x.zig", null);
    defer a.free(p);
    try std.testing.expectEqualStrings("/home/u/other/src/x.zig", p);
}

const TestRow = struct {
    line: u32,
    column: u32,
    file: u32 = 1,

    fn isInvalid(_: TestRow) bool {
        return false;
    }
};

fn expectRepaired(brace: u32, before: []const [2]u32, after: []const u32) !void {
    var rows: [16]TestRow = undefined;
    for (before, rows[0..before.len]) |b, *row| row.* = .{ .line = b[0], .column = b[1] };
    repairRows(rows[0..before.len], brace);
    for (after, rows[0..before.len]) |want, row| try std.testing.expectEqual(want, row.line);
}

test "repairRows moves the start rows and the wrong line's later rows without a column" {
    // As Zig 0.17.1 writes a generic function: line:column.
    try expectRepaired(
        15,
        &.{ .{ 57, 0 }, .{ 0, 0 }, .{ 57, 3 }, .{ 16, 5 }, .{ 57, 0 }, .{ 0, 0 }, .{ 17, 5 }, .{ 57, 0 } },
        &.{ 15, 0, 15, 16, 15, 0, 17, 15 },
    );
}

test "repairRows leaves a statement on the wrong line where it is" {
    try expectRepaired(4, &.{ .{ 24, 0 }, .{ 5, 9 }, .{ 24, 9 }, .{ 24, 0 } }, &.{ 4, 5, 24, 4 });
}

test "repairRows changes nothing when there are no rows" {
    try expectRepaired(4, &.{}, &.{});
}

test "repairRows leaves a function that starts with code alone" {
    // A naked function: its first row is its first instruction's.
    try expectRepaired(28, &.{ .{ 29, 5 }, .{ 30, 5 } }, &.{ 29, 30 });
}

const Verdict = enum { run, missed, not_settled };
const TestCounter = struct { pc: u64, count: u8 };

fn testCode(arena: std.mem.Allocator, words: []const u32) ![]const u8 {
    const code = try arena.alloc(u8, words.len * 4);
    for (words, 0..) |w, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], w, .little);
    return code;
}

/// Runs `judgeLines` over one AArch64 function at address 0 whose counters
/// start at 0x1000, and returns the verdict on each row's line. Row `i` is
/// line `i + 1` of `file`.
fn testVerdicts(
    comptime rows: usize,
    words: []const u32,
    /// Per counter: the address the compiler's table gives it, and its value.
    table: []const TestCounter,
    row_addrs: [rows]u64,
    file: []const u8,
    columns: [rows]u32,
    more: struct {
        /// How many functions of unoptimised code the binary has besides.
        plain: u32 = 0,
        /// An inlined range of one call instruction, and the line of `file`
        /// that the inlined function was called from.
        inlined: ?struct { addr: u64, line: u32 } = null,
        /// The line of each row, by default the first, second and so on.
        lines: ?[rows]u32 = null,
        /// Whether the source at `file` parses, if there is one.
        parses: bool = true,
        /// To read the source with.
        io: ?std.Io = null,
        /// Gets the first line that is not settled.
        left_out: ?*u32 = null,
    },
) ![rows]Verdict {
    const a = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const functions = try arena.alloc(cfg_binary.Function, 1 + more.plain);
    functions[0] = .{ .addr = 0, .code = try testCode(arena, words) };
    var all: std.ArrayList(TestCounter) = .empty;
    try all.appendSlice(arena, table);
    for (functions[1..], 0..) |*f, i| {
        const counter: u32 = @intCast(all.items.len);
        f.* = .{
            .addr = words.len * 4 + i * 0x20,
            .code = try testCode(arena, &.{
                0xB000_0008, 0x9100_0108 | (counter << 10), 0x3829_0109, //       entry: its first counter
                0x3400_0088, //                                                 cbz w8, to the ret
                0xB000_0008, 0x9100_0108 | ((counter + 1) << 10), 0x3829_0109, // its second
                0xD65F_03C0, //                                                 ret
            }),
        };
        try all.appendSlice(arena, &.{ .{ .pc = f.addr, .count = 1 }, .{ .pc = f.addr + 0x10, .count = 1 } });
    }
    const image: cfg_binary.Image = .{ .arch = .aarch64, .functions = functions, .counters = .{ .addr = 0x1000, .len = all.items.len } };

    const pcs = try arena.alloc(u64, all.items.len);
    const counts = try arena.alloc(u8, all.items.len);
    const probes = try arena.alloc(flow.Probe, all.items.len);
    for (all.items, pcs, counts, probes) |t, *pc, *count, *pr| {
        pc.* = t.pc;
        count.* = t.count;
        pr.* = .{ .addr = t.pc, .executed = t.count != 0 };
    }
    const blocks = try arena.alloc(ResolvedLocation, all.items.len); // no lines known
    @memset(blocks, .{ .file = "", .line = 0, .column = 0 });
    std.mem.sort(flow.Probe, probes, {}, flow.Probe.lessThan);
    var by_table = try flow.analyze(a, image, probes, .none);
    defer by_table.deinit(a);

    var keys: [rows]AddrKey = undefined;
    for (row_addrs, &keys) |addr, *k| k.* = .{ .obj = 0, .addr = addr };
    var coverable = try a.alloc(ResolvedLocation, rows);
    var row_lines: [rows]u32 = undefined;
    for (&row_lines, 1..) |*line, n| line.* = @intCast(n);
    if (more.lines) |l| row_lines = l;
    for (coverable, columns, row_lines) |*row, column, line| row.* = .{ .file = try a.dupe(u8, file), .line = line, .column = column };
    defer freeLocations(a, coverable);
    var unsettled: std.ArrayList(ResolvedLocation) = .empty;
    defer {
        for (unsettled.items) |loc| a.free(loc.file);
        unsettled.deinit(a);
    }

    var unparsed: std.BufSet = .init(a);
    defer unparsed.deinit();

    // Only inlined calls are looked up in the debug info.
    var elf: debug.ElfFile = undefined;
    elf.dwarf = null;
    if (more.inlined) |call| {
        elf.dwarf = @as(debug.Dwarf, undefined);
        const units = &elf.dwarf.?.compile_units;
        units.* = .empty;
        try units.append(arena, undefined);
        const cu = &units.items(.compile_unit)[0];
        cu.comp_dir = null;
        cu.src_loc_cache = .{
            .line_table = .{},
            .directories = &.{.{ .path = "" }},
            .files = try arena.dupe(@TypeOf(cu.src_loc_cache.?.directories[0]), &.{.{ .path = file }}),
            .version = 5,
        };
        cu.funcs = .empty;
        try cu.funcs.append(arena, undefined);
        cu.funcs.items[0].call_loc = .{ .line = call.line, .column = 9, .file = 0 };
        cu.funcs_by_pc = .empty;
        try cu.funcs_by_pc.append(arena, .{ .low_pc = call.addr, .high_pc = call.addr + 4, .func = @fromBackingInt(0) });
    }
    var info: debug.Info = .{ .impl = .{ .elf = elf }, .coverage = undefined };
    var sources: Sources = .init(a, more.io orelse std.testing.io);
    defer sources.deinit();
    if (file.len == 0) try sources.files.put(sources.arena.allocator(), file, .{ .text = "" });
    const dwarf_obj = if (info.impl.elf.dwarf) |*d| @intFromPtr(d) else 1;
    const lines = try judgeLines(a, &sources, &info, .{
        .image = image,
        .flow_fns = &.{0},
        .spans = &.{ .{ .obj = 0, .addr = 0, .len = words.len * 4, .vaddr = 0 }, .{ .obj = dwarf_obj, .addr = 0, .len = words.len * 4, .vaddr = 0 } },
        .exec_keys = &.{},
        .block_keys = &.{},
        .coverable = coverable,
        .coverable_keys = &keys,
        .block_pcs = pcs,
        .counts = counts,
        .blocks = blocks,
        .slide = 0,
        .stops = .none,
        .unparsed = &unparsed,
    }, by_table, &unsettled);
    coverable = lines.coverable;
    defer freeLocations(a, lines.hits);
    try std.testing.expectEqual(!more.parses, unparsed.contains(file));
    if (more.left_out) |line| line.* = if (unsettled.items.len != 0) unsettled.items[0].line else 0;

    var verdicts: [rows]Verdict = undefined;
    for (&verdicts, row_lines) |*v, line| {
        v.* = for (lines.hits) |loc| {
            if (loc.line == line) break .run;
        } else for (unsettled.items) |loc| {
            if (loc.line == line) break .not_settled;
        } else .missed;
    }
    return verdicts;
}

/// The success path ran and no exit did. The table puts the first exit's
/// counter in the success path, so the code after it looks missed.
const misplaced_exit = struct {
    const words = [_]u32{
        0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
        0x3500_00C8, //                           0x0c cbnz w8, 0x24
        0x3500_0128, //                           0x10 cbnz w8, 0x34
        0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x14 success: counter 1
        0xD65F_03C0, //                           0x20 ret
        0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x24 first exit: counter 2
        0xD65F_03C0, //                           0x30 ret
        0xB000_0008, 0x9100_0D08, 0x3829_0109, // 0x34 second exit: counter 3
        0xD65F_03C0, //                           0x40 ret
    };
    const table = [_]TestCounter{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x14, .count = 1 },
        .{ .pc = 0x1c, .count = 0 },
        .{ .pc = 0x34, .count = 0 },
    };
};

test "a missed line that an increment shows was reached is not settled" {
    const got = try testVerdicts(3, &misplaced_exit.words, &misplaced_exit.table, .{ 0x0c, 0x20, 0x40 }, "", .{ 1, 1, 1 }, .{});
    try std.testing.expectEqual(Verdict.run, got[0]);
    try std.testing.expectEqual(Verdict.not_settled, got[1]);
    try std.testing.expectEqual(Verdict.missed, got[2]);
}

test "a missed line stays not settled in a body with only a skipped operand for a counter" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data =
        \\fn f() void { while (c()) {
        \\    x = a or b;
        \\    g(x);
        \\} }
    });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    // The success path is the body, the second exit the right side of the `or`.
    const got = try testVerdicts(3, &misplaced_exit.words, &misplaced_exit.table, .{ 0x0c, 0x40, 0x20 }, path, .{ 22, 14, 5 }, .{});
    try std.testing.expectEqual(Verdict.run, got[0]);
    try std.testing.expectEqual(Verdict.missed, got[1]);
    try std.testing.expectEqual(Verdict.not_settled, got[2]);
}

test "a missed line that an increment shows was reached stays not settled at the end of a body" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data =
        \\fn f() void { while (c()) {
        \\    g();
        \\    x = 58;
        \\} }
    });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    // Line 3 also has code in the second exit, which the success path does not
    // lead to. Only a line that reads as run is doubted for that.
    const got = try testVerdicts(3, &misplaced_exit.words, &misplaced_exit.table, .{ 0x0c, 0x20, 0x40 }, path, .{ 22, 5, 5 }, .{ .lines = .{ 1, 3, 3 } });
    try std.testing.expectEqual(Verdict.run, got[0]);
    try std.testing.expectEqual(Verdict.not_settled, got[1]);
}

test "a line stays run when the retry loop of another counter carries it" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data =
        \\fn f() void { while (c()) {
        \\    g();
        \\    x = 58;
        \\} }
    });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    const got = try testVerdicts(3, &.{
        0xD503_201F, //                           0x00 entry: nop
        0x3400_0128, //                           0x04 cbz w8, 0x28
        0xD503_201F, 0x1400_0001, //              0x08 never ran: nop, b 0x10
        0xD503_201F, //                           0x10 tries again from here
        0x085F_FD69, 0x6B2A_013F, //              0x14 ldaxrb w9, [x11]; cmp w9, w10, uxtb
        0x3500_0049, 0x35FF_FFA9, 0x34FF_FF69, // 0x1c cbnz 0x24; 0x20 cbnz 0x14; 0x24 cbz 0x10
        0xD503_201F, 0xD65F_03C0, //              0x28 ran: nop, ret
    }, &.{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x08, .count = 0 },
        .{ .pc = 0x28, .count = 1 },
    }, .{ 0x04, 0x2c, 0x10 }, path, .{ 22, 5, 5 }, .{ .lines = .{ 1, 3, 3 } });
    try std.testing.expectEqual(Verdict.run, got[1]);
}

test "a line with `} else x;` is not run when its own counter is zero" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data =
        \\fn f() void { if (c()) {
        \\    g();
        \\} else x = 58; }
    });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    // Line 3 is where the `else` side adds to its counter, and in the code after.
    const got = try testVerdicts(3, &two_arms, &.{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 1 },
        .{ .pc = 0x20, .count = 0 },
        .{ .pc = 0x30, .count = 1 },
    }, .{ 0x0c, 0x20, 0x3c }, path, .{ 19, 8, 3 }, .{ .lines = .{ 1, 3, 3 } });
    try std.testing.expectEqual(Verdict.run, got[0]);
    try std.testing.expectEqual(Verdict.not_settled, got[2]);
}

test "code is not run when its counter was added to elsewhere" {
    // Two paths add to counter 1. The table names the one that did not run.
    const words = [_]u32{
        0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
        0x3400_00A8, //                           0x0c cbz w8, 0x20
        0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x10 one path: counter 1
        0xD65F_03C0, //                           0x1c ret
        0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x20 the other: counter 1
        0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x2c and counter 2
        0xD65F_03C0, //                           0x38 ret
    };
    for ([_]Verdict{ .not_settled, .run }, [_]u64{ 0x10, 0x20 }, [_]u64{ 0x1c, 0x38 }) |want, named, row| {
        const got = try testVerdicts(2, &words, &.{
            .{ .pc = 0x00, .count = 1 },
            .{ .pc = named, .count = 1 },
            .{ .pc = 0x2c, .count = 1 },
        }, .{ 0x0c, row }, "", .{ 1, 1 }, .{});
        try std.testing.expectEqual(Verdict.run, got[0]);
        try std.testing.expectEqual(want, got[1]);
    }
}

test "a line that never ran is not run where a jump table's edge is unknown" {
    // The indirect jump goes to the shared increment at 0x2c with counter 2 in
    // x8. Without that edge the increment looks like counter 1's alone, and
    // counter 2's only one is at 0x34, which never ran.
    const got = try testVerdicts(2, &.{
        0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
        0x3400_00A8, //                           0x0c cbz w8, 0x20
        0x3400_0128, //                           0x10 cbz w8, 0x34
        0xB000_0008, 0x9100_0908, //              0x14 x8 = counter 2
        0xD61F_0160, //                           0x1c br x11
        0xB000_0008, 0x9100_0508, //              0x20 x8 = counter 1
        0x1400_0001, //                           0x28 b 0x2c
        0x3829_0109, 0xD65F_03C0, //              0x2c shared increment, ret
        0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x34 never ran: counter 2
        0xB000_0008, 0x9100_0D08, 0x3829_0109, // 0x40 never ran: counter 3
        0xD65F_03C0, //                           0x4c ret
    }, &.{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x20, .count = 0 },
        .{ .pc = 0x2c, .count = 1 },
        .{ .pc = 0x40, .count = 0 },
    }, .{ 0x0c, 0x34 }, "", .{ 1, 1 }, .{});
    try std.testing.expectEqual(Verdict.run, got[0]);
    try std.testing.expectEqual(Verdict.not_settled, got[1]);
}

/// An `if` with an `else`, and what follows both.
const two_arms = [_]u32{
    0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
    0x3400_00A8, //                           0x0c cbz w8, 0x20
    0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x10 `then`: counter 1
    0x1400_0005, //                           0x1c b 0x30
    0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x20 `else`: counter 2
    0x9400_4000, //                           0x2c a call
    0xB000_0008, 0x9100_0D08, 0x3829_0109, // 0x30 both: counter 3
    0x9400_4000, //                           0x3c a call
    0xD65F_03C0, //                           0x40 ret
};

test "a line of an if body is run only for code that the body's way alone leads to" {
    const source =
        \\fn f(c: bool, r: *u8) void { if (c)
        \\        r.* = 1 else
        \\        r.* = 2;
        \\}
    ;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = source });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    const Case = struct {
        counts: [4]u8 = .{ 1, 1, 0, 1 },
        pcs: [4]u64 = .{ 0x00, 0x10, 0x20, 0x30 },
        /// A counter that nothing adds to, as where a block was folded into the
        /// entry: only optimised code has one.
        optimised: bool = true,
        /// See `testVerdicts`.
        plain: u32 = 0,
        call: ?struct { addr: u64, line: u32 } = null,
        then_row: u64,
        else_row: u64,
        condition: Verdict = .run,
        want: [2]Verdict,
    };
    for ([_]Case{
        .{ .then_row = 0x1c, .else_row = 0x2c, .want = .{ .run, .missed } },
        .{ .counts = .{ 1, 0, 1, 1 }, .then_row = 0x1c, .else_row = 0x2c, .want = .{ .missed, .run } },
        // The row of a body is on the counter of the other arm.
        .{ .counts = .{ 1, 0, 1, 1 }, .then_row = 0x2c, .else_row = 0x2c, .want = .{ .not_settled, .run } },
        // So it is where the body did run. The other arm's code says nothing.
        .{ .then_row = 0x2c, .else_row = 0x2c, .want = .{ .not_settled, .missed } },
        // Nothing ran, the condition neither.
        .{ .counts = .{ 0, 0, 0, 0 }, .then_row = 0x2c, .else_row = 0x2c, .condition = .missed, .want = .{ .missed, .missed } },
        // An inlined call shows its line to have run, unless the other way
        // leads to it too.
        .{ .counts = .{ 1, 0, 1, 1 }, .call = .{ .addr = 0x2c, .line = 3 }, .then_row = 0x1c, .else_row = 0x3c, .want = .{ .missed, .run } },
        .{ .counts = .{ 1, 0, 1, 1 }, .call = .{ .addr = 0x3c, .line = 2 }, .then_row = 0x1c, .else_row = 0x2c, .want = .{ .not_settled, .run } },
        // A rearranged function in a binary that has too few of them to count
        // as optimised.
        .{ .plain = 10, .counts = .{ 1, 0, 1, 1 }, .then_row = 0x2c, .else_row = 0x2c, .want = .{ .not_settled, .run } },
        // Unoptimised code stays where its counters are, so it is not judged.
        .{ .optimised = false, .counts = .{ 1, 0, 1, 1 }, .then_row = 0x2c, .else_row = 0x2c, .want = .{ .run, .run } },
        // Code of both bodies was folded into what follows them.
        .{ .then_row = 0x3c, .else_row = 0x3c, .want = .{ .not_settled, .not_settled } },
        // The table puts counters 1 and 3 on one way and counter 2 on the
        // other, so the order tells no arm.
        .{ .pcs = .{ 0x00, 0x10, 0x20, 0x1c }, .then_row = 0x1c, .else_row = 0x2c, .want = .{ .not_settled, .missed } },
        // It puts none on the way of the `else`.
        .{ .pcs = .{ 0x00, 0x10, 0x1c, 0x30 }, .counts = .{ 1, 1, 1, 1 }, .then_row = 0x1c, .else_row = 0x2c, .want = .{ .not_settled, .not_settled } },
    }, 0..) |case, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const table = [_]TestCounter{
            .{ .pc = case.pcs[0], .count = case.counts[0] },
            .{ .pc = case.pcs[1], .count = case.counts[1] },
            .{ .pc = case.pcs[2], .count = case.counts[2] },
            .{ .pc = case.pcs[3], .count = case.counts[3] },
            .{ .pc = case.pcs[0], .count = case.counts[0] },
        };
        const got = try testVerdicts(3, &two_arms, table[0..if (case.optimised) 5 else 4], .{ 0x0c, case.then_row, case.else_row }, path, .{ 34, 9, 9 }, .{
            .plain = case.plain,
            .inlined = if (case.call) |c| .{ .addr = c.addr, .line = c.line } else null,
        });
        try std.testing.expectEqual(case.condition, got[0]);
        try std.testing.expectEqual(case.want, got[1..3].*);
    }
}

test "a source that does not parse unsettles the lines that only it can show to have run" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const good = "fn f(c: bool) void {\n g(c);\n g(c);\n}\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "good.zig", .data = good });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "broken.zig", .data = good ++ "fn z() void { if (a) fn() }\n" });
    for ([_][]const u8{ "good.zig", "broken.zig" }, [_]bool{ true, false }) |name, parses| {
        errdefer std.debug.print("{s}\n", .{name});
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, name, a);
        defer a.free(path);
        const table = [_]TestCounter{
            .{ .pc = 0x00, .count = 1 },
            .{ .pc = 0x10, .count = 0 },
            .{ .pc = 0x20, .count = 1 },
            .{ .pc = 0x30, .count = 1 },
            .{ .pc = 0x00, .count = 1 },
        };
        const needs_source: Verdict = if (parses) .run else .not_settled;
        // Unoptimised code, where line 2 has a row in the arm that did not run
        // and one after both: the last can be that of shared code.
        try std.testing.expectEqual(
            [_]Verdict{ .run, needs_source, needs_source },
            try testVerdicts(3, &two_arms, table[0..4], .{ 0x0c, 0x1c, 0x3c }, path, .{ 1, 2, 2 }, .{ .lines = .{ 1, 2, 2 }, .parses = parses }),
        );
        // In optimised code any line can be one of an `if` body. A line that
        // did not run stays missed.
        try std.testing.expectEqual(
            [_]Verdict{ needs_source, .missed, needs_source },
            try testVerdicts(3, &two_arms, &table, .{ 0x0c, 0x1c, 0x3c }, path, .{ 1, 2, 2 }, .{ .parses = parses }),
        );
        // So can the line of an inlined call.
        try std.testing.expectEqual(
            [_]Verdict{ needs_source, needs_source, needs_source },
            try testVerdicts(3, &two_arms, &table, .{ 0x0c, 0x2c, 0x3c }, path, .{ 1, 2, 2 }, .{ .parses = parses, .inlined = .{ .addr = 0x3c, .line = 2 } }),
        );
        // The table says line 2 was missed, the increments that one of its
        // rows ran. That is still enough to unsettle it.
        const got = try testVerdicts(3, &misplaced_exit.words, &misplaced_exit.table, .{ 0x0c, 0x20, 0x40 }, path, .{ 1, 2, 2 }, .{ .lines = .{ 1, 2, 2 }, .parses = parses });
        try std.testing.expectEqual(Verdict.not_settled, got[1]);
    }
}

test "a source that cannot be read has no line that reads as run, except a call that inlined code shows" {
    const path = "/nonexistent/a.zig";
    const table = [_]TestCounter{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 0 },
        .{ .pc = 0x20, .count = 1 },
        .{ .pc = 0x30, .count = 1 },
        .{ .pc = 0x00, .count = 1 },
    };
    const rows = .{ 0x0c, 0x1c, 0x3c };
    // Four counters are unoptimised code, five optimised. Lines 1 and 3 ran.
    for ([_][]const TestCounter{ table[0..4], &table }, [_]Verdict{ .run, .not_settled }) |counters, call| {
        try std.testing.expectEqual(
            [_]Verdict{ .not_settled, .missed, .not_settled },
            try testVerdicts(3, &two_arms, counters, rows, path, .{ 1, 2, 2 }, .{}),
        );
        // In optimised code, the call can be in the body of an `if`.
        try std.testing.expectEqual(
            [_]Verdict{ .not_settled, call, .not_settled },
            try testVerdicts(3, &two_arms, counters, rows, path, .{ 1, 2, 2 }, .{ .inlined = .{ .addr = 0x3c, .line = 2 } }),
        );
    }
    // Only the increments show line 2 to have run: not enough to say so, but
    // enough to unsettle it.
    try std.testing.expectEqual(
        [_]Verdict{ .not_settled, .not_settled, .missed },
        try testVerdicts(3, &misplaced_exit.words, &misplaced_exit.table, .{ 0x0c, 0x20, 0x40 }, path, .{ 1, 1, 1 }, .{}),
    );
}

test "a call without a row, in a source that cannot be read, is not settled" {
    const table = [_]TestCounter{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 0 },
        .{ .pc = 0x20, .count = 1 },
        .{ .pc = 0x30, .count = 1 },
        .{ .pc = 0x00, .count = 1 },
    };
    var left_out: u32 = 0;
    _ = try testVerdicts(1, &two_arms, &table, .{0x0c}, "/nonexistent/a.zig", .{1}, .{ .inlined = .{ .addr = 0x3c, .line = 7 }, .left_out = &left_out });
    try std.testing.expectEqual(7, left_out);
}

test "the debug info tells the build root by the sources of the root module" {
    const SrcLocCache = debug.Dwarf.CompileUnit.SrcLocCache;
    const Entry = @typeInfo(@FieldType(SrcLocCache, "files")).pointer.child;
    const dirs = [_]Entry{ .{ .path = "/zig/lib" }, .{ .path = "/p" }, .{ .path = ".zig-cache" }, .{ .path = "/" }, .{ .path = "/p/s" }, .{ .path = "/q" }, .{ .path = "tmp" } };
    const generated: Entry = .{ .path = "o/0fd66142b7b8fdae7aeca103fecaa5b1/gen.zig", .dir_index = 2 };
    for ([_]struct { Entry, []const u8, ?[]const u8 }{
        .{ .{ .path = "src/root.zig", .dir_index = 1 }, "/p/src", "/p" },
        .{ .{ .path = "src/sub/a.zig", .dir_index = 1 }, "/p/src", "/p" },
        // Not in the directory of the root module.
        .{ .{ .path = "lib/other.zig", .dir_index = 1 }, "/p/src", null },
        .{ .{ .path = "srcs/a.zig", .dir_index = 1 }, "/p/src", null },
        .{ .{ .path = "std/std.zig", .dir_index = 0 }, "/p/src", null },
        .{ .{ .path = "c/a.zig", .dir_index = 4 }, "/p/src", null },
        .{ .{ .path = "src/root.zig", .dir_index = 5 }, "/p/src", null },
        .{ .{ .path = "src/root.zig", .dir_index = 9 }, "/p/src", null },
        // The root module is in the cache too.
        .{ .{ .path = "tmp/e48c2232a9e53650/a.zig", .dir_index = 2 }, "/p/.zig-cache/tmp/e48c2232a9e53650", "/p/" },
        .{ .{ .path = "tmp/e48c2232a9e53650/a.zig", .dir_index = 2 }, "/p/.zig-cache/tmp/e48c2232a9e53651", null },
        .{ .{ .path = "tmp/e48c2232a9e53650/a.zig", .dir_index = 2 }, "/p/cache/tmp/e48c2232a9e53650", null },
        .{ .{ .path = "tmp/e48c2232a9e53650/a.zig", .dir_index = 2 }, "/p/x.zig-cache/tmp/e48c2232a9e53650", null },
        .{ .{ .path = "e48c2232a9e53650/a.zig", .dir_index = 6 }, "/p/.zig-cache/tmp/e48c2232a9e53650", null },
        .{ .{ .path = "src/a.zig", .dir_index = 2 }, "/p/.zig-cache/src", null },
        // The root module is in the build root: the path is right as it is.
        .{ .{ .path = "root.zig", .dir_index = 1 }, "/p", null },
    }) |case| {
        var files = [_]Entry{ generated, case[0] };
        const slc: SrcLocCache = .{ .line_table = .{}, .directories = &dirs, .files = &files, .version = 5 };
        const root = buildRoot(case[1], &slc, 0);
        if (case[2]) |want| try std.testing.expectEqualStrings(want, root orelse "") else try std.testing.expectEqual(null, root);
    }
    // An absolute path starts from nowhere.
    var files = [_]Entry{.{ .path = "src/root.zig", .dir_index = 1 }};
    try std.testing.expectEqual(null, buildRoot("/p/src", &.{ .line_table = .{}, .directories = &dirs, .files = &files, .version = 5 }, 0));
}

test "a line is not run for want of the memory to check it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: Sources = .init(arena, std.testing.io);
    const path = "/p/a.zig";
    try sources.files.put(arena, path, .{ .text = "fn f(a: bool) void {\n    if (a) {\n        g();\n    }\n}\n" });
    // The body is never entered.
    const entries = [_]BodyEntry{.{ .file = path, .line = 3, .column = 9, .executed = false }};
    var index: usize = 0;
    while (true) : (index += 1) {
        var failing: @import("../sources.zig").TestAllocator = .{ .gpa = arena, .child = arena, .fail_at = index };
        const hits = try arena.dupe(ResolvedLocation, &.{.{ .file = try arena.dupe(u8, path), .line = 3, .column = 9 }});
        var states = [_]RowState{.hit};
        const kept = dropUnprovenBranches(failing.allocator(), &sources, hits, &.{true}, &.{}, &.{}, &entries, .{ .rows = &.{0}, .doubted = &.{false}, .states = &states });
        if (index < failing.sizes.items.len) {
            try std.testing.expectError(error.OutOfMemory, kept);
        } else {
            try std.testing.expectEqual(0, (try kept).len);
            break;
        }
    }
    try std.testing.expect(index > 5);
}

test "debug info is not missing for want of the memory to load it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const gpa = std.testing.failing_allocator;
    const io = std.testing.io;
    var sources: Sources = .init(arena, io);

    var elf: debug.ElfFile = undefined;
    elf.dwarf = try testFunction(arena, "/p/a.zig");
    var info: debug.Info = .{ .impl = .{ .elf = elf }, .coverage = undefined };
    const dwarf = &info.impl.elf.dwarf.?;
    dwarf.endian = .little;
    dwarf.compile_units_by_pc = .empty;
    dwarf.sections = .initFill(.{ .slice = null });
    // The start of a line table, version 4, up to where memory is needed.
    dwarf.sections.set(.debug_line, .{ .slice = &.{ 64, 0, 0, 0, 4, 0, 32, 0, 0, 0, 1, 1, 1, 0xfb, 14, 1 } });
    const cu = &dwarf.compile_units.items(.compile_unit)[0];
    cu.src_loc_cache = null;
    cu.version = 4;
    cu.address_size = 8;
    cu.comp_dir = "/p";
    cu.stmt_list = 0;
    cu.low_pc = 0x10;
    cu.high_pc = 0x20;
    cu.ranges = null;
    // For the ranges of the units, and then for the line table of one.
    for (0..2) |_| {
        try std.testing.expectError(error.OutOfMemory, locate(gpa, &sources, &info, 0x10));
        if (dwarf.compile_units_by_pc.len == 0) try dwarf.populateRanges(arena);
    }
    if (is_0_17) {
        var files: BodyLines = .empty;
        var unparsed: std.BufSet = .init(arena);
        try std.testing.expectError(error.OutOfMemory, repairDwarf(arena, gpa, &sources, dwarf, &files, &unparsed));
    }

    if (@sizeOf(usize) < 8) return; // no Mach-O there
    var macho: debug.MachOFile = undefined;
    macho.adjacent_dsym = null;
    macho.symbols = &.{.{ .strx = 0, .addr = 0, .ofile = 0 }};
    macho.strings = "\x00";
    macho.ofiles = .empty;
    info.impl = .{ .macho = macho };
    try std.testing.expectError(error.OutOfMemory, translate(&info, gpa, io, 0x10));
}

/// One function of `path`, declared on line 1, whose first row is on line 9.
fn testFunction(arena: std.mem.Allocator, path: []const u8) !debug.Dwarf {
    var dwarf: debug.Dwarf = undefined;
    dwarf.compile_units = .empty;
    try dwarf.compile_units.append(arena, undefined);
    const cu = &dwarf.compile_units.items(.compile_unit)[0];
    cu.comp_dir = null;
    cu.src_loc_cache = .{
        .line_table = .{},
        .directories = &.{.{ .path = "" }},
        .files = try arena.dupe(@TypeOf(cu.src_loc_cache.?.directories[0]), &.{.{ .path = path }}),
        .version = 5,
    };
    try cu.src_loc_cache.?.line_table.put(arena, 0x10, .{ .line = 9, .column = 0, .file = 0 });
    cu.funcs = .empty;
    try cu.funcs.append(arena, undefined);
    if (is_0_17) { // only needed for repairs
        cu.funcs.items[0].decl_line = 1;
        cu.funcs_start = @fromBackingInt(0);
    }
    cu.funcs_by_pc = .empty;
    try cu.funcs_by_pc.append(arena, .{ .low_pc = 0x10, .high_pc = 0x20, .func = @fromBackingInt(0) });
    return dwarf;
}

test "each reader of a source records one that does not parse" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = "fn f(\n) void { if (a) fn() }\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", gpa);
    defer gpa.free(path);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();

    {
        var unparsed: std.BufSet = .init(gpa);
        defer unparsed.deinit();
        var copied: CopiedLines = .{ .sources = &sources, .arena = arena, .unparsed = &unparsed };
        try std.testing.expect(try copied.has(path, 1));
        try std.testing.expect(unparsed.contains(path));
    }

    if (!is_0_17) return; // only its line tables are repaired
    var dwarf = try testFunction(arena, path);
    const cu = &dwarf.compile_units.items(.compile_unit)[0];
    var unparsed: std.BufSet = .init(gpa);
    defer unparsed.deinit();
    var files: BodyLines = .empty;
    try repairDwarf(arena, gpa, &sources, &dwarf, &files, &unparsed);
    try std.testing.expect(unparsed.contains(path));
    try std.testing.expectEqual(1, cu.src_loc_cache.?.line_table.values()[0].line);
}

test "no reader of a source goes on without it when the system is short of something" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = @import("../sources.zig").testIo(error.SystemResources);
    const path = "/p/a.zig";
    const table = [_]TestCounter{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 0 },
        .{ .pc = 0x20, .count = 1 },
        .{ .pc = 0x30, .count = 1 },
    };
    const all_ran = [_]TestCounter{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 1 },
        .{ .pc = 0x20, .count = 1 },
        .{ .pc = 0x30, .count = 1 },
        .{ .pc = 0x00, .count = 1 },
    };
    // Unoptimised code with a line in question, and optimised code without one.
    try std.testing.expectError(error.SystemResources, testVerdicts(3, &two_arms, &table, .{ 0x0c, 0x1c, 0x3c }, path, .{ 1, 2, 2 }, .{ .lines = .{ 1, 2, 2 }, .io = io }));
    try std.testing.expectError(error.SystemResources, testVerdicts(3, &two_arms, &all_ran, .{ 0x0c, 0x1c, 0x3c }, path, .{ 1, 2, 2 }, .{ .io = io }));

    var sources: Sources = .init(arena, io);
    const hits = try arena.dupe(ResolvedLocation, &.{.{ .file = path, .line = 1, .column = 1 }});
    // The entry of a body is in another source than the hit, which was read.
    try sources.files.put(arena, path, .{ .text = "" });
    const entry: BodyEntry = .{ .file = "/p/b.zig", .line = 1, .column = 1, .executed = false };
    var states = [_]RowState{.hit};
    // For the entries of bodies, and for the bodies.
    for ([_][]const BodyEntry{ &.{entry}, &.{} }) |entries| {
        if (entries.len == 0) _ = sources.files.remove(path);
        try std.testing.expectError(error.SystemResources, dropUnprovenBranches(arena, &sources, hits, &.{true}, &.{}, &.{}, entries, .{ .rows = &.{0}, .doubted = &.{false}, .states = &states }));
    }
    try std.testing.expectError(error.SystemResources, dropPastEof(arena, &sources, hits));
    var unparsed: std.BufSet = .init(arena);
    var copied: CopiedLines = .{ .sources = &sources, .arena = arena, .unparsed = &unparsed };
    try std.testing.expectError(error.SystemResources, copied.has(path, 1));
    if (!is_0_17) return;
    var dwarf = try testFunction(arena, path);
    var files: BodyLines = .empty;
    try std.testing.expectError(error.SystemResources, repairDwarf(arena, arena, &sources, &dwarf, &files, &unparsed));
}

test "a function starts on its declaration when its source does not parse" {
    var lines: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer lines.deinit(std.testing.allocator);
    try lines.put(std.testing.allocator, 3, 5);
    try std.testing.expectEqual(5, startLine(lines, 3));
    try std.testing.expectEqual(null, startLine(lines, 4));
    try std.testing.expectEqual(4, startLine(null, 4));
}

test "a condition's branch whose counters are out of order hides the one before it" {
    const source =
        \\fn f(a: bool, b: bool, r: *u8) void { if (a and
        \\        b)
        \\        r.* = 1 else
        \\        r.* = 2;
        \\}
    ;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = source });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    const words = [_]u32{
        0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
        0x3400_0148, //                           0x0c a: cbz w8, 0x34
        0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x10 right side: counter 1
        0x3400_00C8, //                           0x1c b: cbz w8, 0x34
        0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x20 `then`: counter 2
        0xD503_201F, 0x1400_0005, //              0x2c nop, b 0x44
        0xB000_0008, 0x9100_0D08, 0x3829_0109, // 0x34 `else`: counter 3
        0xD503_201F, //                           0x40 nop
        0xB000_0008, 0x9100_1108, 0x3829_0109, // 0x44 both: counter 4
        0xD65F_03C0, //                           0x50 ret
    };
    // The table puts counter 4 on the block of counter 2 in the second case.
    for ([_]u64{ 0x44, 0x20 }, [_]Verdict{ .run, .not_settled }) |last, want| {
        const got = try testVerdicts(4, &words, &.{
            .{ .pc = 0x00, .count = 1 },
            .{ .pc = 0x10, .count = 1 },
            .{ .pc = 0x20, .count = 1 },
            .{ .pc = 0x34, .count = 0 },
            .{ .pc = last, .count = 1 },
            .{ .pc = 0x00, .count = 1 },
        }, .{ 0x0c, 0x1c, 0x2c, 0x40 }, path, .{ 43, 9, 9, 9 }, .{});
        try std.testing.expectEqual(want, got[2]);
        try std.testing.expectEqual(Verdict.missed, got[3]);
    }
}

test "a bounds check in a condition or body does not hide the way to what follows" {
    const source =
        \\fn f(a: bool, x: []u8, i: usize) void { if (a and
        \\        x[0] > 0) {
        \\        x[i] = 1;
        \\        x[0] = 2;
        \\} }
    ;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = source });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", a);
    defer a.free(path);
    // Both stores were made without a branch on `x[0] > 0`, so the bounds
    // check is the last branch of the condition.
    const got = try testVerdicts(4, &.{
        0xB000_0008, 0x9100_0108, 0x3829_0109, // 0x00 entry: adds to counter 0
        0x3400_0188, //                           0x0c a: cbz w8, 0x3c
        0xB000_0008, 0x9100_0508, 0x3829_0109, // 0x10 right side: counter 1
        0x3400_0188, //                           0x1c bounds check: cbz w8, 0x4c
        0xB000_0008, 0x9100_0908, 0x3829_0109, // 0x20 body: counter 2
        0x3400_0108, //                           0x2c bounds check: cbz w8, 0x4c
        0xD503_201F, 0xD503_201F, 0xD65F_03C0, // 0x30 nop, nop, ret
        0xB000_0008, 0x9100_0D08, 0x3829_0109, // 0x3c past the body: counter 3
        0xD65F_03C0, //                           0x48 ret
        0xD420_0020, //                           0x4c brk
    }, &.{
        .{ .pc = 0x00, .count = 1 },
        .{ .pc = 0x10, .count = 1 },
        .{ .pc = 0x20, .count = 1 },
        .{ .pc = 0x3c, .count = 0 },
        .{ .pc = 0x00, .count = 1 },
    }, .{ 0x0c, 0x1c, 0x2c, 0x30 }, path, .{ 45, 9, 9, 9 }, .{});
    try std.testing.expectEqual(@as([4]Verdict, @splat(.run)), got);
}

/// What `dropUnprovenBranches` makes of a row at `line` and `column` of
/// `source` that the control flow says ran, given the counters in `entries`.
fn testRow(source: []const u8, line: u32, column: u32, entries: []const struct { u32, u32, bool }) !Verdict {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.zig", .data = source });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", a);
    defer a.free(path);

    const body_entries = try a.alloc(BodyEntry, entries.len);
    defer a.free(body_entries);
    for (entries, body_entries) |e, *b| b.* = .{ .file = path, .line = e[0], .column = e[1], .executed = e[2] };
    const hits = try a.alloc(ResolvedLocation, 1);
    hits[0] = .{ .file = try a.dupe(u8, path), .line = line, .column = column };
    var states = [_]RowState{.hit};
    var sources: Sources = .init(a, io);
    defer sources.deinit();
    const kept = try dropUnprovenBranches(a, &sources, hits, &.{true}, &.{}, &.{}, body_entries, .{ .rows = &.{0}, .doubted = &.{false}, .states = &states });
    defer freeLocations(a, kept);
    return if (kept.len != 0) .run else if (states[0] == .unknown) .not_settled else .missed;
}

test "what follows a closing brace ran only if its own counter says so" {
    const src =
        \\fn f(a: bool, b: bool) void {
        \\    if (a) {
        \\        g(1);
        \\    } else if (b) return;
        \\}
    ;
    const body = .{ 3, 9, false };
    // The condition, and what it guards.
    try std.testing.expectEqual(.run, try testRow(src, 4, 16, &.{ body, .{ 4, 16, true }, .{ 4, 19, false } }));
    try std.testing.expectEqual(.run, try testRow(src, 4, 19, &.{ body, .{ 4, 16, true }, .{ 4, 19, true } }));
    try std.testing.expectEqual(.missed, try testRow(src, 4, 19, &.{ body, .{ 4, 16, false }, .{ 4, 19, false } }));
    // Nothing on the line runs before the condition.
    try std.testing.expectEqual(.not_settled, try testRow(src, 4, 19, &.{ body, .{ 4, 16, false }, .{ 4, 19, true } }));
    try std.testing.expectEqual(.not_settled, try testRow(src, 4, 19, &.{ body, .{ 4, 16, true } }));
    // The brace itself is part of the body.
    try std.testing.expectEqual(.missed, try testRow(src, 4, 5, &.{ body, .{ 4, 16, true } }));
}

test "the counter of an operand that did not run is not its body's entry" {
    const src =
        \\fn f(n: u32, a: bool, b: bool) void {
        \\    switch (n) {
        \\        0 => {
        \\            g(a or b);
        \\            g(true);
        \\        },
        \\        else => {},
        \\    }
        \\}
    ;
    try std.testing.expectEqual(.not_settled, try testRow(src, 5, 13, &.{.{ 4, 20, false }}));
    try std.testing.expectEqual(.run, try testRow(src, 5, 13, &.{ .{ 4, 20, true }, .{ 4, 15, false } }));
    try std.testing.expectEqual(.missed, try testRow(src, 5, 13, &.{.{ 4, 15, false }}));
}

test "a body in an operand that did not run has its entry there" {
    const src =
        \\fn f(n: u32, a: bool, b: bool) void {
        \\    switch (n) {
        \\        0 => {
        \\            g(a or blk: {
        \\                if (b) {
        \\                    g(b or h(a));
        \\                    g(b);
        \\                }
        \\                break :blk b;
        \\            });
        \\            g(false);
        \\        },
        \\        else => {},
        \\    }
        \\}
    ;
    const skipped = .{ 6, 21, false };
    try std.testing.expectEqual(.not_settled, try testRow(src, 11, 13, &.{ .{ 4, 20, false }, skipped }));
    try std.testing.expectEqual(.missed, try testRow(src, 7, 21, &.{ .{ 4, 20, false }, skipped }));
    // The right side of the `or` inside is not the entry of that body either.
    try std.testing.expectEqual(.not_settled, try testRow(src, 7, 21, &.{ .{ 4, 20, false }, .{ 6, 28, false } }));
    // A body that starts on the line of the operator is in the operand too.
    const one_line =
        \\fn f(a: bool, b: bool) void {
        \\    if (b) {
        \\        g(a or blk: { if (b) {
        \\            g(true);
        \\            g(b);
        \\        } break :blk b; });
        \\    }
        \\}
    ;
    try std.testing.expectEqual(.missed, try testRow(one_line, 5, 13, &.{ .{ 3, 16, false }, .{ 4, 13, false } }));
}

test "a loop body with only skipped operands for counters is not settled" {
    // The counters of two loops that never ran.
    inline for (.{ "a or (S{ .a = b, .b = a }).get(b) or ask(b)", "(S{ .a = a, .b = b }).a or ask(b) or ask(a)" }) |first| {
        const src = "fn f(n: u64, a: bool, b: bool) void {\n    for (0..n) |j| {\n        const v = " ++ first ++
            ";\n        g(v);\n        g(j);\n    }\n    if (n == 3) {\n        g(a);\n    }\n}\n";
        for ([_]u32{ 3, 4, 5 }) |line| {
            try std.testing.expectEqual(.not_settled, try testRow(src, line, 9, &.{ .{ 3, 49, false }, .{ 3, 59, false }, .{ 7, 9, true }, .{ 8, 11, false } }));
        }
    }
}

test "countLines counts a final line without a newline" {
    try std.testing.expectEqual(@as(u32, 0), countLines(""));
    try std.testing.expectEqual(@as(u32, 1), countLines("a"));
    try std.testing.expectEqual(@as(u32, 1), countLines("a\n"));
    try std.testing.expectEqual(@as(u32, 2), countLines("a\nb"));
    try std.testing.expectEqual(@as(u32, 3), countLines("a\n\nb\n"));
}

test "dropPastEof drops rows past the end of the file and keeps the rest" {
    const a = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A three-line file, like test/sample's root.zig being given line 58.
    try tmp.dir.writeFile(io, .{ .sub_path = "short.zig", .data = "const a = 1;\nconst b = 2;\nconst c = 3;\n" });
    const dir_path = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(dir_path);
    const file = try std.fs.path.join(a, &.{ dir_path, "short.zig" });
    defer a.free(file);

    const locs = try a.alloc(ResolvedLocation, 5);
    locs[0] = .{ .file = try a.dupe(u8, file), .line = 1, .column = 1 };
    locs[1] = .{ .file = try a.dupe(u8, file), .line = 58, .column = 5 }; // past EOF
    locs[2] = .{ .file = try a.dupe(u8, file), .line = 3, .column = 1 };
    locs[3] = .{ .file = try a.dupe(u8, file), .line = 4, .column = 1 }; // past EOF
    // An unreadable file keeps its rows: there is nothing to check against.
    locs[4] = .{ .file = try a.dupe(u8, "/nonexistent/zcov/x.zig"), .line = 999, .column = 1 };

    var sources: Sources = .init(a, io);
    defer sources.deinit();
    const kept = try dropPastEof(a, &sources, locs);
    defer freeLocations(a, kept);

    try std.testing.expectEqual(@as(usize, 3), kept.len);
    try std.testing.expectEqual(@as(u32, 1), kept[0].line);
    try std.testing.expectEqual(@as(u32, 3), kept[1].line);
    try std.testing.expectEqual(@as(u32, 999), kept[2].line);
}
