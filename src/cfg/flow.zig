//! Works out which machine code ran, from the coverage counters plus the
//! program's control flow.
//!
//! The compiler only places counters where fuzzing benefits, so most code has
//! no counter of its own. Address order is a poor guide to what ran: Zig lays
//! out a `try`'s error stub (with a counter) ahead of the success path (without
//! one), so "the last counter before this address" pins the success path to the
//! stub that never ran. Instead this decodes each instrumented function into
//! basic blocks and propagates what the counters prove:
//!
//!  - a block that ran implies its dominators and post-dominators ran;
//!  - a block that never ran implies every block it dominates never ran;
//!  - when a block ran and all but one of its successors never did, that one
//!    ran (and the same backwards through predecessors);
//!  - a block whose predecessors all never ran never ran, and so did one whose
//!    successors all never ran.
//!
//! A block that ends in a trap or in a call to a function that never returns
//! (a panic) is presumed not to have run: had it run, the process would have
//! died before writing its counters. Whatever the rules cannot settle stays
//! `unknown`, and the caller reports those lines as neither hit nor missed.
//!
//! One more fact survives that a per-block status cannot hold: when a block
//! ran and did not leave the function, at least one of its successors ran.
//! Optimised builds copy a function's first statements into both arms of the
//! fuzzer's stack-depth check, so neither copy is settled on its own, yet a
//! line present in every arm certainly ran. `Result.choices` records those
//! sets for the caller, which works in lines.

const std = @import("std");
const Insn = @import("insn.zig").Insn;
const binary = @import("binary.zig");
const counters = @import("counters.zig");
const aarch64 = @import("aarch64.zig");
const x86_64 = @import("x86_64.zig");

pub const Status = enum(u2) { unknown, executed, not_executed };

/// A counter's block address (as linked) and whether its counter is non-zero.
pub const Probe = struct {
    addr: u64,
    executed: bool,
    /// Address of the counter itself. The status then goes to the code that
    /// adds to it, wherever `addr` points; null takes `addr` on trust.
    counter: ?u64 = null,

    pub fn lessThan(_: void, a: Probe, b: Probe) bool {
        return a.addr < b.addr;
    }
};

/// A basic block's address range and what is known about it.
pub const Region = struct {
    start: u64,
    end: u64,
    status: Status,
    /// For a block that starts with a counter, other than a function's entry:
    /// the address just past the counter increment, else `start`. Zig emits the
    /// increment before the block's first statement, so the line it carries is
    /// whatever was generated last, often a line from a different branch.
    counter_end: u64,
    /// The region that immediately dominates this one: null for a function's
    /// entry and for code the entry does not reach.
    idom: ?u32 = null,
    /// Index of the function's first region, which is its entry.
    function: u32 = 0,
    /// The regions control can go to from here (see `Result.nextOf`).
    next: Slice = .{},
    /// Holds nothing but the rest of the increment that a block before it starts
    /// with, as where adding to a byte takes a loop.
    counting: bool = false,
    /// Lowest and highest address of the counters whose block the compiler's
    /// table puts here. Only where the probes name their counters.
    counters: ?[2]u64 = null,
    /// For a function's first region: whether some counter of the function does
    /// not belong to one block of its own, the one the compiler's table names,
    /// so that blocks were copied, folded or dropped. Unoptimised code does
    /// none of that. Only where the probes name their counters.
    rearranged: bool = false,
    /// For a function's first region: whether some increment does not show
    /// which counter it adds to, as in unoptimised code without atomic adds.
    unread: bool = false,
};

/// By which way control last left a branch, such as that of an `if`, on every
/// path to a region. `unknown` when that differs between paths, when one has
/// no such branch, or when the branch does not tell.
pub const Way = enum {
    unreached,
    then,
    otherwise,
    unknown,

    /// For a region that paths of both `a` and `b` lead to.
    fn join(a: Way, b: Way) Way {
        if (a == b or b == .unreached) return a;
        return if (a == .unreached) b else .unknown;
    }
};

const Slice = struct { first: u32 = 0, len: u32 = 0 };

/// A set of regions, all `unknown`, at least one of which ran: the live
/// successors of a block that ran. Indexes `Result.choice_regions`.
pub const Choice = struct { first: u32, len: u32 };

pub const Result = struct {
    /// Sorted by address. Only functions that were analysed have regions.
    regions: []Region,
    choices: []Choice = &.{},
    /// Region indices, grouped by `choices`.
    choice_regions: []u32 = &.{},
    /// Region indices, grouped by `Region.next`.
    next_regions: []u32 = &.{},
    /// Some function's counters were followed to their increments, so that
    /// this differs from an analysis of the table's addresses alone.
    followed: bool = false,
    /// Whether an optimiser went over the code: more than one in ten of the
    /// functions with several counters are `rearranged`. Nothing in the binary
    /// says so. The share is measured: 0 to 0.4% in Debug builds, 57 to 91% in
    /// ReleaseSafe and ReleaseFast. The mode of the root module decides for all
    /// modules. An optimised binary below the limit counts as unoptimised, and
    /// then the lines of `if` bodies are judged only in `rearranged` functions.
    optimised: bool = false,

    pub fn deinit(self: *Result, gpa: std.mem.Allocator) void {
        gpa.free(self.regions);
        gpa.free(self.choices);
        gpa.free(self.choice_regions);
        gpa.free(self.next_regions);
        self.* = undefined;
    }

    /// The regions control can go to from region `r`.
    pub fn nextOf(self: Result, r: u32) []const u32 {
        const n = self.regions[r].next;
        return self.next_regions[n.first..][0..n.len];
    }

    /// For each region of `function`, the way control last left one of the
    /// branches in `left` before it got there. `left` has, for each region,
    /// what each of its two ways stands for, or null for one that is no such
    /// branch.
    pub fn lastWays(self: Result, arena: std.mem.Allocator, function: u32, left: []const ?[2]Way) std.mem.Allocator.Error![]Way {
        const ways = try arena.alloc(Way, left.len);
        @memset(ways, .unreached);
        ways[0] = .unknown;
        var todo: std.ArrayList(u32) = .empty;
        defer todo.deinit(arena);
        try todo.append(arena, 0);
        // A region is looked at again only when its way changes, at most twice.
        while (todo.pop()) |r| for (self.nextOf(function + r), 0..) |next, i| {
            const to = &ways[next - function];
            const way = to.join(if (left[r]) |l| l[@min(i, 1)] else ways[r]);
            if (way == to.*) continue;
            to.* = way;
            try todo.append(arena, next - function);
        };
        return ways;
    }

    /// The number of regions of the function whose first region is `function`.
    pub fn regionCount(self: Result, function: u32) usize {
        var end = function + 1;
        while (end < self.regions.len and self.regions[end].function == function) end += 1;
        return end - function;
    }

    /// Whether every path from its function's entry to region `b` passes
    /// through region `a`.
    pub fn dominates(self: Result, a: u32, b: u32) bool {
        var r = b;
        while (r != a) r = self.regions[r].idom orelse return false;
        return true;
    }

    /// Whether control can get to region `r` from its function's entry.
    pub fn reachable(self: Result, r: u32) bool {
        return self.regions[r].function == r or self.regions[r].idom != null;
    }

    /// The regions of choice `i`.
    pub fn choiceRegions(self: Result, i: usize) []const u32 {
        const c = self.choices[i];
        return self.choice_regions[c.first..][0..c.len];
    }

    /// What is known about the instruction at `addr`, or null when `addr` is
    /// outside every analysed function.
    pub fn statusAt(self: Result, addr: u64) ?Status {
        const i = self.regionAt(addr) orelse return null;
        return self.regions[i].status;
    }

    /// Index of the region holding `addr`, if any.
    pub fn regionAt(self: Result, addr: u64) ?usize {
        const idx = std.sort.upperBound(Region, self.regions, addr, struct {
            fn order(ctx: u64, r: Region) std.math.Order {
                return std.math.order(ctx, r.start);
            }
        }.order);
        if (idx == 0) return null;
        return if (addr < self.regions[idx - 1].end) idx - 1 else null;
    }
};

/// Where calls stopped for good: the addresses at which the functions that had
/// not returned would have gone on when the counters were read. That a path
/// leads somewhere shows nothing for a call that stopped on it.
pub const Stops = struct {
    /// Sorted. Null when not known: any function may have stopped, in any call
    /// and block.
    at: ?[]const u64 = &.{},
    /// Code in which any call may have stopped, as address ranges: the other
    /// inlined copies of a function that has a call which did. Counters are
    /// placed before inlining, so all copies add to the same ones.
    within: []const [2]u64 = &.{},
    /// The counters in the order of the binary's table, for the functions that
    /// none of the probes are in.
    counts: []const u8 = &.{},

    pub const none: Stops = .{};

    /// Those that concern `f`. An address just past the end is that of a last
    /// call.
    fn in(self: Stops, f: binary.Function) Stops {
        var out = self;
        const all = self.at orelse return out;
        // At the entry nothing of `f` has run.
        const first = std.sort.upperBound(u64, all, f.addr, orderU64);
        const end = std.sort.upperBound(u64, all, f.addr + f.code.len, orderU64);
        out.at = all[first..end];
        return out;
    }

    fn overlaps(self: Stops, start: u64, end: u64) bool {
        if (self.at == null) return true;
        for (self.within) |r| if (r[0] < end and start < r[1]) return true;
        return false;
    }

    /// Whether `in(f)`, which `self` is, changes anything in `f`.
    fn any(self: Stops, f: binary.Function) bool {
        return self.overlaps(f.addr, f.addr + f.code.len) or self.at.?.len != 0;
    }
};

fn orderU64(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

/// Analyse every function in `image` that contains at least one probe.
/// `probes` must be sorted by address.
pub fn analyze(gpa: std.mem.Allocator, image: binary.Image, probes: []const Probe, stops: Stops) std.mem.Allocator.Error!Result {
    const fns = image.functions;
    const returns = try findReturningFunctions(gpa, image);
    defer gpa.free(returns);

    var regions: std.ArrayList(Region) = .empty;
    errdefer regions.deinit(gpa);
    var choices: std.ArrayList(Choice) = .empty;
    errdefer choices.deinit(gpa);
    var choice_regions: std.ArrayList(u32) = .empty;
    errdefer choice_regions.deinit(gpa);
    var next_regions: std.ArrayList(u32) = .empty;
    errdefer next_regions.deinit(gpa);

    // The counters of each function's entry and of blocks that are gone, sorted.
    var entries: std.ArrayList(u64) = .empty;
    defer entries.deinit(gpa);
    var gone: std.ArrayList(u64) = .empty;
    defer gone.deinit(gpa);
    for (probes) |pr| {
        const counter = pr.counter orelse break;
        const f = binary.find(fns, pr.addr) orelse {
            try gone.append(gpa, counter);
            continue;
        };
        if (fns[f].addr == pr.addr) try entries.append(gpa, counter);
    }
    std.mem.sort(u64, entries.items, {}, std.sort.asc(u64));
    std.mem.sort(u64, gone.items, {}, std.sort.asc(u64));

    var followed = false;
    // Functions with several counters, and those of them that are rearranged.
    var several: usize = 0;
    var several_rearranged: usize = 0;

    // Graph scratch space, reused from one function to the next.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var p: usize = 0;
    for (fns, 0..) |f, fi| {
        while (p < probes.len and probes[p].addr < f.addr) p += 1;
        var q = p;
        while (q < probes.len and probes[q].addr - f.addr < f.code.len) q += 1;
        const here = stops.in(f);
        // Without a probe there is nothing to go on, except where a call
        // stopped: a function that is not instrumented can have had an
        // instrumented one inlined into it, increments and all.
        const table: ?binary.Image.Counters = if (q != p) null else c: {
            const c = image.counters orelse continue;
            break :c if (c.len == stops.counts.len and c.len <= std.math.maxInt(u64) - c.addr) c else continue;
        };
        if (q == p and !here.any(f)) continue;
        _ = arena_state.reset(.retain_capacity);
        var cfg = Cfg.build(arena, image.arch, fns, returns, fi, probes[p..q], here) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Undecodable => continue,
        };
        if (table) |c| {
            if (!try cfg.seedIncrements(c.addr, stops.counts)) continue;
        }
        const idom = try cfg.solve(arena, probes[p..q]);
        const base: u32 = @intCast(regions.items.len);
        followed = followed or cfg.followed;
        // A function's counters follow that of its entry, up to the next one's.
        const rearranged = cfg.rearranged or lost: {
            if (q == p) break :lost false;
            const entry = (cfg.blocks.items[0].counters orelse break :lost false)[0];
            const i = std.sort.upperBound(u64, gone.items, entry, orderU64);
            const next = std.sort.upperBound(u64, entries.items, entry, orderU64);
            break :lost i < gone.items.len and (next == entries.items.len or gone.items[i] < entries.items[next]);
        };
        if (q - p > 1) {
            several += 1;
            if (rearranged) several_rearranged += 1;
        }
        for (cfg.blocks.items, cfg.status.items, cfg.succs.items, idom, 0..) |b, s, succs, d, i| {
            const next: Slice = .{ .first = @intCast(next_regions.items.len), .len = @intCast(succs.items.len) };
            for (succs.items) |t| try next_regions.append(gpa, base + t);
            try regions.append(gpa, .{
                .start = b.start,
                .end = b.end,
                .status = s,
                .counter_end = b.counter_end,
                .counting = b.counting,
                .idom = if (d == none or d == i) null else base + d,
                .function = base,
                .next = next,
                .counters = b.counters,
                .rearranged = rearranged and i == 0,
                .unread = cfg.unread and i == 0,
            });
        }
        try cfg.collectChoices(gpa, base, &choices, &choice_regions);
        p = q;
    }
    const owned_regions = try regions.toOwnedSlice(gpa);
    errdefer gpa.free(owned_regions);
    const owned_choices = try choices.toOwnedSlice(gpa);
    errdefer gpa.free(owned_choices);
    const owned_choice_regions = try choice_regions.toOwnedSlice(gpa);
    errdefer gpa.free(owned_choice_regions);
    return .{
        .followed = followed,
        .optimised = several_rearranged * 10 > several,
        .regions = owned_regions,
        .choices = owned_choices,
        .choice_regions = owned_choice_regions,
        .next_regions = try next_regions.toOwnedSlice(gpa),
    };
}

/// Addresses, sorted, of the calls that ran in the functions at `functions`
/// (indices into `image.functions`, ascending).
///
/// A call is evidence of the source it came from in a way other instructions
/// are not: the optimiser rarely moves one out of its branch, whereas it readily
/// runs a comparison or a load whether or not the source asked for it. Calls it
/// inserts itself say nothing and are left out. Caller owns the result.
pub fn runCalls(
    gpa: std.mem.Allocator,
    image: binary.Image,
    result: Result,
    functions: []const u32,
) std.mem.Allocator.Error![]u64 {
    var calls: std.ArrayList(u64) = .empty;
    errdefer calls.deinit(gpa);
    for (functions) |fi| {
        const f = image.functions[fi];
        var walker: Walker = .{ .arch = image.arch, .f = f };
        while (true) {
            const insn = (walker.next() catch break) orelse break;
            const code = f.code[walker.off - insn.len ..];
            const direct = switch (insn.kind) {
                .call => true,
                // A tail call. A branch inside the function is not a call.
                .jump => insn.target -% f.addr >= f.code.len,
                else => false,
            };
            const indirect = insn.kind == .normal and isIndirectCall(image.arch, code[0..insn.len]);
            if (!direct and !indirect) continue;
            if (direct) if (binary.find(image.functions, insn.target)) |to| {
                // Coverage callbacks and the pieces `ReleaseSmall` outlines.
                const name = image.functions[to].name;
                if (std.mem.indexOf(u8, name, "__sanitizer_cov") != null or
                    std.mem.indexOf(u8, name, "OUTLINED_FUNCTION") != null) continue;
            };
            const region = result.regions[result.regionAt(walker.pc) orelse continue];
            if (region.status == .executed and walker.pc >= region.counter_end) try calls.append(gpa, walker.pc);
        }
    }
    return calls.toOwnedSlice(gpa);
}

/// Walks a function's instructions in address order, skipping recorded data.
/// Undecodable bytes after a return, jump or trap can mark the end of the code.
pub const Walker = struct {
    arch: binary.Arch,
    f: binary.Function,
    off: usize = 0,
    data_index: usize = 0,
    /// Address of the instruction `next` returned last.
    pc: u64 = 0,
    falls_through: bool = true,

    pub fn next(w: *Walker) error{Undecodable}!?Insn {
        var limit = w.f.code.len;
        while (w.data_index < w.f.data.len) : (w.data_index += 1) {
            const range = w.f.data[w.data_index];
            if (w.f.file_offset + w.off < range.start) {
                limit = @min(limit, range.start - w.f.file_offset);
                break;
            }
            w.off = range.end - w.f.file_offset;
            w.falls_through = true;
        }
        if (w.off >= w.f.code.len) return null;
        const insn = decodeAt(w.arch, w.f.code[w.off..limit], w.f.addr + w.off);
        if (insn.kind == .invalid) {
            if (w.falls_through or w.off == 0 or limit < w.f.code.len) return error.Undecodable;
            w.off = w.f.code.len;
            return null;
        }
        w.pc = w.f.addr + w.off;
        w.off += insn.len;
        w.falls_through = switch (insn.kind) {
            .jump, .ret, .indirect_jump, .trap => false,
            else => true,
        };
        return insn;
    }
};

fn isIndirectCall(arch: binary.Arch, code: []const u8) bool {
    return switch (arch) {
        .aarch64 => aarch64.isIndirectCall(std.mem.readInt(u32, code[0..4], .little)),
        .x86_64 => x86_64.isIndirectCall(code),
    };
}

fn isCounterIncrement(arch: binary.Arch, code: []const u8) bool {
    return switch (arch) {
        .aarch64 => code.len >= 4 and aarch64.isByteAtomicAdd(std.mem.readInt(u32, code[0..4], .little)),
        .x86_64 => x86_64.isByteAtomicAdd(code),
    };
}

fn decodeAt(arch: binary.Arch, code: []const u8, pc: u64) Insn {
    return switch (arch) {
        .aarch64 => if (code.len < 4) .invalid else aarch64.decode(std.mem.readInt(u32, code[0..4], .little), pc),
        .x86_64 => x86_64.decode(code, pc),
    };
}

/// Per function: whether it can return to its caller. A function that never
/// executes a return (or a tail call into one that does) is a panic handler or
/// similar, and a call to it ends the caller's path. Undecodable functions are
/// assumed to return.
fn findReturningFunctions(gpa: std.mem.Allocator, image: binary.Image) std.mem.Allocator.Error![]bool {
    const fns = image.functions;
    const returns = try gpa.alloc(bool, fns.len);
    errdefer gpa.free(returns);

    // Tail calls into other functions: (caller, callee) pairs.
    const Tail = struct { from: u32, to: u32 };
    var tails: std.ArrayList(Tail) = .empty;
    defer tails.deinit(gpa);

    for (fns, 0..) |f, fi| {
        returns[fi] = false;
        var walker: Walker = .{ .arch = image.arch, .f = f };
        while (true) {
            const insn = (walker.next() catch {
                returns[fi] = true;
                break;
            }) orelse break;
            switch (insn.kind) {
                .ret, .indirect_jump => returns[fi] = true,
                .jump, .cond_jump => if (insn.target -% f.addr >= f.code.len) {
                    if (binary.find(fns, insn.target)) |to| {
                        if (fns[to].addr == insn.target) {
                            try tails.append(gpa, .{ .from = @intCast(fi), .to = @intCast(to) });
                        } else returns[fi] = true;
                    } else returns[fi] = true;
                },
                else => {},
            }
            if (returns[fi]) break;
        }
    }

    var changed = true;
    while (changed) {
        changed = false;
        for (tails.items) |t| {
            if (!returns[t.from] and returns[t.to]) {
                returns[t.from] = true;
                changed = true;
            }
        }
    }
    return returns;
}

const none = std.math.maxInt(u32);

/// Per-block working space for applying counters.
const Scratch = struct {
    adds: []bool,
    seen: []bool,
    todo: []u32,

    fn deinit(self: Scratch, gpa: std.mem.Allocator) void {
        gpa.free(self.todo);
        gpa.free(self.seen);
        gpa.free(self.adds);
    }
};

const Block = struct {
    start: u64,
    end: u64,
    counter_end: u64,
    /// See `Region`.
    counting: bool = false,
    /// Ends in a trap or a call that never returns.
    dead_end: bool = false,
    /// A call of the function may have ended here for good.
    stops: bool = false,
    /// Leaves the function: returns, tail calls or jumps indirectly.
    exits: bool = false,
    /// Ends in an indirect jump.
    indirect: bool = false,
    /// Could be reached through a jump table, so its predecessors are unknown.
    maybe_indirect: bool = false,
    /// See `Region`.
    counters: ?[2]u64 = null,
    /// A probe's address is its start.
    probed: bool = false,
    /// The block `markCounting` came here from, 0 for none: it is not used for
    /// the entry.
    walked_from: u32 = 0,

    /// Whether a path can end here.
    fn ends(b: Block) bool {
        return b.exits or b.stops;
    }
};

const Cfg = struct {
    blocks: std.ArrayList(Block) = .empty,
    succs: std.ArrayList(std.ArrayList(u32)) = .empty,
    preds: std.ArrayList(std.ArrayList(u32)) = .empty,
    status: std.ArrayList(Status) = .empty,
    increments: []const counters.Increment = &.{},
    /// The same, also when the table is followed instead.
    increments_found: []const counters.Increment = &.{},
    unread: bool = false,
    /// Counters are applied to the code that increments them, and not to the
    /// address the table names.
    followed: bool = false,
    /// See `Region`, but for blocks that are gone.
    rearranged: bool = false,
    /// The block at each probe's address.
    probe_blocks: []u32 = &.{},
    /// Of each block, the address past its first counter increment, if it has one.
    incremented: []?u64 = &.{},

    fn deinit(self: *Cfg, gpa: std.mem.Allocator) void {
        for (self.succs.items) |*l| l.deinit(gpa);
        for (self.preds.items) |*l| l.deinit(gpa);
        self.succs.deinit(gpa);
        self.preds.deinit(gpa);
        self.blocks.deinit(gpa);
        self.status.deinit(gpa);
    }

    fn build(
        gpa: std.mem.Allocator,
        arch: binary.Arch,
        fns: []const binary.Function,
        returns: []const bool,
        fi: usize,
        probes: []const Probe,
        stops: Stops,
    ) (error{Undecodable} || std.mem.Allocator.Error)!Cfg {
        const f = fns[fi];
        const end = f.addr + f.code.len;

        // Decode the whole function.
        var addrs: std.ArrayList(u64) = .empty;
        defer addrs.deinit(gpa);
        var insns: std.ArrayList(Insn) = .empty;
        defer insns.deinit(gpa);
        var walker: Walker = .{ .arch = arch, .f = f };
        while (try walker.next()) |insn| {
            try addrs.append(gpa, walker.pc);
            try insns.append(gpa, insn);
        }
        const n = insns.items.len;
        if (n == 0) return error.Undecodable;

        const noReturnCall = struct {
            fn check(all: []const binary.Function, ret: []const bool, target: u64) bool {
                const callee = binary.find(all, target) orelse return false;
                return all[callee].addr == target and !ret[callee];
            }
        }.check;

        // Block leaders.
        const leader = try gpa.alloc(bool, n);
        defer gpa.free(leader);
        @memset(leader, false);
        leader[0] = true;
        for (insns.items, 0..) |insn, i| {
            const ends_block = switch (insn.kind) {
                .jump, .cond_jump => blk: {
                    if (insn.target >= f.addr and insn.target < end) {
                        leader[indexOf(addrs.items, insn.target) orelse return error.Undecodable] = true;
                    }
                    break :blk true;
                },
                .ret, .indirect_jump, .trap => true,
                .call => noReturnCall(fns, returns, insn.target),
                .normal, .invalid => false,
            };
            if (i + 1 < n and (ends_block or addrs.items[i] + insn.len != addrs.items[i + 1])) leader[i + 1] = true;
        }
        for (probes) |pr| leader[indexOf(addrs.items, pr.addr) orelse return error.Undecodable] = true;
        for (f.address_taken) |a| if (indexOf(addrs.items, a)) |i| {
            leader[i] = true;
        };
        var stopped: std.ArrayList(u64) = .empty;
        defer stopped.deinit(gpa);
        for (stops.at orelse &.{}) |a| {
            const i = std.sort.lowerBound(u64, addrs.items, a, orderU64);
            // No call comes before: data in code can be ahead of the first.
            if (i == 0) continue;
            // The error return trace, which is on the stack too, holds where
            // each error went on from this.
            const before = insns.items[i - 1];
            // The next function's entry, from a pointer to it: only a call
            // that never returns goes on there.
            if (a == end and before.kind != .call) continue;
            if (before.kind == .call) if (binary.find(fns, before.target)) |to| {
                if (std.mem.eql(u8, fns[to].name, "lang.returnError")) continue;
            };
            if (i < n and addrs.items[i] == a) leader[i] = true;
            try stopped.append(gpa, a);
        }
        for (insns.items[0 .. n - 1], leader[1..], 0..) |insn, *l, i| {
            const at: usize = @intCast(addrs.items[i] - f.addr);
            const call = insn.kind == .call or isIndirectCall(arch, f.code[at..][0..insn.len]);
            if (call and stops.overlaps(addrs.items[i], addrs.items[i] + insn.len)) l.* = true;
        }

        var self: Cfg = .{};
        errdefer self.deinit(gpa);

        // Blocks, and the block each instruction belongs to.
        const block_of = try gpa.alloc(u32, n);
        defer gpa.free(block_of);
        for (0..n) |i| {
            if (leader[i]) {
                try self.blocks.append(gpa, .{ .start = addrs.items[i], .end = addrs.items[i], .counter_end = addrs.items[i] });
            }
            const b = &self.blocks.items[self.blocks.items.len - 1];
            b.end = addrs.items[i] + insns.items[i].len;
            block_of[i] = @intCast(self.blocks.items.len - 1);
        }
        const nb = self.blocks.items.len;
        try self.succs.appendNTimes(gpa, .empty, nb);
        try self.preds.appendNTimes(gpa, .empty, nb);
        try self.status.appendNTimes(gpa, .unknown, nb);

        // Edges, from each block's last instruction.
        var has_indirect = false;
        for (0..n) |i| {
            if (i + 1 < n and !leader[i + 1]) continue;
            const b: u32 = block_of[i];
            const blk = &self.blocks.items[b];
            const insn = insns.items[i];
            const next: ?u32 = if (i + 1 < n and blk.end == addrs.items[i + 1]) block_of[i + 1] else null;
            switch (insn.kind) {
                .jump, .cond_jump => {
                    if (insn.target >= f.addr and insn.target < end) {
                        try self.edge(gpa, b, block_of[indexOf(addrs.items, insn.target).?]);
                    } else if (!noReturnCall(fns, returns, insn.target)) {
                        blk.exits = true; // tail call
                    }
                    if (insn.kind == .cond_jump) {
                        if (next) |nx| try self.edge(gpa, b, nx) else blk.exits = true;
                    }
                },
                .ret => blk.exits = true,
                .indirect_jump => {
                    blk.exits = true;
                    blk.indirect = true;
                    has_indirect = true;
                },
                .trap => blk.dead_end = true,
                .call => if (noReturnCall(fns, returns, insn.target)) {
                    blk.dead_end = true;
                } else if (next) |nx| try self.edge(gpa, b, nx) else {
                    blk.exits = true;
                },
                .normal, .invalid => if (next) |nx| try self.edge(gpa, b, nx) else {
                    blk.exits = true;
                },
            }
        }

        // Jump tables are not decoded. A block whose address the data holds,
        // or that nothing jumps to, could be one of their targets, so give it
        // every indirect jump as a predecessor. A branch to a block does not
        // rule that out: `continue :sw` branches to a prong the switch also
        // reaches through its table.
        if (has_indirect) {
            for (1..nb) |t| {
                const taken = indexOf(f.address_taken, self.blocks.items[t].start) != null;
                if (!taken and self.preds.items[t].items.len != 0) continue;
                self.blocks.items[t].maybe_indirect = true;
                for (0..nb) |s| {
                    if (self.blocks.items[s].indirect) try self.edge(gpa, @intCast(s), @intCast(t));
                }
            }
        }

        // A call that stopped got no further than the block before the address.
        // A signal can also stop it right after a jump there.
        for (stopped.items) |a| {
            const i = std.sort.lowerBound(u64, addrs.items, a, orderU64);
            if (i < n and addrs.items[i] == a) for (self.preds.items[block_of[i]].items) |p| {
                self.blocks.items[p].stops = true;
            };
            const before = &self.blocks.items[block_of[i - 1]];
            if (before.end == a) before.stops = true;
        }
        for (self.blocks.items) |*b| {
            if (stops.overlaps(b.start, b.end)) b.stops = true;
        }

        const unknown_entry = try gpa.alloc(bool, nb);
        defer gpa.free(unknown_entry);
        for (self.blocks.items, unknown_entry) |b, *u| u.* = b.maybe_indirect;
        // Allocated from `gpa`, which the caller resets for each function.
        if (probes.len == 0 or probes[0].counter != null) {
            self.increments = try counters.find(gpa, arch, f, addrs.items, insns.items, block_of, self.preds.items, self.succs.items, unknown_entry);
        }
        self.probe_blocks = try gpa.alloc(u32, probes.len);
        for (probes, self.probe_blocks) |pr, *b| {
            b.* = block_of[indexOf(addrs.items, pr.addr).?];
            self.blocks.items[b.*].probed = true;
            const counter = pr.counter orelse continue;
            const range = &self.blocks.items[b.*].counters;
            range.* = if (range.*) |c| .{ @min(c[0], counter), @max(c[1], counter) } else .{ counter, counter };
        }
        for (self.increments) |inc| {
            if (inc.target == null) self.unread = true;
        }
        self.rearranged = try self.isRearranged(gpa, probes);
        self.followed = try self.tableIsWrong(gpa, probes);
        self.increments_found = self.increments;
        if (!self.followed) self.increments = &.{};

        var pi: usize = 0;
        while (pi < probes.len) {
            const pr = probes[pi];
            // Optimised builds can give several counters the same address
            // (LLVM duplicates a shared error stub, and every copy keeps the
            // original's address). Only one copy is here, and which of the
            // counters it increments is unknown, so the address only proves
            // something when they all agree.
            var agree = true;
            pi += 1;
            while (pi < probes.len and probes[pi].addr == pr.addr) : (pi += 1) {
                if (probes[pi].executed != pr.executed) agree = false;
            }
            const first = indexOf(addrs.items, pr.addr).?;
            const b = block_of[first];
            if (!self.followed) {
                self.status.items[b] = if (!agree) .unknown else if (pr.executed) .executed else .not_executed;
            }
            if (first == 0) continue; // a function's entry inherits nothing
            try self.skipIncrement(gpa, f, arch, addrs.items, insns.items, block_of, b);
        }
        self.incremented = try gpa.alloc(?u64, nb);
        @memset(self.incremented, null);
        for (self.increments_found) |inc| {
            var i = std.sort.lowerBound(u64, addrs.items, self.blocks.items[inc.block].start, orderU64);
            while (i < n and block_of[i] == inc.block) : (i += 1) {
                const at: usize = @intCast(addrs.items[i] - f.addr);
                if (!isCounterIncrement(arch, f.code[at..][0..insns.items[i].len])) continue;
                self.incremented[inc.block] = addrs.items[i] + insns.items[i].len;
                break;
            }
        }
        return self;
    }

    /// Places the counter increment of block `b`, which a probe names: what is
    /// before it does not carry its own line.
    fn skipIncrement(
        self: *Cfg,
        gpa: std.mem.Allocator,
        f: binary.Function,
        arch: binary.Arch,
        addrs: []const u64,
        insns: []const Insn,
        block_of: []const u32,
        b: u32,
    ) std.mem.Allocator.Error!void {
        const blk = &self.blocks.items[b];
        // Failing an increment, assume only a row that starts exactly at the
        // block's first instruction is inherited.
        blk.counter_end = blk.start + 1;
        var i = indexOf(addrs, blk.start).?;
        while (i < insns.len and block_of[i] == b) : (i += 1) {
            const at: usize = @intCast(addrs[i] - f.addr);
            if (isCounterIncrement(arch, f.code[at..][0..insns[i].len])) {
                blk.counter_end = addrs[i] + insns[i].len;
                break;
            }
        } else if (arch == .aarch64) try self.markCounting(gpa, f, addrs, block_of, b);
    }

    /// Applies the counters to a function that none of the probes are in, from
    /// its increments alone. `base` is the address of the first counter. False
    /// when it has no increment.
    fn seedIncrements(self: *Cfg, base: u64, counts: []const u8) std.mem.Allocator.Error!bool {
        var any = false;
        // A counter that is zero settles its block, whatever else the block adds to.
        for ([_]bool{ true, false }) |ran| {
            for (self.increments_found) |inc| {
                const target = inc.target orelse continue;
                if (!inc.always or target < base or target - base >= counts.len) continue;
                any = true;
                if ((counts[@intCast(target - base)] != 0) != ran) continue;
                // Added to by several blocks, one of them ran, not each.
                const lone = for (self.increments_found) |other| {
                    if (other.target == target and other.block != inc.block) break false;
                } else true;
                if (!ran) {
                    self.status.items[inc.block] = .not_executed;
                } else if (lone) self.status.items[inc.block] = .executed;
                if (inc.block != 0) if (self.incremented[inc.block]) |end| {
                    self.blocks.items[inc.block].counter_end = end;
                };
            }
        }
        return any;
    }

    /// Marks the blocks after `b` that the increment it starts with goes on in,
    /// on a CPU without atomic adds: a loop around a load and a store that fails
    /// when the byte has changed. If other code leads there too, it is not the
    /// increment of `b` alone, and nothing is marked.
    ///
    /// A walk ends at a block that an earlier one came to: going forward, both
    /// probes lead there, and going back, an earlier walk has taken what leads to
    /// it. So each block is looked at once.
    fn markCounting(self: *Cfg, gpa: std.mem.Allocator, f: binary.Function, addrs: []const u64, block_of: []const u32, b: u32) std.mem.Allocator.Error!void {
        const blocks = self.blocks.items;
        var found: std.ArrayList(u32) = .empty;
        defer found.deinit(gpa);
        // Nothing branches off between the start and the load.
        var load = b;
        while (!loadsExclusive(f, addrs, block_of, blocks[load].start)) {
            if (self.succs.items[load].items.len != 1) return;
            load = self.succs.items[load].items[0];
            if (blocks[load].probed or blocks[load].walked_from != 0) return;
            blocks[load].walked_from = b;
            try found.append(gpa, load);
        }
        // All that leads to the load without starting over at `b`.
        var at: usize = 0;
        while (at < found.items.len) : (at += 1) {
            const preds = self.preds.items[found.items[at]].items;
            if (preds.len == 0) return;
            for (preds) |p| {
                if (p == b or blocks[p].walked_from == b) continue;
                if (blocks[p].probed or blocks[p].walked_from != 0) return;
                blocks[p].walked_from = b;
                try found.append(gpa, p);
            }
        }
        for (found.items) |t| blocks[t].counting = true;
    }

    /// Whether the block at `start` has the load of an increment that is a loop.
    fn loadsExclusive(f: binary.Function, addrs: []const u64, block_of: []const u32, start: u64) bool {
        const first = indexOf(addrs, start).?;
        for (addrs[first..], block_of[first..]) |addr, block| {
            if (block != block_of[first]) break;
            const code = f.code[@intCast(addr - f.addr)..];
            if (aarch64.increment(code) != null and !isCounterIncrement(.aarch64, code[0..4])) return true;
        }
        return false;
    }

    /// Whether some counter is not added to by exactly one block, always, and
    /// that the one the table names for it alone. An increment whose counter
    /// cannot be read, as with those of unoptimised code without atomic adds,
    /// is taken for that of a counter that has none.
    fn isRearranged(self: *const Cfg, gpa: std.mem.Allocator, probes: []const Probe) std.mem.Allocator.Error!bool {
        if (probes.len == 0 or probes[0].counter == null) return false;
        if (self.increments.len != probes.len) return true;
        for (probes[1..], probes[0 .. probes.len - 1]) |a, b| if (a.addr == b.addr) return true;
        var named: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer named.deinit(gpa);
        for (probes, self.probe_blocks) |pr, b| try named.put(gpa, pr.counter.?, b);
        for (self.increments) |inc| {
            // Taken out, so that a second increment of it does not find it.
            const b = (named.fetchRemove(inc.target orelse continue) orelse return true).value;
            // The entry's comes after the check of the stack's depth.
            if (!inc.always or inc.merged or (inc.block != b and b != 0)) return true;
        }
        return false;
    }

    /// Whether some counter is added to by code the table's address does not
    /// account for: an increment that picks its counter by the path taken to
    /// it, or one outside what the table's block dominates, as when the table
    /// names the success path for the increments of the error exits.
    /// Unoptimised code does neither.
    fn tableIsWrong(self: *const Cfg, gpa: std.mem.Allocator, probes: []const Probe) std.mem.Allocator.Error!bool {
        if (probes.len == 0 or self.increments.len == 0) return false;
        var named: std.AutoHashMapUnmanaged(u64, u32) = .empty;
        defer named.deinit(gpa);
        for (probes, self.probe_blocks) |pr, b| try named.put(gpa, pr.counter.?, b);

        const nb: u32 = @intCast(self.blocks.items.len);
        const order = try reversePostorder(gpa, nb, &[_]u32{0}, self.succs.items);
        defer gpa.free(order);
        const idom = try dominators(gpa, nb, order, self.preds.items);
        defer gpa.free(idom);

        for (self.increments) |inc| {
            const target = inc.target orelse continue;
            if (inc.merged) return true;
            const b = named.get(target) orelse continue;
            var d = inc.block;
            if (idom[d] == none) continue; // not reached from the entry
            while (d != b) {
                if (idom[d] == d) return true;
                d = idom[d];
            }
        }
        return false;
    }

    /// Applies one counter to the blocks that add to it, and to block `b`,
    /// where the compiler's table puts it, as far as each follows:
    ///
    ///  - a counter that is zero means no block that always adds to it ran,
    ///    and `b` did not if every way on from `b` passes through one;
    ///  - one that is not means `b` ran if every block adding to it lies
    ///    beyond `b`, and otherwise says only that a lone such block ran.
    fn seed(
        self: *Cfg,
        scratch: Scratch,
        idom: []const u32,
        b: u32,
        counter: u64,
        executed: bool,
    ) void {
        const adds = scratch.adds;
        @memset(adds, false);
        var found: ?u32 = null;
        var several = false;
        var beyond = true;
        for (self.increments) |inc| {
            if (inc.target != counter) continue;
            if (inc.always) adds[inc.block] = true;
            if (found != null and found != inc.block) several = true;
            found = inc.block;
            var d = inc.block;
            while (d != b) {
                const up = idom[d];
                if (up == none or up == d) break;
                d = up;
            }
            if (d != b) beyond = false;
        }
        const only = found orelse return;

        // Every way on from `b` passes through one before leaving.
        const seen = scratch.seen;
        @memset(seen, false);
        // Each block goes on the list once, so it cannot outgrow the scratch.
        var todo: std.ArrayList(u32) = .initBuffer(scratch.todo);
        todo.appendAssumeCapacity(b);
        seen[b] = true;
        var always = true;
        while (todo.pop()) |x| {
            if (adds[x]) continue;
            if (self.blocks.items[x].ends()) always = false;
            for (self.succs.items[x].items) |s| {
                if (seen[s]) continue;
                seen[s] = true;
                todo.appendAssumeCapacity(s);
            }
        }

        const st = self.status.items;
        if (executed) {
            if (beyond) st[b] = .executed else if (!several) st[only] = .executed;
        } else {
            for (adds, st) |a, *s| {
                if (a) s.* = .not_executed;
            }
            if (always) st[b] = .not_executed;
        }
    }

    fn edge(self: *Cfg, gpa: std.mem.Allocator, from: u32, to: u32) !void {
        for (self.succs.items[from].items) |s| if (s == to) return;
        try self.succs.items[from].append(gpa, to);
        try self.preds.items[to].append(gpa, from);
    }

    /// Apply the inference rules until nothing changes.
    /// Records, for each block that ran and stays in the function, the set of
    /// its successors when two or more could have run and none is settled.
    /// Blocks ending in an indirect jump are skipped: their successor lists are
    /// a guess, so "one of them ran" would not follow.
    fn collectChoices(
        self: *const Cfg,
        gpa: std.mem.Allocator,
        base: u32,
        choices: *std.ArrayList(Choice),
        members: *std.ArrayList(u32),
    ) std.mem.Allocator.Error!void {
        const st = self.status.items;
        outer: for (self.blocks.items, st, self.succs.items) |b, s, succs| {
            if (s != .executed or b.ends() or b.indirect or b.dead_end) continue;
            var live: u32 = 0;
            for (succs.items) |t| switch (st[t]) {
                .not_executed => {},
                .unknown => live += 1,
                .executed => continue :outer, // already settled
            };
            if (live < 2) continue;
            try choices.append(gpa, .{ .first = @intCast(members.items.len), .len = live });
            for (succs.items) |t| if (st[t] == .unknown) try members.append(gpa, base + t);
        }
    }

    /// Returns each block's immediate dominator, allocated with `gpa`.
    fn solve(
        self: *Cfg,
        gpa: std.mem.Allocator,
        probes: []const Probe,
    ) std.mem.Allocator.Error![]const u32 {
        const nb: u32 = @intCast(self.blocks.items.len);
        const st = self.status.items;
        const blocks = self.blocks.items;

        // Dominators, over the graph from the entry block.
        const fwd_order = try reversePostorder(gpa, nb, &[_]u32{0}, self.succs.items);
        defer gpa.free(fwd_order);
        const idom = try dominators(gpa, nb, fwd_order, self.preds.items);
        errdefer gpa.free(idom);

        if (self.followed) {
            // Scratch for every counter in turn.
            var scratch: Scratch = .{ .adds = try gpa.alloc(bool, nb), .seen = try gpa.alloc(bool, nb), .todo = try gpa.alloc(u32, nb) };
            defer scratch.deinit(gpa);
            for (probes, self.probe_blocks) |pr, b| {
                const counter = pr.counter.?;
                self.seed(scratch, idom, b, counter, pr.executed);
            }
        }

        // A dead end that no counter vouches for did not run: a call that got
        // there would still be on the stack.
        for (blocks, st) |b, *s| {
            if (b.dead_end and !b.stops and s.* == .unknown) s.* = .not_executed;
        }

        // Post-dominators: the same over the reversed graph, from a virtual
        // exit node (index nb) that every exiting block leads to. Dead ends
        // have no edge to it, so paths into a panic do not count.
        var exit_preds: std.ArrayList(u32) = .empty;
        defer exit_preds.deinit(gpa);
        for (blocks, 0..) |b, i| if (b.ends()) try exit_preds.append(gpa, @intCast(i));
        const rev_succs = try gpa.alloc([]const u32, nb + 1);
        defer gpa.free(rev_succs);
        const rev_preds = try gpa.alloc([]const u32, nb + 1);
        defer gpa.free(rev_preds);
        var exit_succ_lists: std.ArrayList([]u32) = .empty;
        defer {
            for (exit_succ_lists.items) |l| gpa.free(l);
            exit_succ_lists.deinit(gpa);
        }
        for (0..nb) |i| {
            rev_succs[i] = self.preds.items[i].items;
            if (blocks[i].ends()) {
                // Successors in the original graph, plus the virtual exit.
                const l = try gpa.alloc(u32, self.succs.items[i].items.len + 1);
                @memcpy(l[0 .. l.len - 1], self.succs.items[i].items);
                l[l.len - 1] = nb;
                try exit_succ_lists.append(gpa, l);
                rev_preds[i] = l;
            } else rev_preds[i] = self.succs.items[i].items;
        }
        rev_succs[nb] = exit_preds.items;
        rev_preds[nb] = &.{};
        const bwd_order = try reversePostorder(gpa, nb + 1, &[_]u32{nb}, rev_succs);
        defer gpa.free(bwd_order);
        const ipdom = try dominators(gpa, nb + 1, bwd_order, rev_preds);
        defer gpa.free(ipdom);

        var changed = true;
        while (changed) {
            changed = false;
            // Never ran: neither did anything it dominates. Parents come first
            // in reverse postorder, so one pass carries it down the tree.
            for (fwd_order) |b| {
                const d = idom[b];
                if (d == none or d == b) continue;
                if (st[b] == .unknown and st[d] == .not_executed) {
                    st[b] = .not_executed;
                    changed = true;
                }
            }
            // Ran: so did its dominators. Children first, so walk backwards.
            var k = fwd_order.len;
            while (k > 0) {
                k -= 1;
                const b = fwd_order[k];
                const d = idom[b];
                if (d == none or d == b) continue;
                if (st[b] == .executed and st[d] == .unknown) {
                    st[d] = .executed;
                    changed = true;
                }
            }
            // Ran: so did its post-dominators.
            k = bwd_order.len;
            while (k > 0) {
                k -= 1;
                const b = bwd_order[k];
                if (b == nb) continue;
                const d = ipdom[b];
                if (d == none or d == b or d == nb) continue;
                if (st[b] == .executed and st[d] == .unknown) {
                    st[d] = .executed;
                    changed = true;
                }
            }
            // Local elimination over edges.
            for (0..nb) |b| {
                const succs = self.succs.items[b].items;
                const preds = self.preds.items[b].items;
                switch (st[b]) {
                    .executed => {
                        // All successors but one never ran: that one did.
                        if (!blocks[b].ends()) {
                            if (onlyLive(st, succs)) |s| if (st[s] == .unknown) {
                                st[s] = .executed;
                                changed = true;
                            };
                        }
                        // All predecessors but one never ran: that one did.
                        if (b != 0 and !blocks[b].maybe_indirect) {
                            if (onlyLive(st, preds)) |pr| if (st[pr] == .unknown) {
                                st[pr] = .executed;
                                changed = true;
                            };
                        }
                    },
                    .unknown => {
                        // Every predecessor never ran.
                        if (b != 0 and !blocks[b].maybe_indirect and preds.len > 0 and allNotExecuted(st, preds)) {
                            st[b] = .not_executed;
                            changed = true;
                        }
                        // Every successor never ran, and control cannot leave
                        // any other way: it never got here either.
                        if (st[b] == .unknown and !blocks[b].ends() and succs.len > 0 and allNotExecuted(st, succs)) {
                            st[b] = .not_executed;
                            changed = true;
                        }
                    },
                    .not_executed => {},
                }
            }
        }
        return idom;
    }
};

fn allNotExecuted(st: []const Status, list: []const u32) bool {
    for (list) |x| if (st[x] != .not_executed) return false;
    return true;
}

/// The single member of `list` not known to be unexecuted, if exactly one.
fn onlyLive(st: []const Status, list: []const u32) ?u32 {
    var found: ?u32 = null;
    for (list) |x| {
        if (st[x] == .not_executed) continue;
        if (found != null) return null;
        found = x;
    }
    return found;
}

fn indexOf(addrs: []const u64, addr: u64) ?usize {
    const i = std.sort.lowerBound(u64, addrs, addr, struct {
        fn order(ctx: u64, item: u64) std.math.Order {
            return std.math.order(ctx, item);
        }
    }.order);
    return if (i < addrs.len and addrs[i] == addr) i else null;
}

/// Nodes reachable from `roots`, in reverse postorder.
fn reversePostorder(gpa: std.mem.Allocator, n: u32, roots: []const u32, succs: anytype) ![]u32 {
    const seen = try gpa.alloc(bool, n);
    defer gpa.free(seen);
    @memset(seen, false);
    var post: std.ArrayList(u32) = .empty;
    errdefer post.deinit(gpa);
    const Frame = struct { node: u32, next: u32 };
    var stack: std.ArrayList(Frame) = .empty;
    defer stack.deinit(gpa);
    for (roots) |r| {
        if (seen[r]) continue;
        seen[r] = true;
        try stack.append(gpa, .{ .node = r, .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const out = listOf(succs, top.node);
            if (top.next < out.len) {
                const s = out[top.next];
                top.next += 1;
                if (!seen[s]) {
                    seen[s] = true;
                    try stack.append(gpa, .{ .node = s, .next = 0 });
                }
            } else {
                try post.append(gpa, top.node);
                _ = stack.pop();
            }
        }
    }
    std.mem.reverse(u32, post.items);
    return post.toOwnedSlice(gpa);
}

fn listOf(lists: anytype, i: u32) []const u32 {
    const T = @TypeOf(lists);
    if (T == []std.ArrayList(u32) or T == []const std.ArrayList(u32)) return lists[i].items;
    return lists[i];
}

/// Immediate dominators (Cooper, Harvey and Kennedy), for nodes in `order`
/// (reverse postorder from the root, which is `order[0]`). Unreached nodes get
/// `none`; the root is its own dominator.
fn dominators(gpa: std.mem.Allocator, n: u32, order: []const u32, preds: anytype) ![]u32 {
    const idom = try gpa.alloc(u32, n);
    errdefer gpa.free(idom);
    @memset(idom, none);
    const rank = try gpa.alloc(u32, n);
    defer gpa.free(rank);
    @memset(rank, none);
    for (order, 0..) |b, i| rank[b] = @intCast(i);
    if (order.len == 0) return idom;
    idom[order[0]] = order[0];

    var changed = true;
    while (changed) {
        changed = false;
        for (order[1..]) |b| {
            var new: u32 = none;
            for (listOf(preds, b)) |p| {
                if (idom[p] == none) continue;
                new = if (new == none) p else intersect(idom, rank, p, new);
            }
            if (new != none and idom[b] != new) {
                idom[b] = new;
                changed = true;
            }
        }
    }
    return idom;
}

fn intersect(idom: []const u32, rank: []const u32, a0: u32, b0: u32) u32 {
    var a = a0;
    var b = b0;
    while (a != b) {
        while (rank[a] > rank[b]) a = idom[a];
        while (rank[b] > rank[a]) b = idom[b];
    }
    return a;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// AArch64 encoders for hand-built functions. Offsets are in bytes.
const a64 = struct {
    const nop: u32 = 0xD503_201F;
    const ret: u32 = 0xD65F_03C0;
    const brk: u32 = 0xD420_0020;
    fn b(from: u32, to: u32) u32 {
        return 0x1400_0000 | ((@as(u32, @bitCast(@as(i32, @intCast(to)) - @as(i32, @intCast(from)))) >> 2) & 0x03FF_FFFF);
    }
    fn bl(from: u32, to: u32) u32 {
        return 0x8000_0000 | b(from, to);
    }
    fn imm19(from: u32, to: u32) u32 {
        return ((@as(u32, @bitCast(@as(i32, @intCast(to)) - @as(i32, @intCast(from)))) >> 2) & 0x7_FFFF) << 5;
    }
    fn cbz(from: u32, to: u32) u32 {
        return 0x3400_0008 | imm19(from, to); // cbz w8
    }
    fn cbnz(from: u32, to: u32) u32 {
        return 0x3500_0008 | imm19(from, to); // cbnz w8
    }
    fn bytes(comptime words: []const u32) [words.len * 4]u8 {
        var out: [words.len * 4]u8 = undefined;
        for (words, 0..) |w, i| std.mem.writeInt(u32, out[i * 4 ..][0..4], w, .little);
        return out;
    }
};

/// Run the analysis over `fns` and return the status at each of `at`.
fn statuses(arch: binary.Arch, fns: []binary.Function, probes: []const Probe, at: []const u64, out: []?Status) !void {
    var result = try analyze(testing.allocator, .{ .arch = arch, .functions = fns }, probes, .none);
    defer result.deinit(testing.allocator);
    for (at, out) |a, *o| o.* = result.statusAt(a);
}

test "the success path after a try runs when the error stub did not" {
    // Zig's layout: the error stub (with a counter) sits between the check
    // and the success path (without one).
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (counter: ran)
        a64.bl(0x04, 0x100), // 0x04 call a function that returns
        a64.cbnz(0x08, 0x10), // 0x08 error?
        a64.b(0x0c, 0x18), //  0x0c success
        a64.nop, //            0x10 error stub (counter: never ran)
        a64.ret, //            0x14
        a64.nop, //            0x18 success path: no counter
        a64.ret, //            0x1c
    });
    const callee = comptime a64.bytes(&.{a64.ret});
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &callee } };
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x10, .executed = false }, .{ .addr = 0x100, .executed = true } };
    var got: [2]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x18, 0x10 }, &got);
    try testing.expectEqual(@as(?Status, .executed), got[0]);
    try testing.expectEqual(@as(?Status, .not_executed), got[1]);
}

test "a jump over a stub that never ran is taken, through a trampoline" {
    // Linux lays the check out as `cbz success; b stub`.
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x14), // 0x04
        a64.b(0x08, 0x0c), //  0x08 trampoline to the stub
        a64.nop, //            0x0c stub (never ran)
        a64.ret, //            0x10
        a64.nop, //            0x14 success
        a64.ret, //            0x18
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x0c, .executed = false } };
    var got: [2]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x14, 0x08 }, &got);
    try testing.expectEqual(@as(?Status, .executed), got[0]);
    try testing.expectEqual(@as(?Status, .not_executed), got[1]);
}

/// Instructions that put a counter's address in x8 and add to it.
const counter_at = struct {
    const page: u32 = 0xB000_0008; // adrp x8, the next page (from page 0)
    fn low(offset: u32) u32 {
        return 0x9100_0108 | (offset << 10); // add x8, x8, #offset
    }
    const add: u32 = 0x3829_0109; // ldaddb w9, w9, [x8]
};

test "what follows a call that did not return is not run" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x10), // 0x04
        a64.nop, //            0x08 body (ran)
        a64.nop, //            0x0c
        a64.bl(0x10, 0x100), // 0x10 stops in here
        a64.nop, //            0x14
        a64.ret, //            0x18
    });
    const callee = comptime a64.bytes(&.{a64.ret});
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &callee, .name = "app.returnError" } };
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x8, .executed = true }, .{ .addr = 0x100, .executed = true } };
    const Case = struct { stops: Stops, call: Status = .executed, after: Status };
    for ([_]Case{
        .{ .stops = .none, .after = .executed },
        .{ .stops = .{ .at = &.{0x14} }, .after = .unknown },
        // Where a signal can strike, before the call.
        .{ .stops = .{ .at = &.{0x10} }, .call = .unknown, .after = .unknown },
        .{ .stops = .{ .at = null }, .call = .unknown, .after = .unknown },
        // A function's entry is what a pointer to it holds, and the next
        // function's is one too, at this one's end.
        .{ .stops = .{ .at = &.{ 0x0, 0x100 } }, .after = .executed },
        .{ .stops = .{ .at = &.{0x1c} }, .after = .executed },
        // Code in which any call may have stopped, or none of it here.
        .{ .stops = .{ .within = &.{.{ 0x10, 0x14 }} }, .after = .unknown },
        .{ .stops = .{ .within = &.{.{ 0x1c, 0x200 }} }, .after = .executed },
    }) |case| {
        var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, case.stops);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(case.call, result.statusAt(0x10).?);
        try testing.expectEqual(case.after, result.statusAt(0x14).?);
    }
    // Nor does a pointer to the next function say anything of a jump back at
    // this one's end.
    const jumps = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.b(0x04, 0x0c), //  0x04
        a64.ret, //            0x08
        a64.nop, //            0x0c
        a64.b(0x10, 0x08), //  0x10
    });
    var one = [_]binary.Function{.{ .addr = 0, .code = &jumps }};
    var end = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &one }, probes[0..1], .{ .at = &.{0x14} });
    defer end.deinit(testing.allocator);
    try testing.expectEqual(.executed, end.statusAt(0x08).?);

    // A signal can strike right after a jump, on its way to the stop.
    var jumped = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &one }, probes[0..1], .{ .at = &.{0x0c} });
    defer jumped.deinit(testing.allocator);
    try testing.expectEqual(.unknown, jumped.statusAt(0x0c).?);

    // A function can start with data, and an address on the stack can fall in
    // it or on the first instruction after it.
    const after_data = comptime a64.bytes(&.{
        a64.ret, //            0x00 data
        a64.nop, //            0x04 entry (ran)
        a64.ret, //            0x08
    });
    var late = [_]binary.Function{.{ .addr = 0, .code = &after_data, .data = &.{.{ .start = 0, .end = 4, .jump_table = false }} }};
    var first = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &late }, &.{.{ .addr = 4, .executed = true }}, .{ .at = &.{ 0x2, 0x4 } });
    defer first.deinit(testing.allocator);
    try testing.expectEqual(.executed, first.statusAt(0x8).?);

    // The error return trace holds where each `returnError` went on, and only
    // the compiler's function of that name is the one.
    for ([_][]const u8{ "lang.returnError", "app.returnError" }, [_]Status{ .executed, .unknown }) |name, after| {
        fns[1].name = name;
        var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .{ .at = &.{0x14} });
        defer result.deinit(testing.allocator);
        try testing.expectEqual(after, result.statusAt(0x14).?);
    }
}

test "a panic path that a call stopped in is not presumed unrun" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x0c), // 0x04
        a64.bl(0x08, 0x100), // 0x08 panics
        a64.ret, //            0x0c
    });
    const panics = comptime a64.bytes(&.{a64.brk});
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &panics } };
    const probes = [_]Probe{.{ .addr = 0x0, .executed = true }};
    for ([_]Stops{ .none, .{ .at = &.{0x0c} } }, [_][2]Status{ .{ .not_executed, .executed }, .{ .unknown, .unknown } }) |stops, want| {
        var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, stops);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(want, .{ result.statusAt(0x08).?, result.statusAt(0x0c).? });
    }
}

test "a function without a probe is followed by its increments where a call stopped" {
    const code = comptime a64.bytes(&.{
        counter_at.page, //    0x00 inlined into here: the entry of a test
        counter_at.low(0), //  0x04
        counter_at.add, //     0x08
        a64.cbz(0x0c, 0x18), //0x0c
        a64.bl(0x10, 0x100), //0x10 stops in here
        a64.nop, //            0x14
        a64.ret, //            0x18
    });
    const callee = comptime a64.bytes(&.{a64.ret});
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &callee } };
    const image: binary.Image = .{ .arch = .aarch64, .functions = &fns, .counters = .{ .addr = 0x1000, .len = 2 } };
    const probes = [_]Probe{.{ .addr = 0x100, .executed = true, .counter = 0x1001 }};
    for ([_]u8{ 1, 0 }, [_]Status{ .executed, .not_executed }) |count, entry| {
        var result = try analyze(testing.allocator, image, &probes, .{ .at = &.{0x14}, .counts = &.{ count, 1 } });
        defer result.deinit(testing.allocator);
        try testing.expectEqual(entry, result.statusAt(0x00).?);
        try testing.expect(result.statusAt(0x14).? != .executed);
    }
    var result = try analyze(testing.allocator, image, &probes, .{ .counts = &.{ 1, 1 } });
    defer result.deinit(testing.allocator);
    try testing.expectEqual(null, result.statusAt(0x00));
}

test "a counter that several blocks add to does not show which of them ran" {
    const code = comptime a64.bytes(&.{
        counter_at.page, //    0x00 entry
        counter_at.low(0), //  0x04
        counter_at.add, //     0x08
        a64.cbz(0x0c, 0x24), //0x0c
        counter_at.page, //    0x10 adds to the same counter
        counter_at.low(0), //  0x14
        counter_at.add, //     0x18
        a64.bl(0x1c, 0x100), //0x1c stops in here
        a64.nop, //            0x20
        a64.ret, //            0x24
    });
    const callee = comptime a64.bytes(&.{a64.ret});
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &callee } };
    const image: binary.Image = .{ .arch = .aarch64, .functions = &fns, .counters = .{ .addr = 0x1000, .len = 2 } };
    const probes = [_]Probe{.{ .addr = 0x100, .executed = true, .counter = 0x1001 }};
    var result = try analyze(testing.allocator, image, &probes, .{ .at = &.{0x20}, .counts = &.{ 1, 1 } });
    defer result.deinit(testing.allocator);
    try testing.expect(result.statusAt(0x10).? != .executed);
}

test "the retry loop of an increment counts and does nothing else" {
    const code = comptime a64.bytes(&.{
        a64.nop, //             0x00 entry
        a64.cbz(0x04, 0x28), // 0x04
        a64.nop, //             0x08 counter block
        a64.b(0x0c, 0x10), //   0x0c
        a64.nop, //             0x10 tries again from here
        0x085F_FD69, //         0x14 ldaxrb w9, [x11]
        0x6B2A_013F, //         0x18 cmp w9, w10, uxtb
        a64.cbnz(0x1c, 0x24), //0x1c the byte has changed
        a64.cbnz(0x20, 0x14), //0x20 the store failed
        a64.cbz(0x24, 0x10), // 0x24
        a64.nop, //             0x28 the code itself
        a64.ret, //             0x2c
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{ .{ .addr = 0x00, .executed = true }, .{ .addr = 0x08, .executed = true } };
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    for ([_]u64{ 0x00, 0x08, 0x28 }) |a| try testing.expect(!result.regions[result.regionAt(a).?].counting);
    for ([_]u64{ 0x10, 0x14, 0x20, 0x24 }) |a| try testing.expect(result.regions[result.regionAt(a).?].counting);
}

test "only the retry loop that a probe alone leads to counts" {
    const load: u32 = 0x085F_FD69; // ldaxrb w9, [x11]
    const Case = struct { word: u32, skip_to: u32 = 0x18, probes: []const Probe, counting: bool = false };
    const own = [_]Probe{ .{ .addr = 0x00, .executed = true }, .{ .addr = 0x08, .executed = true } };
    for ([_]Case{
        .{ .word = load, .probes = &own, .counting = true },
        // An atomic add has no such loop: this is the program's own, with the
        // counter of another block.
        .{ .word = counter_at.add, .probes = &own },
        .{ .word = load, .probes = &(own ++ .{Probe{ .addr = 0x0c, .executed = true }}) },
        .{ .word = load, .probes = &(own ++ .{Probe{ .addr = 0x14, .executed = true }}) },
        .{ .word = load, .skip_to = 0x0c, .probes = &own },
    }) |case| {
        const words = [_]u32{
            a64.nop, //                   0x00 entry
            a64.cbz(0x04, case.skip_to),
            a64.nop, //                   0x08 a probe without an increment
            case.word, //                 0x0c
            0x1100_0529, //               0x10 add w9, w9, #1
            a64.cbnz(0x14, 0x0c),
            a64.ret, //                   0x18
        };
        var code: [words.len * 4]u8 = undefined;
        for (words, 0..) |w, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], w, .little);
        var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
        var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, case.probes, .none);
        defer result.deinit(testing.allocator);
        for (result.regions) |r| try testing.expectEqual(case.counting and r.start == 0x0c, r.counting);
    }
}

test "many probes that lead down one chain take no longer than the chain" {
    const n = 20_000;
    const code = try testing.allocator.alloc(u8, (n + 1) * 4);
    defer testing.allocator.free(code);
    const probes = try testing.allocator.alloc(Probe, n);
    defer testing.allocator.free(probes);
    // Each block leads to the next. Then the first half all jump to the second.
    for ([_]usize{ n, n / 2 }) |probed| {
        for (0..n) |i| {
            const to = if (probed < n and i < probed) probed else i + 1;
            std.mem.writeInt(u32, code[i * 4 ..][0..4], a64.b(@intCast(i * 4), @intCast(to * 4)), .little);
        }
        std.mem.writeInt(u32, code[n * 4 ..][0..4], a64.ret, .little);
        for (probes[0..probed], 0..) |*p, i| p.* = .{ .addr = i * 4, .executed = true };
        var fns = [_]binary.Function{.{ .addr = 0, .code = code }};
        const start = std.Io.Timestamp.now(testing.io, .awake);
        var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, probes[0..probed], .none);
        defer result.deinit(testing.allocator);
        // Well under a second. Walking the chain once per probe takes minutes.
        try testing.expect(start.durationTo(std.Io.Timestamp.now(testing.io, .awake)).toSeconds() < 10);
    }
}

test "merged increments count where each path picks its counter" {
    // Two paths each load their own counter's address and share the
    // increment, which is where the table says both blocks are.
    const code = comptime a64.bytes(&.{
        counter_at.page, //      0x00 entry
        counter_at.low(0), //    0x04
        counter_at.add, //       0x08
        a64.cbz(0x0c, 0x1c), //  0x0c
        counter_at.page, //      0x10 first path
        counter_at.low(1), //    0x14
        a64.b(0x18, 0x24), //    0x18
        counter_at.page, //      0x1c second path
        counter_at.low(2), //    0x20
        counter_at.add, //       0x24 shared
        a64.ret, //              0x28
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    for ([_]bool{ false, true }) |second| {
        const probes = [_]Probe{
            .{ .addr = 0x00, .executed = true, .counter = 0x1000 },
            .{ .addr = 0x24, .executed = !second, .counter = 0x1001 },
            .{ .addr = 0x24, .executed = second, .counter = 0x1002 },
        };
        var got: [3]?Status = undefined;
        try statuses(.aarch64, &fns, &probes, &.{ 0x10, 0x1c, 0x24 }, &got);
        const first_path: Status = if (second) .not_executed else .executed;
        const second_path: Status = if (second) .executed else .not_executed;
        try testing.expectEqual(@as(?Status, first_path), got[0]);
        try testing.expectEqual(@as(?Status, second_path), got[1]);
        try testing.expectEqual(@as(?Status, .executed), got[2]);
    }
}

test "increments away from the table's address are followed" {
    // Two error exits add to their own counters, and the table names a block
    // on the success path for both.
    const code = comptime a64.bytes(&.{
        counter_at.page, //      0x00 entry
        counter_at.low(0), //    0x04
        counter_at.add, //       0x08
        a64.cbnz(0x0c, 0x24), // 0x0c first error?
        a64.cbnz(0x10, 0x34), // 0x10 second error?
        counter_at.page, //      0x14 success
        counter_at.low(1), //    0x18
        counter_at.add, //       0x1c
        a64.ret, //              0x20
        counter_at.page, //      0x24 first exit
        counter_at.low(2), //    0x28
        counter_at.add, //       0x2c
        a64.ret, //              0x30
        counter_at.page, //      0x34 second exit
        counter_at.low(3), //    0x38
        counter_at.add, //       0x3c
        a64.ret, //              0x40
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{
        .{ .addr = 0x00, .executed = true, .counter = 0x1000 },
        .{ .addr = 0x14, .executed = true, .counter = 0x1001 },
        .{ .addr = 0x1c, .executed = false, .counter = 0x1002 },
        .{ .addr = 0x1c, .executed = false, .counter = 0x1003 },
    };
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    try testing.expect(result.followed);
    try testing.expectEqual(@as(?Status, .executed), result.statusAt(0x1c));
    try testing.expectEqual(@as(?Status, .not_executed), result.statusAt(0x24));
}

test "without a merged increment the table's addresses are used" {
    const code = comptime a64.bytes(&.{
        counter_at.page, //      0x00 entry
        counter_at.low(0), //    0x04
        counter_at.add, //       0x08
        a64.cbz(0x0c, 0x18), //  0x0c
        0x9A8A_0108, //          0x10 csel x8, x8, x10, eq
        counter_at.add, //       0x14
        a64.ret, //              0x18
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{
        .{ .addr = 0x00, .executed = true, .counter = 0x1000 },
        .{ .addr = 0x10, .executed = false, .counter = 0x1001 },
    };
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    try testing.expect(!result.followed);
    try testing.expectEqual(@as(?Status, .not_executed), result.statusAt(0x10));
}

test "a jump table target that is also branched to keeps the table's edge" {
    // A labeled switch: `continue :sw` branches to the first prong, which the
    // switch also reaches through its table.
    const code = comptime a64.bytes(&.{
        0xD61F_0100, //          0x00 entry (ran): br x8
        a64.cbz(0x04, 0x0c), //  0x04 first prong
        a64.b(0x08, 0x04), //    0x08 continue (never ran)
        a64.b(0x0c, 0x18), //    0x0c leave the switch (ran)
        a64.nop, //              0x10 second prong
        a64.b(0x14, 0x18), //    0x14
        a64.ret, //              0x18
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code, .address_taken = &.{ 0x04, 0x10 } }};
    const probes = [_]Probe{
        .{ .addr = 0x00, .executed = true },
        .{ .addr = 0x08, .executed = false },
        .{ .addr = 0x0c, .executed = true },
    };
    var got: [2]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x04, 0x10 }, &got);
    try testing.expectEqual(@as(?Status, .executed), got[0]);
    try testing.expectEqual(@as(?Status, .unknown), got[1]);
}

test "a panic path is presumed not taken, and the merge point ran" {
    const code = comptime a64.bytes(&.{
        a64.nop, //             0x00 entry (ran)
        0x3700_0068, //         0x04 tbnz w8, #0, 0x10 (overflow?)
        a64.b(0x08, 0x18), //   0x08
        a64.nop, //             0x0c
        a64.bl(0x10, 0x100), // 0x10 call the panic handler
        a64.nop, //             0x14
        a64.nop, //             0x18 carries on
        a64.ret, //             0x1c
    });
    const panic = comptime a64.bytes(&.{a64.brk}); // never returns
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x100, .code = &panic } };
    const probes = [_]Probe{.{ .addr = 0x0, .executed = true }};
    var got: [2]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x18, 0x10 }, &got);
    try testing.expectEqual(@as(?Status, .executed), got[0]);
    try testing.expectEqual(@as(?Status, .not_executed), got[1]);
}

test "code a zero counter dominates never ran, and a merge after both arms did" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x10), // 0x04
        a64.b(0x08, 0x20), //  0x08 the other arm
        a64.nop, //            0x0c
        a64.nop, //            0x10 arm (counter: never ran)
        a64.cbz(0x14, 0x1c), // 0x14
        a64.b(0x18, 0x20), //  0x18
        a64.nop, //            0x1c inside the arm, no counter
        a64.ret, //            0x20 merge
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x10, .executed = false } };
    var got: [3]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x1c, 0x20, 0x08 }, &got);
    try testing.expectEqual(@as(?Status, .not_executed), got[0]);
    try testing.expectEqual(@as(?Status, .executed), got[1]);
    try testing.expectEqual(@as(?Status, .executed), got[2]); // the only arm left
}

test "the way control last left a condition" {
    // A condition that is in the code twice, in 0x04 and in 0x10.
    const code = comptime a64.bytes(&.{
        a64.cbz(0x00, 0x10), // 0x00 neither copy yet
        a64.cbz(0x04, 0x18), // 0x04
        a64.nop, //             0x08 passed
        a64.b(0x0c, 0x20), //   0x0c
        a64.cbz(0x10, 0x18), // 0x10
        a64.b(0x14, 0x20), //   0x14 passed
        a64.cbz(0x18, 0x00), // 0x18 taken from both, and can go round again
        a64.nop, //             0x1c
        a64.ret, //             0x20 every way
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const image: binary.Image = .{ .arch = .aarch64, .functions = &fns };
    var result = try analyze(testing.allocator, image, &.{.{ .addr = 0x0, .executed = true }}, .none);
    defer result.deinit(testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const left = try arena.allocator().alloc(?[2]Way, result.regionCount(0));
    @memset(left, null);
    for ([_]u64{ 0x04, 0x10 }) |addr| {
        const r = result.regionAt(addr).?;
        const first_taken = result.regions[result.nextOf(@intCast(r))[0]].start == 0x18;
        left[r] = if (first_taken) .{ .then, .otherwise } else .{ .otherwise, .then };
    }
    const ways = try result.lastWays(arena.allocator(), 0, left);
    try testing.expectEqual(.then, ways[result.regionAt(0x18).?]);
    try testing.expectEqual(.then, ways[result.regionAt(0x1c).?]);
    try testing.expectEqual(.otherwise, ways[result.regionAt(0x08).?]);
    try testing.expectEqual(.otherwise, ways[result.regionAt(0x14).?]);
    try testing.expectEqual(.unknown, ways[result.regionAt(0x20).?]);
    // Round again from 0x18, or from the entry.
    try testing.expectEqual(.unknown, ways[result.regionAt(0x04).?]);
}

test "arms without counters stay unknown" {
    // A switch: Zig gives its prongs no counters, so nothing says which ran.
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x0c), // 0x04
        a64.b(0x08, 0x10), //  0x08
        a64.b(0x0c, 0x14), //  0x0c prong A
        a64.nop, //            0x10 prong B
        a64.ret, //            0x14 merge
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{.{ .addr = 0x0, .executed = true }};
    var got: [3]?Status = undefined;
    try statuses(.aarch64, &fns, &probes, &.{ 0x0c, 0x10, 0x14 }, &got);
    try testing.expectEqual(@as(?Status, .unknown), got[0]);
    try testing.expectEqual(@as(?Status, .unknown), got[1]);
    try testing.expectEqual(@as(?Status, .executed), got[2]);
}

test "the unsettled successors of a block that ran are recorded as a choice" {
    // The stack-depth check of an optimised build: both arms copy the same
    // statements, then meet.
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x10), // 0x04
        a64.nop, //            0x08 arm A
        a64.b(0x0c, 0x18), //  0x0c
        a64.nop, //            0x10 arm B
        a64.nop, //            0x14
        a64.ret, //            0x18 merge
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{.{ .addr = 0x0, .executed = true }};
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), result.choices.len);
    const members = result.choiceRegions(0);
    try testing.expectEqual(@as(usize, 2), members.len);
    var starts: [2]u64 = .{ result.regions[members[0]].start, result.regions[members[1]].start };
    std.mem.sort(u64, &starts, {}, std.sort.asc(u64));
    try testing.expectEqualSlices(u64, &.{ 0x08, 0x10 }, &starts);
}

test "a settled successor makes no choice" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x10), // 0x04
        a64.nop, //            0x08 arm A (counter: ran)
        a64.b(0x0c, 0x14), //  0x0c
        a64.nop, //            0x10 arm B
        a64.ret, //            0x14 merge
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x08, .executed = true } };
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), result.choices.len);
}

test "counters sharing an address settle nothing unless they agree" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x10), // 0x04
        a64.nop, //            0x08
        a64.ret, //            0x0c
        a64.nop, //            0x10 stub copy: two counters point here
        a64.ret, //            0x14
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    var got: [1]?Status = undefined;
    const mixed = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x10, .executed = true }, .{ .addr = 0x10, .executed = false } };
    try statuses(.aarch64, &fns, &mixed, &.{0x10}, &got);
    try testing.expectEqual(@as(?Status, .unknown), got[0]);
    const zero = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x10, .executed = false }, .{ .addr = 0x10, .executed = false } };
    try statuses(.aarch64, &fns, &zero, &.{0x10}, &got);
    try testing.expectEqual(@as(?Status, .not_executed), got[0]);
}

test "a function with no counter is not analysed" {
    const code = comptime a64.bytes(&.{ a64.nop, a64.ret });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    var got: [1]?Status = undefined;
    try statuses(.aarch64, &fns, &.{}, &.{0x0}, &got);
    try testing.expectEqual(@as(?Status, null), got[0]);
}

test "the try success path on x86-64" {
    const code = [_]u8{
        0x90, //                         0x00 nop (entry, ran)
        0xE8, 0x1A, 0x00, 0x00, 0x00, // 0x01 call 0x20
        0x85, 0xC0, //                   0x06 test eax, eax
        0x75, 0x02, //                   0x08 jne 0x0c (error)
        0xEB, 0x03, //                   0x0a jmp 0x0f (success)
        0x90, //                         0x0c error stub (never ran)
        0xC3, //                         0x0d ret
        0xCC, //                         0x0e padding
        0x90, //                         0x0f success path
        0xC3, //                         0x10 ret
    };
    const callee = [_]u8{0xC3};
    var fns = [_]binary.Function{ .{ .addr = 0, .code = &code }, .{ .addr = 0x20, .code = &callee } };
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x0c, .executed = false } };
    var got: [2]?Status = undefined;
    try statuses(.x86_64, &fns, &probes, &.{ 0x0f, 0x0c }, &got);
    try testing.expectEqual(@as(?Status, .executed), got[0]);
    try testing.expectEqual(@as(?Status, .not_executed), got[1]);
}

test "rows before the counter increment are flagged as inherited" {
    const code = comptime a64.bytes(&.{
        a64.nop, //            0x00 entry (ran)
        a64.cbz(0x04, 0x0c), // 0x04
        a64.ret, //            0x08
        a64.nop, //            0x0c arm: counter block
        0x3828_0128, //        0x10 ldaddb w8, w8, [x9]
        a64.nop, //            0x14 the arm's first statement
        a64.ret, //            0x18
    });
    var fns = [_]binary.Function{.{ .addr = 0, .code = &code }};
    const probes = [_]Probe{ .{ .addr = 0x0, .executed = true }, .{ .addr = 0x0c, .executed = true } };
    var result = try analyze(testing.allocator, .{ .arch = .aarch64, .functions = &fns }, &probes, .none);
    defer result.deinit(testing.allocator);
    const arm = result.regions[result.regionAt(0x0c).?];
    try testing.expectEqual(@as(u64, 0x14), arm.counter_end);
    const entry = result.regions[result.regionAt(0x00).?];
    try testing.expectEqual(entry.start, entry.counter_end); // an entry inherits nothing
}

test "Mach-O analysis skips inline data and decodes instructions after it" {
    var m = binary.craftedMachO();
    std.mem.writeInt(u32, m[0xE0..][0..4], 0x102, .little);
    std.mem.writeInt(u16, m[0xE4..][0..2], 4, .little);
    @memset(m[0x100..], 0x90); // nop
    @memcpy(m[0x100..0x107], &[_]u8{ 0xEB, 0x04, 0xCC, 0xCC, 0xCC, 0xCC, 0xC3 }); // jmp, data, ret
    const probes = [_]Probe{.{ .addr = 0x1006, .executed = true }};
    for ([_]u16{ 1, 4 }) |kind| { // DICE_KIND_DATA and DICE_KIND_JUMP_TABLE32
        std.mem.writeInt(u16, m[0xE6..][0..2], kind, .little);
        var image = (try binary.load(testing.allocator, &m)) orelse return error.TestUnexpectedResult;
        defer image.deinit(testing.allocator);
        var result = try analyze(testing.allocator, image, &probes, .none);
        defer result.deinit(testing.allocator);
        try testing.expectEqual(@as(?usize, null), result.regionAt(0x1002));
        const after_data = result.regionAt(0x1006) orelse return error.TestUnexpectedResult;
        try testing.expectEqual(Status.executed, result.regions[after_data].status);
    }
}

test "decodes every function of the running test binary" {
    const builtin = @import("builtin");
    if (builtin.object_format != .elf and builtin.object_format != .macho) return error.SkipZigTest;
    // Instrumented binaries always come from LLVM. Zig's own x86-64 backend
    // places jump tables inside functions, which no linear decoder can tell
    // from code, so this only holds for an LLVM build (build.zig builds the
    // cfg tests that way; other test roots may reach this file too).
    if (builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    const path = try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(path);
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 30));
    defer gpa.free(bytes);

    var image = (try binary.load(gpa, bytes)) orelse return error.TestUnexpectedResult;
    defer image.deinit(gpa);
    try testing.expectEqual(builtin.cpu.arch == .x86_64, image.arch == .x86_64);
    try testing.expect(image.functions.len > 100);

    // Built by LLVM (see build.zig), like every instrumented binary: all of
    // its code must decode.
    var bad: usize = 0;
    for (image.functions) |f| {
        var walker: Walker = .{ .arch = image.arch, .f = f };
        while (walker.next() catch blk: {
            if (bad < 5) std.debug.print("cannot decode {x} at {x}\n", .{ f.addr, f.addr + walker.off });
            bad += 1;
            break :blk null;
        }) |_| {}
    }
    try testing.expectEqual(@as(usize, 0), bad);
}
