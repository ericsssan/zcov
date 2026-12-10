//! x86-64 instruction length and branch decoding.
//!
//! Instructions vary in length, so walking a function means sizing every one of
//! them: prefixes, REX/VEX/EVEX, opcode, ModRM/SIB, displacement and immediate.
//! Only the branch opcodes are understood beyond their length. Anything this
//! cannot size returns `Insn.invalid`, and the caller then leaves the function
//! to the address-order fallback rather than guessing.

const std = @import("std");
const Insn = @import("insn.zig").Insn;

/// Decode the instruction at the start of `code`, located at address `pc`.
pub fn decode(code: []const u8, pc: u64) Insn {
    const r = decodeRaw(code);
    if (r.len == 0) return .invalid;
    var insn: Insn = .{ .len = r.len, .kind = r.kind };
    switch (r.kind) {
        .call, .jump, .cond_jump => {
            // Relative to the end of the instruction.
            insn.target = @bitCast(@as(i64, @bitCast(pc +% r.len)) +% r.rel);
        },
        else => {},
    }
    return insn;
}

/// Length, kind and (for direct branches) relative displacement.
const Raw = struct {
    len: u8,
    kind: Insn.Kind,
    rel: i64 = 0,

    const invalid: Raw = .{ .len = 0, .kind = .invalid };
};

fn decodeRaw(code: []const u8) Raw {
    var i: usize = 0;
    var opsize16 = false;
    var addr32 = false;
    var rex_w = false;

    // Legacy prefixes, any order, at most 14 bytes in total.
    while (i < code.len and i < 14) : (i += 1) {
        switch (code[i]) {
            0x66 => opsize16 = true,
            0x67 => addr32 = true,
            0xF0, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65 => {},
            else => break,
        }
    }
    if (i >= code.len) return .invalid;

    // REX must come last, immediately before the opcode.
    if (code[i] & 0xF0 == 0x40) {
        rex_w = code[i] & 0x08 != 0;
        i += 1;
        if (i >= code.len) return .invalid;
    }

    const op = code[i];
    i += 1;

    // VEX and EVEX: an implied opcode map, then opcode and ModRM.
    if (op == 0xC5 or op == 0xC4 or op == 0x62) {
        const payload: usize = switch (op) {
            0xC5 => 1,
            0xC4 => 2,
            else => 3,
        };
        if (i + payload + 1 >= code.len) return .invalid;
        const map: u8 = switch (op) {
            0xC5 => 1,
            0xC4 => code[i] & 0x1F,
            else => code[i] & 0x07,
        };
        i += payload;
        const vop = code[i];
        i += 1;
        // vzeroupper / vzeroall are the only VEX instructions without ModRM.
        if (op != 0x62 and map == 1 and vop == 0x77) return finish(code, i, 0, .normal, 0);
        const imm: usize = if (map == 3 or (map == 1 and hasImm8Map1(vop))) 1 else 0;
        return modrmThen(code, i, addr32, imm);
    }

    if (op == 0x0F) {
        if (i >= code.len) return .invalid;
        const op2 = code[i];
        i += 1;
        switch (op2) {
            0x38 => {
                i += 1; // third opcode byte
                return modrmThen(code, i, addr32, 0);
            },
            0x3A => {
                i += 1;
                return modrmThen(code, i, addr32, 1);
            },
            0x80...0x8F => {
                if (i + 4 > code.len) return .invalid;
                const rel = std.mem.readInt(i32, code[i..][0..4], .little);
                return finish(code, i, 4, .cond_jump, rel);
            },
            0x0B => return finish(code, i, 0, .trap, 0), // ud2
            0xB9, 0xFF => return modrmKind(code, i, addr32, 0, .trap), // ud1, ud0
            0x05, 0x06, 0x07, 0x08, 0x09, 0x0E, 0x30...0x35, 0x37, 0x77, 0xA0, 0xA1, 0xA2, 0xA8, 0xA9, 0xAA, 0xC8...0xCF => return finish(code, i, 0, .normal, 0),
            0x0F => return modrmThen(code, i, addr32, 1), // 3DNow!
            0x70...0x73, 0xA4, 0xAC, 0xBA, 0xC2, 0xC4, 0xC5, 0xC6 => return modrmThen(code, i, addr32, 1),
            0x04, 0x0A, 0x0C, 0x24...0x27, 0x36, 0x39, 0x3B...0x3F, 0x7A, 0x7B => return .invalid,
            else => return modrmThen(code, i, addr32, 0),
        }
    }

    const imm_z: usize = if (opsize16) 2 else 4; // 16/32-bit immediate
    switch (op) {
        // ALU ops: r/m forms, then AL/eAX immediate forms.
        0x00...0x03, 0x08...0x0B, 0x10...0x13, 0x18...0x1B, 0x20...0x23, 0x28...0x2B, 0x30...0x33, 0x38...0x3B => return modrmThen(code, i, addr32, 0),
        0x04, 0x0C, 0x14, 0x1C, 0x24, 0x2C, 0x34, 0x3C => return finish(code, i, 1, .normal, 0),
        0x05, 0x0D, 0x15, 0x1D, 0x25, 0x2D, 0x35, 0x3D => return finish(code, i, imm_z, .normal, 0),
        0x50...0x5F, 0x90...0x99, 0x9B...0x9F, 0xA4...0xA7, 0xAA...0xAF, 0xC9, 0xCF, 0xD7, 0xEC...0xEF, 0xF1, 0xF5, 0xF8...0xFD, 0x6C...0x6F => return finish(code, i, 0, .normal, 0),
        0x63, 0x84...0x8F, // 8F: pop r/m (AMD XOP is not supported)
        0xD0...0xD3, 0xD8...0xDF, 0xFE => return modrmThen(code, i, addr32, 0),
        0x68 => return finish(code, i, imm_z, .normal, 0),
        0x6A, 0xA8, 0xB0...0xB7, 0xCD, 0xE4...0xE7 => return finish(code, i, 1, .normal, 0),
        0x69, 0x81, 0xC7 => return modrmThen(code, i, addr32, imm_z),
        0x6B, 0x80, 0x83, 0xC0, 0xC1, 0xC6 => return modrmThen(code, i, addr32, 1),
        0x70...0x7F, 0xE0...0xE3 => {
            if (i >= code.len) return .invalid;
            const rel: i8 = @bitCast(code[i]);
            return finish(code, i, 1, .cond_jump, rel);
        },
        0xEB => {
            if (i >= code.len) return .invalid;
            const rel: i8 = @bitCast(code[i]);
            return finish(code, i, 1, .jump, rel);
        },
        0xE8, 0xE9 => {
            if (i + 4 > code.len) return .invalid;
            const rel = std.mem.readInt(i32, code[i..][0..4], .little);
            return finish(code, i, 4, if (op == 0xE8) .call else .jump, rel);
        },
        0xA0...0xA3 => return finish(code, i, if (addr32) 4 else 8, .normal, 0), // mov moffs
        0xA9 => return finish(code, i, imm_z, .normal, 0),
        0xB8...0xBF => return finish(code, i, if (rex_w) 8 else imm_z, .normal, 0),
        0xC2 => return finish(code, i, 2, .ret, 0),
        0xC3 => return finish(code, i, 0, .ret, 0),
        0xCA => return finish(code, i, 2, .ret, 0),
        0xCB => return finish(code, i, 0, .ret, 0),
        0xC8 => return finish(code, i, 3, .normal, 0),
        0xCC, 0xF4 => return finish(code, i, 0, .trap, 0), // int3, hlt
        0xF6, 0xF7 => {
            // TEST r/m, imm is /0 (and /1); the other forms take no immediate.
            if (i >= code.len) return .invalid;
            const reg = (code[i] >> 3) & 7;
            const imm: usize = if (reg > 1) 0 else if (op == 0xF6) 1 else imm_z;
            return modrmThen(code, i, addr32, imm);
        },
        0xFF => {
            if (i >= code.len) return .invalid;
            return switch ((code[i] >> 3) & 7) {
                4, 5 => modrmKind(code, i, addr32, 0, .indirect_jump), // jmp r/m
                else => modrmThen(code, i, addr32, 0), // inc, dec, call r/m, push
            };
        },
        else => return .invalid, // invalid in 64-bit mode, or a prefix out of place
    }
}

/// `lock inc byte [m]` or `lock add byte [m], 1`: the atomic byte add that
/// Zig's coverage counters compile to.
pub fn isByteAtomicAdd(code: []const u8) bool {
    var i: usize = 0;
    var lock = false;
    while (i < code.len and i < 14) : (i += 1) {
        switch (code[i]) {
            0xF0 => lock = true,
            0x66, 0x67, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65 => {},
            else => break,
        }
    }
    if (!lock or i >= code.len) return false;
    if (code[i] & 0xF0 == 0x40) i += 1; // REX
    if (i + 1 >= code.len) return false;
    const reg = (code[i + 1] >> 3) & 7;
    return switch (code[i]) {
        0xFE => reg == 0,
        0x80 => reg == 0,
        else => false,
    };
}

/// Opcodes in the 0F map that take an 8-bit immediate when VEX/EVEX encoded.
fn hasImm8Map1(op: u8) bool {
    return switch (op) {
        0x70...0x73, 0xC2, 0xC4, 0xC5, 0xC6 => true,
        else => false,
    };
}

fn modrmThen(code: []const u8, i: usize, addr32: bool, imm: usize) Raw {
    return modrmKind(code, i, addr32, imm, .normal);
}

/// Size a ModRM operand starting at `code[i]`, followed by `imm` bytes.
fn modrmKind(code: []const u8, start: usize, addr32: bool, imm: usize, kind: Insn.Kind) Raw {
    _ = addr32; // 32- and 64-bit addressing share the same ModRM layout
    var i = start;
    if (i >= code.len) return .invalid;
    const modrm = code[i];
    i += 1;
    const mod = modrm >> 6;
    const rm = modrm & 7;
    var disp: usize = switch (mod) {
        0 => if (rm == 5) 4 else 0, // RIP-relative
        1 => 1,
        2 => 4,
        else => 0,
    };
    if (mod != 3 and rm == 4) {
        if (i >= code.len) return .invalid;
        const sib = code[i];
        i += 1;
        if (mod == 0 and sib & 7 == 5) disp = 4; // no base register
    }
    return finish(code, i, disp + imm, kind, 0);
}

/// Complete an instruction whose fixed fields end at `i`, with `tail` more
/// bytes of displacement/immediate. Branch targets are relative to the end.
fn finish(code: []const u8, i: usize, tail: usize, kind: Insn.Kind, rel: i64) Raw {
    const len = i + tail;
    if (len > code.len or len > 15) return .invalid;
    return .{ .len = @intCast(len), .kind = kind, .rel = rel };
}
