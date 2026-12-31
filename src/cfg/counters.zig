//! Finds the coverage counter increments in a function, and which counter each
//! one adds to.
//!
//! The compiler's table gives a code address for every counter, but the
//! optimiser can move the increment away from it: it merges two increments
//! into one that picks its counter at run time, or the table names the success
//! path for the increments of the error exits. The counter
//! values stay right, so zig-cov reads them twice: by the address the table
//! names, and by the code that increments them. The second reading only turns
//! lines the first calls missed into run ones.

const std = @import("std");
const Insn = @import("insn.zig").Insn;
const Effect = @import("insn.zig").Effect;
const binary = @import("binary.zig");
const aarch64 = @import("aarch64.zig");
const x86_64 = @import("x86_64.zig");

/// A block that adds to a counter.
pub const Increment = struct {
    block: u32,
    /// Address of the byte it adds to, or null when that cannot be told from
    /// the code.
    target: ?u64,
    /// With no `target`: the bytes it may add to, as far as they are known.
    among: Values = .unknown,
    /// Running the block adds to `target`. False when the block picks among
    /// several counters, so that it may add to another one instead.
    always: bool = true,
    /// The instruction serves several paths, each with its own counter.
    merged: bool = false,

    /// Whether this may add to `counter` without `target` saying so.
    pub fn mayHide(self: Increment, counter: u64) bool {
        if (self.target != null) return false;
        const known = self.among.slice();
        return known.len == 0 or std.mem.indexOfScalar(u64, known, counter) != null;
    }
};

/// The constants a register can hold, of which paths and conditional moves pick
/// one.
const Values = struct {
    /// Sorted, and zero past `len`, so that equal sets compare equal.
    list: [8]u64 = @splat(0),
    /// None means that it can hold anything.
    len: u8 = 0,

    const unknown: Values = .{};

    fn slice(self: *const Values) []const u64 {
        return self.list[0..self.len];
    }

    /// The value, when there is only one it can be.
    fn only(self: Values) ?u64 {
        return if (self.len == 1) self.list[0] else null;
    }

    /// Adds `value`, or returns false when there is no room for it.
    fn insert(self: *Values, value: u64) bool {
        const at = std.sort.lowerBound(u64, self.slice(), value, struct {
            fn order(v: u64, item: u64) std.math.Order {
                return std.math.order(v, item);
            }
        }.order);
        if (at < self.len and self.list[at] == value) return true;
        if (self.len == self.list.len) return false;
        @memmove(self.list[at + 1 .. self.len + 1], self.list[at..self.len]);
        self.list[at] = value;
        self.len += 1;
        return true;
    }

    /// Either of two registers' values.
    fn either(a: Values, b: Values) Values {
        if (a.len == 0 or b.len == 0) return .unknown;
        var all = a;
        for (b.slice()) |v| if (!all.insert(v)) return .unknown;
        return all;
    }

    fn plus(self: Values, offset: u64) Values {
        var sum: Values = .{};
        for (self.slice()) |v| _ = sum.insert(v +% offset);
        return sum;
    }
};

/// What each register can hold.
const Regs = [32]Values;

/// Every increment in `f`, in address order. `block_of` gives the block of
/// each instruction. At the start of a block a register can hold what any
/// predecessor leaves in it.
pub fn find(
    arena: std.mem.Allocator,
    arch: binary.Arch,
    f: binary.Function,
    addrs: []const u64,
    insns: []const Insn,
    block_of: []const u32,
    preds: []const std.ArrayList(u32),
    succs: []const std.ArrayList(u32),
    /// Per block: entered from places the graph does not show.
    unknown_entry: []const bool,
) std.mem.Allocator.Error![]Increment {
    const nb = preds.len;
    const firsts = try arena.alloc(u32, nb + 1);
    for (0..insns.len) |i| {
        if (i == 0 or block_of[i] != block_of[i - 1]) firsts[block_of[i]] = @intCast(i);
    }
    firsts[nb] = @intCast(insns.len);

    // The registers each block leaves behind; null until it has been walked.
    const out = try arena.alloc(?Regs, nb);
    @memset(out, null);
    var found: std.ArrayList(Increment) = .empty;
    // The registers each block may change.
    const written = try arena.alloc(u32, nb);
    @memset(written, 0);

    // Blocks not walked yet are left out of what reaches a block, so the
    // values a register can hold only ever grow in number, up to unknown, and
    // this settles.
    var changed = true;
    while (changed) {
        changed = false;
        for (0..nb) |b| {
            var regs = entryState(@intCast(b), out, preds[b].items, unknown_entry[b]) orelse continue;
            try walk(arch, f, addrs, insns, firsts[b], firsts[b + 1], &regs, &written[b], null);
            if (out[b] == null or !std.meta.eql(out[b].?, regs)) {
                out[b] = regs;
                changed = true;
            }
        }
    }
    const graph: Graph = .{ .out = out, .written = written, .preds = preds, .succs = succs, .unknown_entry = unknown_entry };
    for (0..nb) |b| {
        var regs = entryState(@intCast(b), out, preds[b].items, unknown_entry[b]) orelse @as(Regs, @splat(.unknown));
        var before: u32 = 0;
        try walk(arch, f, addrs, insns, firsts[b], firsts[b + 1], &regs, &before, .{
            .arena = arena,
            .list = &found,
            .block = @intCast(b),
            .graph = graph,
        });
    }
    return found.items;
}

/// The registers on entry to block `b`, or null when nothing that reaches it
/// has been walked.
fn entryState(b: u32, out: []const ?Regs, preds: []const u32, unknown: bool) ?Regs {
    if (b == 0 or unknown) return @as(Regs, @splat(.unknown));
    var regs: ?Regs = null;
    for (preds) |p| {
        const from = out[p] orelse continue;
        if (regs) |*r| {
            for (r, from) |*mine, theirs| mine.* = mine.either(theirs);
        } else regs = from;
    }
    return regs;
}

const Graph = struct {
    out: []const ?Regs,
    written: []const u32,
    preds: []const std.ArrayList(u32),
    succs: []const std.ArrayList(u32),
    unknown_entry: []const bool,
};

const Sink = struct {
    arena: std.mem.Allocator,
    list: *std.ArrayList(Increment),
    block: u32,
    graph: Graph,

    /// The increment in `block` adds to what `reg` held on entry, which the
    /// paths into it disagree on: the optimiser merged their increments into
    /// one. Each path's own block stands for its increment when it leads
    /// nowhere else. Returns false when some path's counter cannot be told.
    fn chosenBefore(s: Sink, reg: u5, offset: u64) std.mem.Allocator.Error!bool {
        const g = s.graph;
        var todo: std.ArrayList(u32) = .empty;
        var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
        const start = s.list.items.len;
        var from = s.block;
        while (true) {
            if (from == 0 or g.unknown_entry[from]) break;
            for (g.preds[from].items) |p| {
                if ((try seen.getOrPut(s.arena, p)).found_existing) continue;
                const regs = g.out[p] orelse continue; // never reached
                const only = g.succs[p].items.len == 1;
                if (regs[reg].only()) |v| {
                    try s.list.append(s.arena, .{
                        .block = if (only) p else s.block,
                        .target = v +% offset,
                        .always = only,
                        .merged = true,
                    });
                } else if (only and g.written[p] & (@as(u32, 1) << reg) == 0) {
                    try todo.append(s.arena, p);
                } else {
                    s.list.shrinkRetainingCapacity(start);
                    return false;
                }
            }
            from = todo.pop() orelse return s.list.items.len > start;
        }
        s.list.shrinkRetainingCapacity(start);
        return false;
    }
};

fn walk(
    arch: binary.Arch,
    f: binary.Function,
    addrs: []const u64,
    insns: []const Insn,
    first: usize,
    end: usize,
    regs: *Regs,
    /// Gains the registers changed.
    written: *u32,
    sink: ?Sink,
) std.mem.Allocator.Error!void {
    for (first..end) |i| {
        const at: usize = @intCast(addrs[i] - f.addr);
        const code = f.code[at..][0..insns[i].len];
        const effect: Effect = switch (arch) {
            .aarch64 => aarch64.effect(std.mem.readInt(u32, code[0..4], .little), addrs[i]),
            .x86_64 => x86_64.effect(code, addrs[i]),
        };
        if (sink) |s| {
            const byte: ?Effect.Address = switch (arch) {
                .aarch64 => aarch64.increment(f.code[at..]),
                .x86_64 => x86_64.increment(code, addrs[i]),
            };
            if (byte) |a| {
                const base: ?u64 = if (a.base) |r| regs[r].only() else 0;
                if (base) |v| {
                    try s.list.append(s.arena, .{ .block = s.block, .target = v +% a.offset });
                } else {
                    const untouched = written.* & (@as(u32, 1) << a.base.?) == 0;
                    if (!untouched or !try s.chosenBefore(a.base.?, a.offset))
                        try s.list.append(s.arena, .{ .block = s.block, .target = null, .among = regs[a.base.?].plus(a.offset), .merged = true });
                }
            }
        }
        const value: Values = if (effect.set) |set| blk: {
            const base: Values = if (set.from) |r| regs[r] else .{ .list = @splat(0), .len = 1 };
            break :blk base.plus(set.value);
        } else if (effect.choose) |c| regs[c.from[0]].either(regs[c.from[1]]) else .unknown;
        for (regs, 0..) |*r, n| {
            if (effect.kill & (@as(u32, 1) << @intCast(n)) != 0) r.* = .unknown;
        }
        written.* |= effect.kill;
        if (effect.set) |set| {
            regs[set.reg] = value;
            written.* |= @as(u32, 1) << set.reg;
        } else if (effect.choose) |c| regs[c.reg] = value;
    }
}

test "the values a register can hold" {
    const t = std.testing;
    var few: Values = .unknown;
    for ([_]u64{ 3, 1, 3 }) |v| try t.expect(few.insert(v));
    try t.expectEqualSlices(u64, &.{ 1, 3 }, few.slice());
    try t.expectEqual(null, few.only());
    try t.expectEqualSlices(u64, &.{ 11, 13 }, few.plus(10).slice());
    // Order does not matter, and past the largest address it wraps.
    try t.expectEqual(few.plus(10).plus(std.math.maxInt(u64) - 9), few);
    try t.expectEqual(few.either(few.plus(1)), few.plus(1).either(few));
    try t.expectEqual(Values.unknown, few.either(.unknown));
    // More than there is room for could be anything.
    var many: Values = .unknown;
    for (0..many.list.len) |v| try t.expect(many.insert(v));
    try t.expectEqual(many, many.either(few));
    try t.expectEqual(Values.unknown, many.either(few.plus(100)));
    const any: Increment = .{ .block = 0, .target = null };
    try t.expect(any.mayHide(2));
    const some: Increment = .{ .block = 0, .target = null, .among = few };
    try t.expect(some.mayHide(3) and !some.mayHide(2));
}
