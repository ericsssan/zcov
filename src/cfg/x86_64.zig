//! x86-64 instruction length and branch decoding.
//!
//! Instructions vary in length, so walking a function means sizing every one of
//! them: prefixes, REX/VEX/EVEX, opcode, ModRM/SIB, displacement and immediate.
//! Only the branch opcodes are understood beyond their length. Anything this
//! cannot size returns `Insn.invalid`, and the caller then leaves the function
//! to the address-order fallback rather than guessing.

const std = @import("std");
const Insn = @import("insn.zig").Insn;
const Effect = @import("insn.zig").Effect;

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
        if (i + payload >= code.len) return .invalid;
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
        0x63,
        0x84...0x8F, // 8F: pop r/m (AMD XOP is not supported)
        0xD0...0xD3,
        0xD8...0xDF,
        0xFE,
        => return modrmThen(code, i, addr32, 0),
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

/// A copy of one register to another, of any width: MOV, or MOVAPS, MOVAPD,
/// MOVDQA or MOVDQU, also in their VEX and unmasked EVEX forms.
pub fn isCopy(code: []const u8) bool {
    const p = Parts.of(code) orelse return false;
    if (p.map != 2) {
        if (p.at >= code.len or code[p.at] < 0xC0) return false;
        return if (p.map == 0) p.op >= 0x88 and p.op <= 0x8B else isVectorMove(p.op);
    }
    // The opcode and the ModRM after the prefix, whose map must be `0F`.
    const at: usize = switch (p.op) {
        0xC5 => p.at + 1,
        0xC4 => if (p.at < code.len and code[p.at] & 0x1F == 1) p.at + 2 else return false,
        0x62 => if (p.at + 2 < code.len and code[p.at] & 7 == 1 and code[p.at + 2] & 7 == 0) p.at + 3 else return false,
        else => return false,
    };
    return at + 1 < code.len and code[at + 1] >= 0xC0 and isVectorMove(code[at]);
}

fn isVectorMove(op: u8) bool {
    return switch (op) {
        0x28, 0x29, 0x6F, 0x7F => true,
        else => false,
    };
}

/// The parts of an instruction that say which registers it touches.
const Parts = struct {
    lock: bool = false,
    rex: u8 = 0,
    /// 0 for the one-byte opcodes, 1 for `0F`, 2 for anything else.
    map: u2 = 0,
    op: u8 = 0,
    /// Offset of the byte after the opcode.
    at: usize = 0,

    fn of(code: []const u8) ?Parts {
        var p: Parts = .{};
        var i: usize = 0;
        while (i < code.len) : (i += 1) switch (code[i]) {
            0xF0 => p.lock = true,
            0x66, 0x67, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65 => {},
            else => break,
        };
        if (i < code.len and code[i] & 0xF0 == 0x40) {
            p.rex = code[i];
            i += 1;
        }
        if (i >= code.len) return null;
        p.op = code[i];
        i += 1;
        if (p.op == 0x0F) {
            if (i >= code.len) return null;
            p.map = 1;
            p.op = code[i];
            i += 1;
            if (p.op == 0x38 or p.op == 0x3A) {
                p.map = 2;
                i += 1;
            }
        } else if (p.op == 0xC4 or p.op == 0xC5 or p.op == 0x62) p.map = 2;
        p.at = i;
        return p;
    }
};

/// Registers a call may change under the System V convention.
const call_clobbered: u32 = 0x0FC7;
const rax: u32 = 1 << 0;
const rcx: u32 = 1 << 1;
const rdx: u32 = 1 << 2;
const rsp: u32 = 1 << 4;
const rbp: u32 = 1 << 5;
const rsi: u32 = 1 << 6;
const rdi: u32 = 1 << 7;

fn bit(r: u4) u32 {
    return @as(u32, 1) << r;
}

fn disp32(code: []const u8, at: usize) ?u64 {
    if (at + 4 > code.len) return null;
    return @bitCast(@as(i64, std.mem.readInt(i32, code[at..][0..4], .little)));
}

/// The memory operand of the ModRM at `code[at]`, without an index register.
fn memory(code: []const u8, at: usize, rex: u8, pc: u64) ?Effect.Address {
    if (at >= code.len) return null;
    const modrm = code[at];
    const mod = modrm >> 6;
    var rm: u8 = modrm & 7;
    var i = at + 1;
    if (mod == 3) return null;
    if (rm == 4) {
        if (i >= code.len) return null;
        const sib = code[i];
        i += 1;
        // Only "no index".
        if ((sib >> 3) & 7 != 4 or rex & 2 != 0) return null;
        rm = sib & 7;
        if (mod == 0 and rm == 5) return .{ .base = null, .offset = disp32(code, i) orelse return null };
    } else if (mod == 0 and rm == 5) {
        // RIP-relative: from the end of the instruction.
        return .{ .base = null, .offset = pc +% code.len +% (disp32(code, i) orelse return null) };
    }
    const base: u5 = @intCast(rm | ((rex & 1) << 3));
    return .{ .base = base, .offset = switch (mod) {
        1 => if (i < code.len) @bitCast(@as(i64, @as(i8, @bitCast(code[i])))) else return null,
        2 => disp32(code, i) orelse return null,
        else => 0,
    } };
}

/// The byte a coverage counter increment adds to.
pub fn increment(code: []const u8, pc: u64) ?Effect.Address {
    if (!isByteAtomicAdd(code)) return null;
    const p = Parts.of(code) orelse return null;
    // `lock add byte [m], 1` also releases nothing and locks nothing else,
    // but any other amount is not a counter.
    if (p.op == 0x80 and code[code.len - 1] != 1) return null;
    // An address this cannot follow is still an increment.
    return memory(code, p.at, p.rex, pc) orelse .{ .base = 31 };
}

/// How the instruction at `pc` changes the registers.
pub fn effect(code: []const u8, pc: u64) Effect {
    const p = Parts.of(code) orelse return .{ .kill = 0xFFFF };
    const modrm: u8 = if (p.at < code.len) code[p.at] else 0;
    const reg: u4 = @intCast(((modrm >> 3) & 7) | ((p.rex & 4) << 1));
    const rm: u4 = @intCast((modrm & 7) | ((p.rex & 1) << 3));
    const low: u4 = @intCast((p.op & 7) | ((p.rex & 1) << 3));
    const register = modrm >= 0xC0;
    const wide = p.rex & 8 != 0;
    const both = bit(reg) | if (register) bit(rm) else 0;
    const written_rm: u32 = if (register) bit(rm) else 0;

    if (p.map == 2) return .{ .kill = if (p.op == 0xC4 or p.op == 0xC5 or p.op == 0x62) 0xFFFF else both };
    if (p.map == 1) return switch (p.op) {
        0x05 => .{ .kill = rax | rcx | (1 << 11) }, // syscall
        0x31 => .{ .kill = rax | rdx }, // rdtsc
        0xA2 => .{ .kill = rax | rcx | rdx | (1 << 3) }, // cpuid
        0x1F, 0x80...0x8F, 0x0B, 0x18...0x1E, 0xA3 => .{}, // nop, jumps, ud2, bt
        0xB0, 0xB1, 0xC7 => .{ .kill = both | rax | rdx }, // cmpxchg
        0xC8...0xCF => .{ .kill = bit(low) }, // bswap
        else => .{ .kill = both },
    };
    switch (p.op) {
        // ALU with a ModRM: the direction bit says which side is written.
        // 38-3B compare and write nothing.
        0x00...0x03, 0x08...0x0B, 0x10...0x13, 0x18...0x1B, 0x20...0x23, 0x28...0x2B, 0x30...0x33 => return .{ .kill = if (p.op & 2 != 0) bit(reg) else written_rm },
        0x04, 0x05, 0x0C, 0x0D, 0x14, 0x15, 0x1C, 0x1D, 0x24, 0x25, 0x2C, 0x2D, 0x34, 0x35 => return .{ .kill = rax },
        0x38...0x3D, 0x84, 0x85, 0xA8, 0xA9 => return .{},
        0x50...0x57, 0x68, 0x6A, 0x9C => return .{ .kill = rsp },
        0x58...0x5F => return .{ .kill = bit(low) | rsp },
        0x63, 0x69, 0x6B, 0x8A => return .{ .kill = bit(reg) },
        0x80, 0x81, 0x83, 0xC0, 0xC1, 0xD0...0xD3, 0xC6, 0xFE => return .{ .kill = written_rm },
        0xC7 => return if (register and wide) .{ .kill = bit(rm), .set = .{ .reg = rm, .value = disp32(code, p.at + 1) orelse return .{ .kill = bit(rm) } } } else .{ .kill = written_rm },
        0x88 => return .{ .kill = written_rm },
        0x89 => {
            if (!register) return .{};
            return .{ .kill = bit(rm), .set = if (wide) .{ .reg = rm, .from = reg, .value = 0 } else null };
        },
        0x8B => return .{ .kill = bit(reg), .set = if (wide and register) .{ .reg = reg, .from = rm, .value = 0 } else null },
        0x8D => {
            const a = memory(code, p.at, p.rex, pc) orelse return .{ .kill = bit(reg) };
            return .{ .kill = bit(reg), .set = if (wide) .{ .reg = reg, .from = a.base, .value = a.offset } else null };
        },
        0x90...0x97 => return .{ .kill = if (low == 0) 0 else rax | bit(low) },
        0x98, 0x99, 0x9F => return .{ .kill = rax | rdx },
        0xA4...0xA7, 0xAA...0xAF => return .{ .kill = rax | rcx | rsi | rdi },
        // MOV r32, imm32 holds a whole address below 4 GiB.
        0xB8...0xBF => {
            if (wide or p.at + 4 > code.len) return .{ .kill = bit(low) };
            return .{ .kill = bit(low), .set = .{ .reg = low, .value = std.mem.readInt(u32, code[p.at..][0..4], .little) } };
        },
        0xB0...0xB7 => return .{ .kill = bit(low) | bit(low & 3) },
        0xC2, 0xC3, 0xCC, 0xF4, 0x70...0x7F, 0xE9, 0xEB => return .{},
        0xC9 => return .{ .kill = rsp | rbp },
        0xE8 => return .{ .kill = call_clobbered },
        0xF6, 0xF7 => return .{
            .kill = switch ((modrm >> 3) & 7) {
                0, 1 => 0, // test
                2, 3 => written_rm,
                else => rax | rdx,
            },
        },
        0xFF => return .{ .kill = switch ((modrm >> 3) & 7) {
            0, 1 => written_rm,
            2 => call_clobbered,
            4, 5 => 0,
            6 => rsp,
            else => 0xFFFF,
        } },
        else => return .{ .kill = 0xFFFF },
    }
}

/// `call r/m` (FF /2): a call through a register or memory.
pub fn isIndirectCall(code: []const u8) bool {
    var i: usize = 0;
    while (i < code.len and i < 14) : (i += 1) {
        switch (code[i]) {
            0x66, 0x67, 0xF0, 0xF2, 0xF3, 0x2E, 0x36, 0x3E, 0x26, 0x64, 0x65 => {},
            else => break,
        }
    }
    if (i < code.len and code[i] & 0xF0 == 0x40) i += 1; // REX
    return i + 1 < code.len and code[i] == 0xFF and (code[i + 1] >> 3) & 7 == 2;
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

const testing = std.testing;

fn expectInsn(bytes: []const u8, len: u8, kind: Insn.Kind) !void {
    const insn = decode(bytes, 0x1000);
    testing.expectEqual(len, insn.len) catch |e| {
        std.debug.print("length of {x}\n", .{bytes});
        return e;
    };
    try testing.expectEqual(kind, insn.kind);
}

test "instruction lengths" {
    try expectInsn(&.{0x55}, 1, .normal); // push rbp
    try expectInsn(&.{ 0x48, 0x89, 0xE5 }, 3, .normal); // mov rbp, rsp
    try expectInsn(&.{ 0x48, 0x83, 0xEC, 0x20 }, 4, .normal); // sub rsp, 0x20
    try expectInsn(&.{ 0x48, 0x8B, 0x45, 0xF8 }, 4, .normal); // mov rax, [rbp-8]
    try expectInsn(&.{ 0x48, 0x8B, 0x05, 0, 0, 0, 0 }, 7, .normal); // mov rax, [rip]
    try expectInsn(&.{ 0x48, 0x8B, 0x04, 0x24 }, 4, .normal); // mov rax, [rsp]
    try expectInsn(&.{ 0x48, 0x8B, 0x44, 0x24, 0x08 }, 5, .normal); // mov rax, [rsp+8]
    try expectInsn(&.{ 0x8B, 0x04, 0x25, 0, 0, 0, 0 }, 7, .normal); // mov eax, [abs]
    try expectInsn(&.{ 0xC7, 0x45, 0xFC, 1, 0, 0, 0 }, 7, .normal); // mov dword [rbp-4], 1
    try expectInsn(&.{ 0x66, 0xC7, 0x45, 0xFC, 1, 0 }, 6, .normal); // mov word [rbp-4], 1
    try expectInsn(&.{ 0x48, 0xB8, 1, 2, 3, 4, 5, 6, 7, 8 }, 10, .normal); // movabs rax, imm64
    try expectInsn(&.{ 0xB8, 1, 0, 0, 0 }, 5, .normal); // mov eax, 1
    try expectInsn(&.{ 0x0F, 0x1F, 0x44, 0, 0 }, 5, .normal); // nop dword [rax+rax]
    try expectInsn(&.{ 0x66, 0x0F, 0x1F, 0x84, 0, 0, 0, 0, 0 }, 9, .normal);
    try expectInsn(&.{ 0xF3, 0x0F, 0x1E, 0xFA }, 4, .normal); // endbr64
    try expectInsn(&.{ 0x0F, 0xB6, 0x45, 0xFF }, 4, .normal); // movzx eax, byte [rbp-1]
    try expectInsn(&.{ 0x48, 0x8D, 0x3D, 0, 0, 0, 0 }, 7, .normal); // lea rdi, [rip]
    try expectInsn(&.{ 0xF6, 0x45, 0xF8, 0x01 }, 4, .normal); // test byte [rbp-8], 1
    try expectInsn(&.{ 0xF7, 0xD8 }, 2, .normal); // neg eax
    try expectInsn(&.{ 0xF7, 0xC0, 1, 0, 0, 0 }, 6, .normal); // test eax, 1
    try expectInsn(&.{ 0x66, 0x0F, 0x6F, 0x45, 0xF0 }, 5, .normal); // movdqa xmm0, [rbp-16]
    try expectInsn(&.{ 0x66, 0x0F, 0x38, 0x00, 0xC1 }, 5, .normal); // pshufb xmm0, xmm1
    try expectInsn(&.{ 0x66, 0x0F, 0x3A, 0x0F, 0xC1, 0x08 }, 6, .normal); // palignr xmm0, xmm1, 8
    try expectInsn(&.{ 0xC5, 0xF8, 0x77 }, 3, .normal); // vzeroupper
    try expectInsn(&.{ 0xC5, 0xFA, 0x6F, 0x45, 0xF0 }, 5, .normal); // vmovdqu xmm0, [rbp-16]
    try expectInsn(&.{ 0xC4, 0xE3, 0x79, 0x16, 0xC0, 0x01 }, 6, .normal); // vpextrd eax, xmm0, 1
    try expectInsn(&.{ 0x62, 0xF1, 0x7C, 0x48, 0x10, 0x45, 0x01 }, 7, .normal); // vmovups zmm0, [rbp+0x40]
    try expectInsn(&.{ 0xF0, 0xFE, 0x05, 0, 0, 0, 0 }, 7, .normal); // lock inc byte [rip]
}

test "branches and their targets" {
    try testing.expectEqual(Insn{ .len = 2, .kind = .cond_jump, .target = 0x1012 }, decode(&.{ 0x74, 0x10 }, 0x1000));
    try testing.expectEqual(Insn{ .len = 6, .kind = .cond_jump, .target = 0x1006 - 0x10 }, decode(&.{ 0x0F, 0x84, 0xF0, 0xFF, 0xFF, 0xFF }, 0x1000));
    try testing.expectEqual(Insn{ .len = 2, .kind = .jump, .target = 0x0FFE }, decode(&.{ 0xEB, 0xFC }, 0x1000));
    try testing.expectEqual(Insn{ .len = 5, .kind = .jump, .target = 0x1105 }, decode(&.{ 0xE9, 0x00, 0x01, 0, 0 }, 0x1000));
    try testing.expectEqual(Insn{ .len = 5, .kind = .call, .target = 0x1025 }, decode(&.{ 0xE8, 0x20, 0, 0, 0 }, 0x1000));
    try expectInsn(&.{ 0xFF, 0xE0 }, 2, .indirect_jump); // jmp rax
    try expectInsn(&.{ 0xFF, 0x24, 0xC5, 0, 0, 0, 0 }, 7, .indirect_jump); // jmp [rax*8]
    try expectInsn(&.{ 0xFF, 0xD0 }, 2, .normal); // call rax
    try expectInsn(&.{0xC3}, 1, .ret);
    try expectInsn(&.{ 0x0F, 0x0B }, 2, .trap); // ud2
    try expectInsn(&.{0xCC}, 1, .trap); // int3
    try testing.expectEqual(Insn.Kind.invalid, decode(&.{0x06}, 0).kind); // push es: not in 64-bit mode
    try testing.expectEqual(Insn.Kind.invalid, decode(&.{ 0x48, 0x8B }, 0).kind); // truncated
}

test "the coverage counter increment" {
    try testing.expect(isByteAtomicAdd(&.{ 0xF0, 0xFE, 0x05, 0, 0, 0, 0 })); // lock inc byte [rip]
    try testing.expect(isByteAtomicAdd(&.{ 0xF0, 0x80, 0x05, 0, 0, 0, 0, 1 })); // lock add byte [rip], 1
    try testing.expect(!isByteAtomicAdd(&.{ 0xFE, 0x05, 0, 0, 0, 0 })); // not locked
    try testing.expect(!isByteAtomicAdd(&.{ 0xF0, 0xFF, 0x05, 0, 0, 0, 0 })); // lock inc dword
}

test "indirect calls" {
    try testing.expect(isIndirectCall(&.{ 0xFF, 0xD0 })); // call rax
    try testing.expect(isIndirectCall(&.{ 0x41, 0xFF, 0x53, 0x08 })); // call [r11 + 8]
    try testing.expect(!isIndirectCall(&.{ 0xFF, 0xE0 })); // jmp rax
    try testing.expect(!isIndirectCall(&.{ 0xFF, 0x30 })); // push [rax]
}

test "registers that lead to a counter" {
    // lock add byte [rip+0x10], 1
    try testing.expectEqual(Effect.Address{ .base = null, .offset = 0x1018 }, increment(&.{ 0xF0, 0x80, 0x05, 0x10, 0, 0, 0, 1 }, 0x1000).?);
    // lock add byte [rcx], 1 and [r13], 1
    try testing.expectEqual(@as(?u5, 1), increment(&.{ 0xF0, 0x80, 0x01, 1 }, 0).?.base);
    try testing.expectEqual(@as(?u5, 13), increment(&.{ 0xF0, 0x41, 0x80, 0x45, 0x00, 1 }, 0).?.base);
    // lea rcx, [rip+0x20]
    try testing.expectEqual(@as(u64, 0x1027), effect(&.{ 0x48, 0x8D, 0x0D, 0x20, 0, 0, 0 }, 0x1000).set.?.value);
    // mov ecx, 0x1234
    try testing.expectEqual(@as(u64, 0x1234), effect(&.{ 0xB9, 0x34, 0x12, 0, 0 }, 0).set.?.value);
    // cmovne rcx, rax writes rcx; cmp and a store through rcx do not.
    try testing.expect(effect(&.{ 0x48, 0x0F, 0x45, 0xC8 }, 0).kill & rcx != 0);
    try testing.expectEqual(@as(u32, 0), effect(&.{ 0x48, 0x39, 0xC1 }, 0).kill);
    try testing.expectEqual(@as(u32, 0), effect(&.{ 0x48, 0x89, 0x01 }, 0).kill);
}
