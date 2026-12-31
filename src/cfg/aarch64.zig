//! AArch64 branch decoding. Every instruction is four bytes, so only the
//! branch encodings need recognising; anything else falls through.

const std = @import("std");
const Insn = @import("insn.zig").Insn;
const Effect = @import("insn.zig").Effect;

/// Classify the little-endian instruction word `w` found at address `pc`.
pub fn decode(w: u32, pc: u64) Insn {
    // B / BL: imm26, word offset.
    if (w & 0x7C00_0000 == 0x1400_0000) {
        const target = offset(pc, w & 0x03FF_FFFF, 26);
        return .{ .len = 4, .kind = if (w & 0x8000_0000 != 0) .call else .jump, .target = target };
    }
    // B.cond and BC.cond: imm19. Condition 0b111x means "always".
    if (w & 0xFF00_0000 == 0x5400_0000) {
        const target = offset(pc, (w >> 5) & 0x7_FFFF, 19);
        const always = (w & 0xE) == 0xE;
        return .{ .len = 4, .kind = if (always) .jump else .cond_jump, .target = target };
    }
    // CBZ / CBNZ: imm19.
    if (w & 0x7E00_0000 == 0x3400_0000) {
        return .{ .len = 4, .kind = .cond_jump, .target = offset(pc, (w >> 5) & 0x7_FFFF, 19) };
    }
    // TBZ / TBNZ: imm14.
    if (w & 0x7E00_0000 == 0x3600_0000) {
        return .{ .len = 4, .kind = .cond_jump, .target = offset(pc, (w >> 5) & 0x3FFF, 14) };
    }
    // Branch to register: BR, BLR, RET, ERET and their pointer-authenticated
    // forms. The opc field (bits 21-24) tells them apart.
    if (w & 0xFE00_0000 == 0xD600_0000) {
        return switch ((w >> 21) & 0xF) {
            // BR, BRAAZ, BRABZ; and BRAA, BRAB (opc 8: the arm64e forms
            // that take the modifier in a register).
            0, 8 => .{ .len = 4, .kind = .indirect_jump },
            1, 9 => .{ .len = 4, .kind = .normal }, // BLR and BLRAA etc.: indirect calls
            2, 4, 5 => .{ .len = 4, .kind = .ret }, // RET, ERET, DRPS
            else => .{ .len = 4, .kind = .normal },
        };
    }
    // BRK, HLT, and the permanently undefined UDF.
    if (w & 0xFFE0_001F == 0xD420_0000) return .{ .len = 4, .kind = .trap };
    if (w & 0xFFE0_001F == 0xD440_0000) return .{ .len = 4, .kind = .trap };
    if (w & 0xFFFF_0000 == 0x0000_0000) return .{ .len = 4, .kind = .trap };
    return .{ .len = 4, .kind = .normal };
}

/// LDADDB, LDADDAB, LDADDLB, LDADDALB (and STADDB, their alias): the atomic
/// byte add that Zig's coverage counters compile to when LSE is available.
pub fn isByteAtomicAdd(w: u32) bool {
    return w & 0xFF20_FC00 == 0x3820_0000;
}

/// Registers a call may change: x0 to x18, and the link register.
const call_clobbered: u32 = 0x4007_FFFF;

/// How the instruction at `pc` changes the registers.
pub fn effect(w: u32, pc: u64) Effect {
    const rd: u5 = @truncate(w);
    const rn: u5 = @truncate(w >> 5);
    // BL and BLR.
    if (w & 0xFC00_0000 == 0x9400_0000 or isIndirectCall(w)) return .{ .kill = call_clobbered };
    // Other branches and traps write nothing.
    if (decode(w, pc).kind != .normal) return .{};
    var kill = bit(rd);
    // ADR Xd and ADRP Xd. The linker turns an ADRP and ADD into the former
    // when the address is near enough.
    if (w & 0x1F00_0000 == 0x1000_0000) {
        const imm: u21 = @truncate((((w >> 5) & 0x7_FFFF) << 2) | ((w >> 29) & 3));
        const off: i64 = @as(i21, @bitCast(imm));
        const value = if (w & 0x8000_0000 == 0)
            pc +% @as(u64, @bitCast(off))
        else
            (pc & ~@as(u64, 0xFFF)) +% @as(u64, @bitCast(off * 4096));
        return .{ .kill = kill, .set = .{ .reg = rd, .value = value } };
    }
    // ADD Xd, Xn, #imm{, LSL #12}. Register 31 is SP here.
    if (w & 0xFF80_0000 == 0x9100_0000 and rn != 31) {
        const imm: u64 = (w >> 10) & 0xFFF;
        return .{ .kill = kill, .set = .{ .reg = rd, .from = rn, .value = if (w & 0x0040_0000 != 0) imm << 12 else imm } };
    }
    // MOV Xd, Xm
    if (w & 0xFFE0_FFE0 == 0xAA00_03E0) {
        const rm: u5 = @truncate(w >> 16);
        if (rm != 31) return .{ .kill = kill, .set = .{ .reg = rd, .from = rm, .value = 0 } };
    }
    // Loads and stores.
    if (w & 0x0A00_0000 == 0x0800_0000) {
        // Pairs: a second register, and writeback to the base.
        if (w & 0x3A00_0000 == 0x2800_0000) {
            const load = w & 0x0040_0000 != 0;
            kill = if (load) bit(rd) | bit(@truncate(w >> 10)) else 0;
            if (w & 0x0080_0000 != 0) kill |= bit(rn);
        } else if (w & 0x3B00_0000 == 0x3900_0000) {
            // Unsigned offset: a plain store writes no register.
            if (w & 0x00C0_0000 == 0) kill = 0;
        } else if (w & 0x3B20_0000 == 0x3800_0000) {
            if (w & 0x00C0_0000 == 0) kill = 0;
            if (w & 0x0000_0400 != 0) kill |= bit(rn); // pre or post index
        } else if (w & 0x3F00_0000 == 0x0800_0000) {
            // Exclusive: a store puts its status in Rs.
            kill |= bit(@truncate(w >> 16)) | bit(@truncate(w >> 10));
        } else if (w & 0xBF00_0000 == 0x0C00_0000 and w & 0x0080_0000 != 0) {
            kill |= bit(rn); // SIMD structure with post index
        }
    }
    return .{ .kill = kill };
}

fn bit(r: u5) u32 {
    return @as(u32, 1) << r;
}

/// The byte a coverage counter increment starting at `code` adds to: an LSE
/// `ldaddb`, or without LSE a load-exclusive followed by adding one, or, from
/// an unoptimised build, by comparing with the value the sum was made from.
pub fn increment(code: []const u8) ?Effect.Address {
    if (code.len < 4) return null;
    const w = std.mem.readInt(u32, code[0..4], .little);
    const base: u5 = @truncate(w >> 5);
    if (isByteAtomicAdd(w)) return .{ .base = base };
    // LDXRB and LDAXRB.
    if (w & 0xFFFF_7C00 != 0x085F_7C00 or code.len < 8) return null;
    const next = std.mem.readInt(u32, code[4..8], .little);
    const rt: u5 = @truncate(w);
    if (@as(u5, @truncate(next >> 5)) != rt) return null;
    const add_one = next & 0xFFFF_FC00 == 0x1100_0400;
    // CMP Wt, Wm, UXTB
    const compare = next & 0xFFE0_FC1F == 0x6B20_001F;
    return if (add_one or compare) .{ .base = base } else null;
}

/// The register with the address, when `code` starts with a whole increment as
/// an optimised build without LSE makes it, four instructions long: load
/// exclusive, add one, store exclusive, and back to the load if that failed.
pub fn incrementLoop(code: []const u8) ?u5 {
    if (code.len < 16) return null;
    const load = std.mem.readInt(u32, code[0..4], .little);
    const add = std.mem.readInt(u32, code[4..8], .little);
    const store = std.mem.readInt(u32, code[8..12], .little);
    const retry = std.mem.readInt(u32, code[12..16], .little);
    // LDXRB and LDAXRB, ADD Wd, Wn, #1, STXRB and STLXRB, CBNZ Ws, #-12.
    if (load & 0xFFFF_7C00 != 0x085F_7C00 or add & 0xFFFF_FC00 != 0x1100_0400) return null;
    if (store & 0xFFE0_7C00 != 0x0800_7C00 or retry & 0xFFFF_FFE0 != 0x35FF_FFA0) return null;
    const base: u5 = @truncate(load >> 5);
    if (@as(u5, @truncate(add >> 5)) != @as(u5, @truncate(load))) return null;
    if (@as(u5, @truncate(store)) != @as(u5, @truncate(add)) or @as(u5, @truncate(store >> 5)) != base) return null;
    return if (@as(u5, @truncate(retry)) == @as(u5, @truncate(store >> 16))) base else null;
}

/// A copy of one register to another that `effect` does not follow: the low
/// half of a general register, or a floating-point or vector register.
pub fn isCopy(w: u32) bool {
    // MOV Wd, Wm.
    if (w & 0xFFE0_FFE0 == 0x2A00_03E0) return true;
    // MOV Vd.8B, Vn.8B and MOV Vd.16B, Vn.16B are an ORR of a register with
    // itself.
    if (w & 0xBFE0_FC00 == 0x0EA0_1C00) return @as(u5, @truncate(w >> 5)) == @as(u5, @truncate(w >> 16));
    // FMOV Sd, Sn and FMOV Dd, Dn.
    return w & 0xFFBF_FC00 == 0x1E20_4000;
}

/// BLR, and its pointer-authenticated forms: a call through a register.
pub fn isIndirectCall(w: u32) bool {
    return w & 0xFE00_0000 == 0xD600_0000 and ((w >> 21) & 0xF == 1 or (w >> 21) & 0xF == 9);
}

/// `pc` plus a signed `bits`-wide word offset.
fn offset(pc: u64, imm: u32, comptime bits: u6) u64 {
    const shift: u6 = 32 - bits;
    const signed: i32 = @as(i32, @bitCast(imm << shift)) >> shift;
    const bytes: i64 = @as(i64, signed) * 4;
    return @bitCast(@as(i64, @bitCast(pc)) +% bytes);
}

const testing = std.testing;

test "direct branches and their targets" {
    // b #+8, bl #-4
    try testing.expectEqual(Insn{ .len = 4, .kind = .jump, .target = 0x1008 }, decode(0x1400_0002, 0x1000));
    try testing.expectEqual(Insn{ .len = 4, .kind = .call, .target = 0xFFC }, decode(0x97FF_FFFF, 0x1000));
    // b.eq #+0x18, b.al is unconditional
    try testing.expectEqual(Insn{ .len = 4, .kind = .cond_jump, .target = 0x1018 }, decode(0x5400_00C0, 0x1000));
    try testing.expectEqual(Insn.Kind.jump, decode(0x5400_00CE, 0x1000).kind);
    // cbnz w8, #+8 and tbnz w8, #0, #+0x4c (from a real Zig Debug build)
    try testing.expectEqual(Insn{ .len = 4, .kind = .cond_jump, .target = 0x100214b68 }, decode(0x3500_0048, 0x100214b60));
    try testing.expectEqual(Insn{ .len = 4, .kind = .cond_jump, .target = 0x100214c90 }, decode(0x3700_0268, 0x100214c44));
}

test "the coverage counter increment" {
    try testing.expect(isByteAtomicAdd(0x3828_0128)); // ldaddb w8, w8, [x9]
    try testing.expect(!isByteAtomicAdd(0xB828_0128)); // ldadd x8, x8, [x9]
    try testing.expect(!isByteAtomicAdd(0x3940_0128)); // ldrb w8, [x9]
}

test "register branches, returns and traps" {
    try testing.expectEqual(Insn.Kind.ret, decode(0xD65F_03C0, 0).kind); // ret
    try testing.expectEqual(Insn.Kind.indirect_jump, decode(0xD61F_0100, 0).kind); // br x8
    try testing.expectEqual(Insn.Kind.normal, decode(0xD63F_0100, 0).kind); // blr x8
    try testing.expect(isIndirectCall(0xD63F_0100)); // blr x8
    try testing.expect(isIndirectCall(0xD73F_0901)); // blraa x8, x1
    try testing.expect(!isIndirectCall(0xD61F_0100)); // br x8
    try testing.expectEqual(Insn.Kind.indirect_jump, decode(0xD71F_0901, 0).kind); // braa x8, x1
    try testing.expectEqual(Insn.Kind.indirect_jump, decode(0xD61F_091F, 0).kind); // braaz x8
    try testing.expectEqual(Insn.Kind.normal, decode(0xD73F_0901, 0).kind); // blraa x8, x1
    try testing.expectEqual(Insn.Kind.ret, decode(0xD65F_0BFF, 0).kind); // retaa
    try testing.expectEqual(Insn.Kind.trap, decode(0xD420_0020, 0).kind); // brk #1
    try testing.expectEqual(Insn.Kind.trap, decode(0x0000_0000, 0).kind); // udf #0
    try testing.expectEqual(Insn.Kind.normal, decode(0xD100_83FF, 0).kind); // sub sp, sp, #0x20
}

test "registers that lead to a counter" {
    // adrp x8, +2 pages; add x8, x8, #0xf01; mov x9, x8
    try testing.expectEqual(@as(u64, 0x12000), effect(0xD000_0008, 0x10004).set.?.value);
    try testing.expectEqual(@as(u64, 0xF01), effect(0x913C_0508, 0).set.?.value);
    try testing.expectEqual(@as(?u5, 8), effect(0xAA08_03E9, 0).set.?.from);
    // str x25, [sp, #16] and strb w9, [x8] write no register; a call does.
    try testing.expectEqual(@as(u32, 0), effect(0xF900_0BF9, 0).kill);
    try testing.expectEqual(@as(u32, 0), effect(0x3900_0109, 0).kill);
    try testing.expectEqual(call_clobbered, effect(0x9400_0001, 0).kill);
    // csel x9, x8, x10, eq
    try testing.expectEqual(@as(u32, 1 << 9), effect(0x9A8A_0109, 0).kill);
    // ldxrb w13, [x11]; add w14, w13, #1
    var pair: [8]u8 = undefined;
    std.mem.writeInt(u32, pair[0..4], 0x085F_7D6D, .little);
    std.mem.writeInt(u32, pair[4..8], 0x1100_05AE, .little);
    try testing.expectEqual(@as(?u5, 11), increment(&pair).?.base);
    std.mem.writeInt(u32, pair[0..4], 0x085F_FD68, .little); // ldaxrb w8, [x11]
    std.mem.writeInt(u32, pair[4..8], 0x6B29_011F, .little); // cmp w8, w9, uxtb
    try testing.expectEqual(@as(?u5, 11), increment(&pair).?.base);
    // adr x11, #0x10
    try testing.expectEqual(@as(u64, 0x1010), effect(0x1000_008B, 0x1000).set.?.value);
    std.mem.writeInt(u32, pair[0..4], 0x085F_7D6D, .little);
    std.mem.writeInt(u32, pair[4..8], 0x5100_05AE, .little); // sub: a lock
    try testing.expectEqual(@as(?Effect.Address, null), increment(&pair));
}
