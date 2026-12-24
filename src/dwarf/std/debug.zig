//! The debug info reader of the pinned Zig 0.18 development build, copied from
//! its standard library (MIT, see LICENSE here).
//!
//! Zig 0.17's `std.debug.Dwarf` records neither inline call sites nor the
//! functions of each compile unit, which function coverage needs. Every
//! supported Zig version builds with this copy, so they read a binary alike.

pub const Coverage = @import("Coverage.zig");
pub const Dwarf = @import("Dwarf.zig");
pub const ElfFile = @import("ElfFile.zig");
pub const Info = @import("Info.zig");
pub const MachOFile = @import("MachOFile.zig");
