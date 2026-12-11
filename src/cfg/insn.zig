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
