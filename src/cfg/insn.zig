//! What the control-flow analysis needs to know about one machine instruction:
//! its length and how it moves the program counter. Everything else about the
//! instruction is irrelevant here, so the decoders only tell these apart.

pub const Insn = struct {
    /// Length in bytes. Zero only for `invalid`.
    len: u8,
    kind: Kind,
    /// Destination of `call`, `jump` and `cond_jump`; unused otherwise.
    target: u64 = 0,

    pub const invalid: Insn = .{ .len = 0, .kind = .invalid };

    pub const Kind = enum {
        /// Falls through to the next instruction.
        normal,
        /// Direct call: falls through once the callee returns (if it ever does).
        call,
        /// Unconditional direct jump to `target`.
        jump,
        /// Conditional direct jump: either `target` or the next instruction.
        cond_jump,
        /// Return to the caller.
        ret,
        /// Jump through a register or memory: a jump table or a tail call.
        indirect_jump,
        /// Stops the program (trap, breakpoint, undefined instruction).
        trap,
        /// Could not be decoded.
        invalid,
    };
};

/// What one instruction does to the registers, as far as following an address
/// into a counter increment needs. Naming too many registers in `kill` only
/// loses knowledge, so the decoders err that way.
pub const Effect = struct {
    /// Registers left with a value this does not follow.
    kill: u32 = 0,
    /// A register given `value`, plus what `from` held.
    set: ?struct { reg: u5, from: ?u5 = null, value: u64 } = null,
    /// A register, also in `kill`, given what one of two registers held.
    choose: ?struct { reg: u5, from: [2]u5 } = null,

    /// A memory operand: `offset` past what `base` holds.
    pub const Address = struct { base: ?u5, offset: u64 = 0 };
};
