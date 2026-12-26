//! AArch64 branch decoding. Every instruction is four bytes, so only the
//! branch encodings need recognising; anything else falls through.

const std = @import("std");
const Insn = @import("insn.zig").Insn;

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
