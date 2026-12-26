//! Finds the coverage counter increments in a function, and which counter each
//! one adds to.
//!
//! The compiler's table gives a code address for every counter, but the
//! optimiser can move the increment away from it: it merges two increments
//! into one that picks its counter at run time, for instance. The counter
//! values stay right, so what a counter says is applied to the code that
//! increments it, not to the address the table names.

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
    /// Running the block adds to `target`. False when the block picks among
    /// several counters, so that it may add to another one instead.
    always: bool = true,
    /// The block holding the instruction, and its address. `block` differs
    /// when the increment is shared and stands for a path leading to it.
    site: u32,
    at: u64,
    /// The instruction serves several paths, each with its own counter.
    merged: bool = false,
};

/// Register values known to be constants.
const Regs = [32]?u64;

/// Every increment in `f`, in address order. `block_of` gives the block of
/// each instruction. A register holds a known value at the start of a block
/// only when every predecessor leaves that value in it.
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

    // Blocks not walked yet are left out of what reaches a block, so values
    // only ever go from known to unknown, and this settles.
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
        var regs = entryState(@intCast(b), out, preds[b].items, unknown_entry[b]) orelse @as(Regs, @splat(null));
        var before: u32 = 0;
        try walk(arch, f, addrs, insns, firsts[b], firsts[b + 1], &regs, &before, .{
            .arena = arena,
            .list = &found,
            .block = @intCast(b),
            .at = 0,
            .graph = graph,
        });
    }
    return found.items;
}

/// The registers on entry to block `b`, or null when nothing that reaches it
/// has been walked.
fn entryState(b: u32, out: []const ?Regs, preds: []const u32, unknown: bool) ?Regs {
    if (b == 0 or unknown) return @as(Regs, @splat(null));
    var regs: ?Regs = null;
    for (preds) |p| {
        const from = out[p] orelse continue;
        if (regs) |*r| {
            for (r, from) |*mine, theirs| {
                if (mine.* != theirs) mine.* = null;
            }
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
    /// Address of the increment being looked at.
    at: u64,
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
                if (regs[reg]) |v| {
                    try s.list.append(s.arena, .{
                        .block = if (only) p else s.block,
                        .target = v +% offset,
                        .always = only,
                        .site = s.block,
                        .at = s.at,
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
                var here = s;
                here.at = addrs[i];
                const base: ?u64 = if (a.base) |r| regs[r] else 0;
                if (base) |v| {
                    try s.list.append(s.arena, .{ .block = s.block, .target = v +% a.offset, .site = s.block, .at = here.at });
                } else {
                    const untouched = written.* & (@as(u32, 1) << a.base.?) == 0;
                    if (!untouched or !try here.chosenBefore(a.base.?, a.offset))
                        try s.list.append(s.arena, .{ .block = s.block, .target = null, .site = s.block, .at = here.at, .merged = true });
                }
            }
        }
        const value: ?u64 = if (effect.set) |set| blk: {
            const base: ?u64 = if (set.from) |r| regs[r] else 0;
            break :blk if (base) |v| v +% set.value else null;
        } else null;
        for (regs, 0..) |*r, n| {
            if (effect.kill & (@as(u32, 1) << @intCast(n)) != 0) r.* = null;
        }
        written.* |= effect.kill;
        if (effect.set) |set| {
            regs[set.reg] = value;
            written.* |= @as(u32, 1) << set.reg;
        }
    }
}
