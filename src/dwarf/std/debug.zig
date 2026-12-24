//! The debug info reader of the 0.18.0-dev.1708+99ab0934a development build,
//! copied from its standard library (MIT, see LICENSE here), for Zig 0.17.
//!
//! 0.17's `std.debug.Dwarf` records neither inline call sites nor the functions
//! of each compile unit, which function coverage needs. 0.18 builds use their
//! own std, so delete this directory when 0.17 support ends.

pub const Coverage = @import("Coverage.zig");
pub const Dwarf = @import("Dwarf.zig");
pub const ElfFile = @import("ElfFile.zig");
pub const Info = @import("Info.zig");
pub const MachOFile = @import("MachOFile.zig");
