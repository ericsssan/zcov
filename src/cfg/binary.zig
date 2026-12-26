//! Finds the machine code of every function in an executable: its address and
//! its bytes. Reads the section headers and symbol table of a 64-bit
//! little-endian ELF or (thin) Mach-O image directly from the file contents.
//!
//! Function bounds come from the symbol table. ELF symbols carry a size; Mach-O
//! symbols do not, so a function there runs to the next symbol in its section.

const std = @import("std");

pub const Arch = enum { aarch64, x86_64 };

pub const DataRange = struct {
    start: usize,
    end: usize,
    jump_table: bool,
};

pub const Function = struct {
    /// Virtual address of the first instruction, as linked.
    addr: u64,
    code: []const u8,
    name: []const u8 = "",
    file_offset: usize = 0,
    /// Sorted, non-overlapping ranges in file coordinates.
    data: []const DataRange = &.{},

    fn lessThan(_: void, a: Function, b: Function) bool {
        return a.addr < b.addr;
    }
};

pub const Image = struct {
    arch: Arch,
    /// Sorted by address, non-overlapping. `code` points into the file bytes.
    functions: []Function,
    data_ranges: []const DataRange = &.{},
    /// Where the coverage counters are, one byte each, in the order of the
    /// compiler's table of blocks.
    counters: ?Counters = null,

    pub const Counters = struct { addr: u64, len: u64 };

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        gpa.free(self.functions);
        gpa.free(self.data_ranges);
        self.* = undefined;
    }
};

/// Returns null for anything other than a 64-bit little-endian ELF or thin
/// Mach-O for aarch64 or x86_64, or when the file is malformed.
pub fn load(gpa: std.mem.Allocator, file: []const u8) error{OutOfMemory}!?Image {
    if (file.len < 64) return null;
    if (std.mem.eql(u8, file[0..4], "\x7fELF")) return loadElf(gpa, file);
    if (std.mem.readInt(u32, file[0..4], .little) == 0xFEEDFACF) return loadMachO(gpa, file);
    return null;
}

fn int(comptime T: type, file: []const u8, off: u64) ?T {
    const n = @sizeOf(T);
    if (off > file.len or file.len - off < n) return null;
    return std.mem.readInt(T, file[@intCast(off)..][0..n], .little);
}

fn symbolName(strings: []const u8, offset: u32) []const u8 {
    if (offset >= strings.len) return "";
    const end = std.mem.indexOfScalarPos(u8, strings, offset, 0) orelse return "";
    return strings[offset..end];
}

fn loadElf(gpa: std.mem.Allocator, file: []const u8) !?Image {
    if (file[4] != 2 or file[5] != 1) return null; // ELFCLASS64, little endian
    const arch: Arch = switch (int(u16, file, 0x12) orelse return null) {
        183 => .aarch64,
        62 => .x86_64,
        else => return null,
    };
    const shoff = int(u64, file, 0x28) orelse return null;
    const shentsize = int(u16, file, 0x3A) orelse return null;
    const shnum = int(u16, file, 0x3C) orelse return null;
    if (shentsize < 64) return null;

    const Section = struct { addr: u64, off: u64, size: u64, exec: bool };
    const sectionAt = struct {
        fn f(bytes: []const u8, base: u64, idx: u64, entsize: u64) ?Section {
            const h = base +| idx *| entsize;
            const flags = int(u64, bytes, h +| 8) orelse return null;
            const typ = int(u32, bytes, h +| 4) orelse return null;
            return .{
                .addr = int(u64, bytes, h +| 16) orelse return null,
                .off = int(u64, bytes, h +| 24) orelse return null,
                .size = int(u64, bytes, h +| 32) orelse return null,
                // SHF_EXECINSTR, and file contents present (not SHT_NOBITS).
                .exec = flags & 0x4 != 0 and typ != 8,
            };
        }
    }.f;

    var out: std.ArrayList(Function) = .empty;
    errdefer out.deinit(gpa);

    for (0..shnum) |s| {
        const h = shoff +| s *| shentsize;
        if ((int(u32, file, h +| 4) orelse return null) != 2) continue; // SHT_SYMTAB
        const str_idx = int(u32, file, h +| 40) orelse continue;
        const str_header = shoff +| @as(u64, str_idx) *| shentsize;
        const str_off = int(u64, file, str_header +| 24) orelse 0;
        const str_size = int(u64, file, str_header +| 32) orelse 0;
        const strings = if (str_idx > 0 and str_idx < shnum and str_off <= file.len and str_size <= file.len - str_off)
            file[@intCast(str_off)..][0..@intCast(str_size)]
        else
            "";
        const sym_off = int(u64, file, h +| 24) orelse return null;
        const sym_size = int(u64, file, h +| 32) orelse return null;
        // The table must lie inside the file: a huge sh_size would otherwise
        // make the loop below run (almost) forever.
        if (sym_off > file.len or sym_size > file.len - sym_off) return null;
        const entsize = @max(int(u64, file, h +| 56) orelse 24, 24);
        var e: u64 = 0;
        while (e +| 24 <= sym_size) : (e +|= entsize) {
            const p = sym_off +| e;
            const info = int(u8, file, p +| 4) orelse continue;
            if (info & 0xF != 2) continue; // STT_FUNC
            const shndx = int(u16, file, p +| 6) orelse continue;
            if (shndx == 0 or shndx >= shnum) continue;
            const value = int(u64, file, p +| 8) orelse continue;
            const size = int(u64, file, p +| 16) orelse continue;
            if (size == 0) continue;
            const sec = sectionAt(file, shoff, shndx, shentsize) orelse continue;
            if (!sec.exec) continue;
            _ = std.math.add(u64, sec.addr, sec.size) catch continue;
            if (value < sec.addr or value - sec.addr > sec.size or sec.size - (value - sec.addr) < size) continue;
            const start = sec.off +| (value - sec.addr);
            if (start > file.len or file.len - start < size) continue;
            try out.append(gpa, .{
                .addr = value,
                .code = file[@intCast(start)..][0..@intCast(size)],
                .name = symbolName(strings, int(u32, file, p) orelse 0),
            });
        }
        // An ELF file has at most one SHT_SYMTAB. Stopping here also keeps a
        // crafted file with thousands of headers naming one table linear.
        break;
    }
    var image = (try finishImage(gpa, arch, &out)) orelse return null;
    image.counters = elfCounters(file, shoff, shentsize, shnum);
    return image;
}

fn elfCounters(file: []const u8, shoff: u64, shentsize: u16, shnum: u16) ?Image.Counters {
    const names_index = int(u16, file, 0x3E) orelse return null;
    if (names_index >= shnum) return null;
    const names_header = shoff +| @as(u64, names_index) *| shentsize;
    const names_off = int(u64, file, names_header +| 24) orelse return null;
    const names_size = int(u64, file, names_header +| 32) orelse return null;
    if (names_off > file.len or names_size > file.len - names_off) return null;
    const names = file[@intCast(names_off)..][0..@intCast(names_size)];
    for (0..shnum) |s| {
        const h = shoff +| s *| shentsize;
        const name = symbolName(names, int(u32, file, h) orelse return null);
        if (!std.mem.eql(u8, name, "__sancov_cntrs")) continue;
        return .{
            .addr = int(u64, file, h +| 16) orelse return null,
            .len = int(u64, file, h +| 32) orelse return null,
        };
    }
    return null;
}

fn loadMachO(gpa: std.mem.Allocator, file: []const u8) !?Image {
    const arch: Arch = switch (int(u32, file, 4) orelse return null) {
        0x0100_000C => .aarch64,
        0x0100_0007 => .x86_64,
        else => return null,
    };
    const ncmds = int(u32, file, 16) orelse return null;

    // Sections that hold instructions, numbered from 1 as nlist.n_sect is.
    const Section = struct { addr: u64, off: u64, size: u64, exec: bool };
    var sections: std.ArrayList(Section) = .empty;
    defer sections.deinit(gpa);
    var symoff: u64 = 0;
    var nsyms: u64 = 0;
    var stroff: u64 = 0;
    var strsize: u64 = 0;
    var dice_off: u64 = 0;
    var dice_size: u64 = 0;

    var counters: ?Image.Counters = null;

    var lc: u64 = 32;
    for (0..ncmds) |_| {
        const cmd = int(u32, file, lc) orelse return null;
        const size = int(u32, file, lc +| 4) orelse return null;
        if (size < 8) return null;
        switch (cmd) {
            0x19 => { // LC_SEGMENT_64
                const nsects = int(u32, file, lc +| 64) orelse return null;
                for (0..nsects) |k| {
                    const s = lc +| 72 +| k *| 80;
                    const flags = int(u32, file, s +| 64) orelse return null;
                    if (s +| 16 <= file.len and std.mem.eql(u8, std.mem.sliceTo(file[@intCast(s)..][0..16], 0), "__sancov_cntrs")) counters = .{
                        .addr = int(u64, file, s +| 32) orelse return null,
                        .len = int(u64, file, s +| 40) orelse return null,
                    };
                    try sections.append(gpa, .{
                        .addr = int(u64, file, s +| 32) orelse return null,
                        .size = int(u64, file, s +| 40) orelse return null,
                        .off = int(u32, file, s +| 48) orelse return null,
                        // S_ATTR_PURE_INSTRUCTIONS or S_ATTR_SOME_INSTRUCTIONS
                        .exec = flags & 0x8000_0400 != 0,
                    });
                }
            },
            0x2 => { // LC_SYMTAB
                symoff = int(u32, file, lc +| 8) orelse return null;
                nsyms = int(u32, file, lc +| 12) orelse return null;
                stroff = int(u32, file, lc +| 16) orelse return null;
                strsize = int(u32, file, lc +| 20) orelse return null;
            },
            0x29 => { // LC_DATA_IN_CODE
                if (size < 16) return null;
                dice_off = int(u32, file, lc +| 8) orelse return null;
                dice_size = int(u32, file, lc +| 12) orelse return null;
                if (dice_off > file.len or dice_size > file.len - dice_off or dice_size % 8 != 0) return null;
            },
            else => {},
        }
        lc +|= size;
    }

    var data: std.ArrayList(DataRange) = .empty;
    defer data.deinit(gpa);
    const entries = file[@intCast(dice_off)..@intCast(dice_off + dice_size)];
    var d: usize = 0;
    while (d < entries.len) : (d += 8) {
        const entry = entries[d..][0..8];
        const start: u64 = std.mem.readInt(u32, entry[0..4], .little);
        const len = std.mem.readInt(u16, entry[4..6], .little);
        if (len == 0) continue;
        const end = start + len;
        if (end > file.len) return null;
        const kind = std.mem.readInt(u16, entry[6..8], .little);
        // DICE_KIND_JUMP_TABLE8 through DICE_KIND_ABS_JUMP_TABLE32.
        try data.append(gpa, .{ .start = @intCast(start), .end = @intCast(end), .jump_table = kind >= 2 and kind <= 5 });
    }
    std.mem.sort(DataRange, data.items, {}, struct {
        fn lessThan(_: void, a: DataRange, b: DataRange) bool {
            return a.start < b.start;
        }
    }.lessThan);
    for (data.items, 0..) |range, i| {
        if (i > 0 and data.items[i - 1].end > range.start) return null;
    }

    // Symbol starts, per section. Only defined, non-debugging symbols.
    const strings = if (stroff <= file.len and strsize <= file.len - stroff)
        file[@intCast(stroff)..][0..@intCast(strsize)]
    else
        "";
    const Start = struct { addr: u64, sect: u8, name: []const u8 };
    var starts: std.ArrayList(Start) = .empty;
    defer starts.deinit(gpa);
    for (0..std.math.cast(usize, nsyms) orelse return null) |k| {
        const p = symoff +| k *| 16;
        const n_type = (int(u8, file, p +| 4) orelse return null);
        if (n_type & 0xE0 != 0) continue; // N_STAB
        if (n_type & 0x0E != 0x0E) continue; // N_SECT
        const n_sect = int(u8, file, p +| 5) orelse return null;
        if (n_sect == 0 or n_sect > sections.items.len) continue;
        if (!sections.items[n_sect - 1].exec) continue;
        const name = symbolName(strings, int(u32, file, p) orelse 0);
        try starts.append(gpa, .{
            .addr = int(u64, file, p +| 8) orelse return null,
            .sect = n_sect,
            .name = if (std.mem.startsWith(u8, name, "_")) name[1..] else name,
        });
    }
    std.mem.sort(Start, starts.items, {}, struct {
        fn lt(_: void, a: Start, b: Start) bool {
            if (a.addr != b.addr) return a.addr < b.addr;
            // Prefer the qualified Zig symbol when an exported alias shares it.
            return a.name.len < b.name.len;
        }
    }.lt);

    var out: std.ArrayList(Function) = .empty;
    errdefer out.deinit(gpa);
    for (starts.items, 0..) |st, k| {
        if (k + 1 < starts.items.len and starts.items[k + 1].addr == st.addr) continue; // alias
        const sec = sections.items[st.sect - 1];
        const sec_end = std.math.add(u64, sec.addr, sec.size) catch continue;
        if (st.addr < sec.addr or st.addr >= sec_end) continue;
        var end = sec_end;
        if (k + 1 < starts.items.len and starts.items[k + 1].addr < end) end = starts.items[k + 1].addr;
        const off = sec.off +| (st.addr - sec.addr);
        const len = end - st.addr;
        if (off > file.len or file.len - off < len) continue;
        const first = std.sort.upperBound(DataRange, data.items, off, struct {
            fn order(offset: u64, range: DataRange) std.math.Order {
                return std.math.order(offset, range.end);
            }
        }.order);
        var last = first;
        var file_end: usize = @intCast(off + len);
        while (last < data.items.len and data.items[last].start < file_end) : (last += 1) {}
        // Only a contiguous suffix of jump tables can shorten the function.
        while (last > first) {
            const range = data.items[last - 1];
            if (!range.jump_table or range.end != file_end or range.start <= off) break;
            file_end = range.start;
            last -= 1;
        }
        try out.append(gpa, .{
            .addr = st.addr,
            .name = st.name,
            .code = file[@intCast(off)..file_end],
            .file_offset = @intCast(off),
            .data = data.items[first..last],
        });
    }
    // Keep the allocation in place because functions refer to slices of it.
    var image = (try finishImage(gpa, arch, &out)) orelse return null;
    image.data_ranges = data.allocatedSlice();
    image.counters = counters;
    data = .empty;
    return image;
}

/// Sort, then drop aliases and trim overlaps so lookups are unambiguous.
fn finishImage(gpa: std.mem.Allocator, arch: Arch, out: *std.ArrayList(Function)) !?Image {
    std.mem.sort(Function, out.items, {}, Function.lessThan);
    var kept: usize = 0;
    for (out.items) |f| {
        if (kept > 0) {
            const prev = &out.items[kept - 1];
            if (f.addr == prev.addr) {
                if (f.code.len > prev.code.len) prev.code = f.code;
                if (f.name.len > prev.name.len) prev.name = f.name;
                continue;
            }
            if (prev.addr +| prev.code.len > f.addr) prev.code = prev.code[0..@intCast(f.addr - prev.addr)];
        }
        out.items[kept] = f;
        kept += 1;
    }
    out.shrinkRetainingCapacity(kept);
    if (kept == 0) {
        out.deinit(gpa);
        return null;
    }
    return .{ .arch = arch, .functions = try out.toOwnedSlice(gpa) };
}

/// The function containing `addr`, or null.
pub fn find(functions: []const Function, addr: u64) ?usize {
    const idx = std.sort.upperBound(Function, functions, addr, struct {
        fn order(ctx: u64, f: Function) std.math.Order {
            return std.math.order(ctx, f.addr);
        }
    }.order);
    if (idx == 0) return null;
    const f = functions[idx - 1];
    if (addr - f.addr >= f.code.len) return null;
    return idx - 1;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "rejects what it does not understand" {
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, "not a binary at all, just text that is long enough to read a header from"));
    var short: [8]u8 = .{ 0x7f, 'E', 'L', 'F', 2, 1, 1, 0 };
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &short));
}

/// A 64-bit little-endian aarch64 ELF header with one section header at 64.
fn craftedElf(shoff: u64) [128]u8 {
    var f: [128]u8 = @splat(0);
    @memcpy(f[0..6], &[_]u8{ 0x7f, 'E', 'L', 'F', 2, 1 });
    std.mem.writeInt(u16, f[0x12..][0..2], 183, .little); // EM_AARCH64
    std.mem.writeInt(u64, f[0x28..][0..8], shoff, .little);
    std.mem.writeInt(u16, f[0x3A..][0..2], 64, .little); // e_shentsize
    std.mem.writeInt(u16, f[0x3C..][0..2], 1, .little); // e_shnum
    std.mem.writeInt(u32, f[64 + 4 ..][0..4], 2, .little); // SHT_SYMTAB
    std.mem.writeInt(u64, f[64 + 56 ..][0..8], 24, .little); // sh_entsize
    return f;
}

test "only the first symbol table is read" {
    // Section 1 is code; sections 2 and 3 both claim to be the symbol table,
    // each naming a different function in it.
    var f: [384]u8 = @splat(0);
    @memcpy(f[0..6], &[_]u8{ 0x7f, 'E', 'L', 'F', 2, 1 });
    std.mem.writeInt(u16, f[0x12..][0..2], 183, .little); // EM_AARCH64
    std.mem.writeInt(u64, f[0x28..][0..8], 64, .little); // e_shoff
    std.mem.writeInt(u16, f[0x3A..][0..2], 64, .little); // e_shentsize
    std.mem.writeInt(u16, f[0x3C..][0..2], 4, .little); // e_shnum
    const text = 64 + 64;
    std.mem.writeInt(u32, f[text + 4 ..][0..4], 1, .little); // SHT_PROGBITS
    std.mem.writeInt(u64, f[text + 8 ..][0..8], 0x6, .little); // alloc, exec
    std.mem.writeInt(u64, f[text + 16 ..][0..8], 0x1000, .little); // sh_addr
    std.mem.writeInt(u64, f[text + 24 ..][0..8], 320, .little); // sh_offset
    std.mem.writeInt(u64, f[text + 32 ..][0..8], 16, .little); // sh_size
    for ([_]u64{ 336, 360 }, 0..) |table, k| {
        const h = 64 + 64 * (2 + k);
        std.mem.writeInt(u32, f[h + 4 ..][0..4], 2, .little); // SHT_SYMTAB
        std.mem.writeInt(u64, f[h + 24 ..][0..8], table, .little);
        std.mem.writeInt(u64, f[h + 32 ..][0..8], 24, .little);
        std.mem.writeInt(u64, f[h + 56 ..][0..8], 24, .little);
        const sym = table;
        f[sym + 4] = 0x12; // global function
        std.mem.writeInt(u16, f[sym + 6 ..][0..2], 1, .little); // in section 1
        std.mem.writeInt(u64, f[sym + 8 ..][0..8], 0x1000 + 8 * k, .little);
        std.mem.writeInt(u64, f[sym + 16 ..][0..8], 8, .little);
    }
    var image = (try load(testing.allocator, &f)).?;
    defer image.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), image.functions.len);
    try testing.expectEqual(@as(u64, 0x1000), image.functions[0].addr);
}

test "a symbol table larger than the file is rejected, not walked" {
    // Used to loop over 2^48 bytes of symbols that are not there.
    var f = craftedElf(64);
    std.mem.writeInt(u64, f[64 + 32 ..][0..8], 0xFFFF_FFFF_FFFF, .little); // sh_size
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &f));
}

test "offsets near the top of the address space do not overflow" {
    // ELF: section headers said to start 2 bytes below 2^64.
    const elf = craftedElf(0xFFFF_FFFF_FFFF_FFFE);
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &elf));

    // Mach-O: a code section that ends past 2^64, holding one symbol.
    var m: [224]u8 = @splat(0);
    std.mem.writeInt(u32, m[0..4], 0xFEEDFACF, .little);
    std.mem.writeInt(u32, m[4..8], 0x0100_000C, .little); // arm64
    std.mem.writeInt(u32, m[16..20], 2, .little); // ncmds
    std.mem.writeInt(u32, m[32..36], 0x19, .little); // LC_SEGMENT_64
    std.mem.writeInt(u32, m[36..40], 72 + 80, .little);
    std.mem.writeInt(u32, m[32 + 64 ..][0..4], 1, .little); // nsects
    const s = 32 + 72;
    std.mem.writeInt(u64, m[s + 32 ..][0..8], 0xFFFF_FFFF_FFFF_FFF0, .little); // addr
    std.mem.writeInt(u64, m[s + 40 ..][0..8], 0x100, .little); // size
    std.mem.writeInt(u32, m[s + 64 ..][0..4], 0x8000_0400, .little); // code
    std.mem.writeInt(u32, m[184..188], 0x2, .little); // LC_SYMTAB
    std.mem.writeInt(u32, m[188..192], 24, .little);
    std.mem.writeInt(u32, m[192..196], 208, .little); // symoff
    std.mem.writeInt(u32, m[196..200], 1, .little); // nsyms
    m[208 + 4] = 0x0E; // N_SECT
    m[208 + 5] = 1;
    std.mem.writeInt(u64, m[208 + 8 ..][0..8], 0xFFFF_FFFF_FFFF_FFF8, .little);
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &m));
}

test "find returns the function holding an address" {
    const fns = [_]Function{ .{ .addr = 0x100, .code = &@as([0x10]u8, @splat(0)) }, .{ .addr = 0x200, .code = &@as([0x8]u8, @splat(0)) } };
    try testing.expectEqual(@as(?usize, null), find(&fns, 0xFF));
    try testing.expectEqual(@as(?usize, 0), find(&fns, 0x10F));
    try testing.expectEqual(@as(?usize, null), find(&fns, 0x110));
    try testing.expectEqual(@as(?usize, 1), find(&fns, 0x207));
}

pub fn craftedMachO() [0x120]u8 {
    // x86-64 Mach-O: one 0x20-byte code section at file offset 0x100 holding
    // one function, with a jump table from offset 0x110.
    var m: [0x120]u8 = @splat(0);
    std.mem.writeInt(u32, m[0..4], 0xFEEDFACF, .little);
    std.mem.writeInt(u32, m[4..8], 0x0100_0007, .little); // x86_64
    std.mem.writeInt(u32, m[16..20], 3, .little); // ncmds
    std.mem.writeInt(u32, m[32..36], 0x19, .little); // LC_SEGMENT_64
    std.mem.writeInt(u32, m[36..40], 72 + 80, .little);
    std.mem.writeInt(u32, m[32 + 64 ..][0..4], 1, .little); // nsects
    const s = 32 + 72;
    std.mem.writeInt(u64, m[s + 32 ..][0..8], 0x1000, .little); // addr
    std.mem.writeInt(u64, m[s + 40 ..][0..8], 0x20, .little); // size
    std.mem.writeInt(u32, m[s + 48 ..][0..4], 0x100, .little); // offset
    std.mem.writeInt(u32, m[s + 64 ..][0..4], 0x8000_0400, .little); // code
    std.mem.writeInt(u32, m[184..188], 0x2, .little); // LC_SYMTAB
    std.mem.writeInt(u32, m[188..192], 24, .little);
    std.mem.writeInt(u32, m[192..196], 0xF0, .little); // symoff
    std.mem.writeInt(u32, m[196..200], 1, .little); // nsyms
    std.mem.writeInt(u32, m[208..212], 0x29, .little); // LC_DATA_IN_CODE
    std.mem.writeInt(u32, m[212..216], 16, .little);
    std.mem.writeInt(u32, m[216..220], 0xE0, .little); // dataoff
    std.mem.writeInt(u32, m[220..224], 8, .little); // datasize
    m[0xF0 + 4] = 0x0E; // N_SECT
    m[0xF0 + 5] = 1;
    std.mem.writeInt(u64, m[0xF0 + 8 ..][0..8], 0x1000, .little);
    std.mem.writeInt(u32, m[0xE0..][0..4], 0x110, .little); // table offset
    std.mem.writeInt(u16, m[0xE4..][0..2], 0x10, .little); // length
    std.mem.writeInt(u16, m[0xE6..][0..2], 4, .little); // DICE_KIND_JUMP_TABLE32
    return m;
}

test "rejects incomplete Mach-O data-in-code tables" {
    var m = craftedMachO();
    for ([_]u32{ m.len, m.len - 4 }) |offset| {
        std.mem.writeInt(u32, m[216..220], offset, .little);
        try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &m));
    }
    std.mem.writeInt(u32, m[216..220], 0xE0, .little);
    std.mem.writeInt(u32, m[220..224], 7, .little);
    try testing.expectEqual(@as(?Image, null), try load(testing.allocator, &m));
}

test "a jump table listed as data in code ends its function" {
    var m = craftedMachO();
    for ([_]u16{ 4, 1 }, [_]usize{ 0x10, 0x20 }) |kind, code_len| {
        std.mem.writeInt(u16, m[0xE6..][0..2], kind, .little);
        var image = (try load(testing.allocator, &m)).?;
        defer image.deinit(testing.allocator);
        try testing.expectEqual(@as(usize, 1), image.functions.len);
        try testing.expectEqual(code_len, image.functions[0].code.len);
    }
}
