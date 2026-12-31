//! Finds the coverage counter increments in a function, and which counter each
//! one adds to.
//!
//! The compiler's table gives a code address for every counter, but the
//! optimiser can move the increment away from it: it merges two increments
//! into one that picks its counter at run time, or the table names the success
//! path for the increments of the error exits. The counter values stay right,
//! so zig-cov reads them twice: by the address the table names, and by the
//! code that increments them. The second reading never shows that a line ran:
//! a line the first calls missed and the second run is left not settled.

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
    /// The instruction serves several paths, each with its own counter.
    merged: bool = false,
};

/// Whether the instructions of `f` from `start` to `end` only count, or jump
/// within `f`: a counter increment, with what sets up the registers it uses, a
/// constant put in a register, a copy of one register to another, and an
/// unconditional jump, which also ends the range. Paths that join need such
/// code whatever the statements on them do, so the source line it carries can
/// be any that was compiled just before it.
pub fn onlyCounts(arch: binary.Arch, f: binary.Function, start: u64, end: u64) bool {
    var at: usize = @intCast(start - f.addr);
    const stop: usize = @intCast(@min(end - f.addr, f.code.len));
    // Registers given a sum here that no increment has used yet.
    var unused: u32 = 0;
    while (at < stop) {
        const pc = f.addr + at;
        if (arch == .aarch64) if (aarch64.incrementLoop(f.code[at..stop])) |base| {
            unused &= ~bit(base);
            at += 16;
            continue;
        };
        const insn: Insn = switch (arch) {
            .aarch64 => if (stop - at < 4) .invalid else aarch64.decode(std.mem.readInt(u32, f.code[at..][0..4], .little), pc),
            .x86_64 => x86_64.decode(f.code[at..stop], pc),
        };
        switch (insn.kind) {
            .jump => return unused == 0 and insn.target -% f.addr < f.code.len,
            .normal => {},
            else => return false,
        }
        const code = f.code[at..][0..insn.len];
        at += insn.len;
        switch (arch) {
            .aarch64 => {
                const w = std.mem.readInt(u32, code[0..4], .little);
                if (aarch64.isByteAtomicAdd(w)) {
                    unused &= ~bit(@truncate(w >> 5));
                    continue;
                }
                // MOVN, MOVZ and MOVK.
                if (w & 0x1F80_0000 == 0x1280_0000) continue;
            },
            .x86_64 => if (x86_64.increment(code, pc)) |a| {
                if (a.base) |r| unused &= ~bit(r);
                continue;
            },
        }
        const effect: Effect = switch (arch) {
            .aarch64 => aarch64.effect(std.mem.readInt(u32, code[0..4], .little), pc),
            .x86_64 => x86_64.effect(code, pc),
        };
        const set = effect.set orelse {
            const copy = switch (arch) {
                .aarch64 => aarch64.isCopy(std.mem.readInt(u32, code[0..4], .little)),
                .x86_64 => x86_64.isCopy(code),
            };
            if (copy) continue;
            return false;
        };
        const from = set.from orelse continue;
        if (set.value == 0 and unused & bit(from) == 0) continue;
        unused = (unused & ~bit(from)) | bit(set.reg);
    }
    return unused == 0;
}

fn bit(r: u5) u32 {
    return @as(u32, 1) << r;
}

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
                const base: ?u64 = if (a.base) |r| regs[r] else 0;
                if (base) |v| {
                    try s.list.append(s.arena, .{ .block = s.block, .target = v +% a.offset });
                } else {
                    const untouched = written.* & (@as(u32, 1) << a.base.?) == 0;
                    if (!untouched or !try s.chosenBefore(a.base.?, a.offset))
                        try s.list.append(s.arena, .{ .block = s.block, .target = null, .merged = true });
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

const testing = std.testing;

fn expectOnlyCounts(want: bool, arch: binary.Arch, code: []const u8) !void {
    const f: binary.Function = .{ .addr = 0x1000, .code = code };
    try testing.expectEqual(want, onlyCounts(arch, f, 0x1000, 0x1000 + code.len));
}

test "onlyCounts: AArch64" {
    const ldaddb: u32 = 0x3828_0149; // ldaddb w8, w9, [x10]
    const add: u32 = 0x9100_092A; // add x10, x9, #2
    const one: u32 = 0x5280_0028; // mov w8, #1
    const copy: u32 = 0xAA04_03E3; // mov x3, x4
    const load: u32 = 0xF940_00A9; // ldr x9, [x5]
    const back: u32 = 0x17FF_FFFF; // b #-4
    const away: u32 = 0x1400_0400; // b past the end of the function: a tail call
    for ([_]struct { bool, []const u32 }{
        .{ true, &.{ldaddb} },
        .{ true, &.{ add, ldaddb } },
        .{ true, &.{ add, one, ldaddb, copy, back } },
        .{ true, &.{copy} },
        // mov v2.16b, v1.16b and fmov d2, d1, not orr v2.16b, v1.16b, v0.16b
        .{ true, &.{ 0x4EA1_1C22, 0x1E60_4022 } },
        .{ false, &.{0x4EA0_1C22} },
        // mov w9, w10 and mov v2.8b, v1.8b
        .{ true, &.{ 0x2A0A_03E9, 0x0EA1_1C22, ldaddb } },
        // Nothing after a jump belongs to it.
        .{ true, &.{ copy, back, load } },
        .{ true, &.{ one, back } },
        // A sum that no increment uses is a value.
        .{ false, &.{add} },
        .{ false, &.{ add, one, back } },
        .{ false, &.{ ldaddb, load } },
        .{ false, &.{away} },
        // The increment without LSE atomics: a loop until the store succeeds.
        .{ true, &.{ 0x085F_7D49, 0x1100_0529, 0x080B_7D49, 0x35FF_FFAB, copy, back } },
        // The same, adding 2.
        .{ false, &.{ 0x085F_7D49, 0x1100_0929, 0x080B_7D49, 0x35FF_FFAB } },
    }) |case| {
        const want, const words = case;
        var code: [6 * 4]u8 = undefined;
        for (words, 0..) |w, i| std.mem.writeInt(u32, code[i * 4 ..][0..4], w, .little);
        try expectOnlyCounts(want, .aarch64, code[0 .. words.len * 4]);
    }
}

test "onlyCounts: x86-64" {
    const count = "\xF0\x80\x01\x01"; // lock add byte ptr [rcx], 1
    const lea = "\x48\x8D\x0D\x10\x00\x00\x00"; // lea rcx, [rip + 0x10]
    const copy = "\x48\x89\xC8"; // mov rax, rcx
    const load = "\x48\x8B\x01"; // mov rax, [rcx]
    const back = "\xEB\xFE"; // jmp to itself
    const away = "\xE9\x00\x10\x00\x00"; // jmp past the end of the function
    try expectOnlyCounts(true, .x86_64, count);
    try expectOnlyCounts(true, .x86_64, lea ++ count ++ copy ++ back);
    try expectOnlyCounts(true, .x86_64, back ++ load);
    for ([_][]const u8{
        "\x89\xC8", // mov eax, ecx
        "\x44\x8B\xC1", // mov r8d, ecx
        "\x0F\x28\xC1", // movaps xmm0, xmm1
        "\x66\x0F\x6F\xC1", // movdqa xmm0, xmm1
        "\xC5\xF8\x28\xC1", // vmovaps xmm0, xmm1
        "\xC4\xC1\x78\x28\xC0", // vmovaps xmm0, xmm8
        "\x62\xF1\x7C\x48\x28\xC1", // vmovaps zmm0, zmm1
    }) |code| try expectOnlyCounts(true, .x86_64, code);
    for ([_][]const u8{
        "\x8B\x01", // mov eax, [rcx]
        "\x31\xC0", // xor eax, eax
        "\x0F\x28\x01", // movaps xmm0, [rcx]
        "\xC5\xF8\x28\x01", // vmovaps xmm0, [rcx]
        "\xC5\xF0\x58\xC2", // vaddps xmm0, xmm1, xmm2
        "\x62\xF1\x7C\x49\x28\xC1", // vmovaps zmm0 {k1}, zmm1
    }) |code| try expectOnlyCounts(false, .x86_64, code);
    try expectOnlyCounts(true, .x86_64, "\xB9\x05\x00\x00\x00"); // mov ecx, 5
    try expectOnlyCounts(false, .x86_64, "\x48\x8D\x41\x05"); // lea rax, [rcx + 5]
    try expectOnlyCounts(false, .x86_64, count ++ load);
    try expectOnlyCounts(false, .x86_64, away);
}
