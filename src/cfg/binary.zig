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
    /// Sorted addresses inside the function, past its start, that the image's
    /// data holds. A jump table's targets are among them.
    address_taken: []const u64 = &.{},

    fn lessThan(_: void, a: Function, b: Function) bool {
        return a.addr < b.addr;
    }
};

pub const Image = struct {
    arch: Arch,
    /// Sorted by address, non-overlapping. `code` points into the file bytes.
    functions: []Function,
    data_ranges: []const DataRange = &.{},
    /// Backs every function's `address_taken`.
    address_taken: []const u64 = &.{},
    /// Where the coverage counters are, one byte each, in the order of the
    /// compiler's table of blocks.
    counters: ?Counters = null,

    pub const Counters = struct { addr: u64, len: u64 };

    pub fn deinit(self: *Image, gpa: std.mem.Allocator) void {
        gpa.free(self.functions);
        gpa.free(self.data_ranges);
        gpa.free(self.address_taken);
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
    errdefer image.deinit(gpa);
    image.counters = elfCounters(file, shoff, shentsize, shnum);

    var words: std.ArrayList(u64) = .empty;
    defer words.deinit(gpa);
    try appendElfPointers(gpa, &words, image, file, shoff, shentsize, shnum);
    try setAddressTaken(gpa, &image, &words);
    return image;
}

/// A stretch of the file or of the address space.
const Range = struct {
    start: u64,
    end: u64,

    fn lessThan(_: void, a: Range, b: Range) bool {
        return a.start < b.start;
    }
};

/// The offsets of the `stride`-byte entries of some file ranges. Headers can
/// name the same bytes any number of times, so no byte is given twice.
const Entries = struct {
    ranges: []const Range,
    stride: u64,
    index: usize = 0,
    done: u64 = 0,

    fn init(ranges: []Range, stride: u64) Entries {
        std.mem.sort(Range, ranges, {}, Range.lessThan);
        return .{ .ranges = ranges, .stride = stride };
    }

    fn next(self: *Entries) ?usize {
        while (self.index < self.ranges.len) : (self.index += 1) {
            const r = self.ranges[self.index];
            // The first entry of this range that starts past those given.
            const at = r.start + ((self.done -| r.start) + self.stride - 1) / self.stride * self.stride;
            if (at >= r.end or r.end - at < self.stride) continue;
            self.done = at + self.stride;
            return @intCast(at);
        }
        return null;
    }
};

fn appendElfPointers(
    gpa: std.mem.Allocator,
    words: *std.ArrayList(u64),
    image: Image,
    file: []const u8,
    shoff: u64,
    shentsize: u16,
    shnum: u16,
) !void {
    const names = elfSectionNames(file, shoff, shentsize, shnum) orelse "";
    var data: std.ArrayList(Range) = .empty;
    defer data.deinit(gpa);
    var relocations: std.ArrayList(Range) = .empty;
    defer relocations.deinit(gpa);
    // The coverage tables hold the address of every block, so they are left
    // out, whether filled in the file or by relocation.
    var skipped: std.ArrayList(Range) = .empty;
    defer skipped.deinit(gpa);
    for (0..shnum) |s| {
        const h = shoff +| s *| shentsize;
        const name = int(u32, file, h) orelse continue;
        const coverage = name < names.len and std.mem.startsWith(u8, names[name..], "__sancov");
        const typ = int(u32, file, h +| 4) orelse continue;
        const flags = int(u64, file, h +| 8) orelse continue;
        const addr = int(u64, file, h +| 16) orelse continue;
        const off = int(u64, file, h +| 24) orelse continue;
        const size = int(u64, file, h +| 32) orelse continue;
        if (coverage) {
            try skipped.append(gpa, .{ .start = addr, .end = addr +| size });
            continue;
        }
        if (flags & 0x2 == 0 or off > file.len or size > file.len - off) continue; // SHF_ALLOC
        const range: Range = .{ .start = off, .end = off + size };
        if (typ == 1 and flags & 0x4 == 0) { // SHT_PROGBITS, not SHF_EXECINSTR
            try data.append(gpa, range);
        } else if (typ == 4) { // SHT_RELA: a position-independent image
            try relocations.append(gpa, range);
        }
    }
    try appendCodePointers(gpa, words, image.functions, file, data.items);

    // Merged, so that one search tells whether an address is in any of them.
    std.mem.sort(Range, skipped.items, {}, Range.lessThan);
    var merged: usize = 0;
    for (skipped.items) |range| {
        if (merged > 0 and range.start <= skipped.items[merged - 1].end) {
            skipped.items[merged - 1].end = @max(skipped.items[merged - 1].end, range.end);
        } else {
            skipped.items[merged] = range;
            merged += 1;
        }
    }
    // R_AARCH64_RELATIVE or R_X86_64_RELATIVE.
    const relative: u32 = if (image.arch == .aarch64) 1027 else 8;
    var entries: Entries = .init(relocations.items, 24);
    while (entries.next()) |at| {
        if ((int(u32, file, at + 8) orelse continue) != relative) continue;
        const where = int(u64, file, at) orelse continue;
        const before = std.sort.upperBound(Range, skipped.items[0..merged], where, struct {
            fn order(address: u64, range: Range) std.math.Order {
                return std.math.order(address, range.start);
            }
        }.order);
        if (before > 0 and where < skipped.items[before - 1].end) continue;
        const target = int(u64, file, at + 16) orelse continue;
        if (find(image.functions, target) != null) try words.append(gpa, target);
    }
}

/// Appends the 8-byte words of the data ranges that point into the code.
fn appendCodePointers(
    gpa: std.mem.Allocator,
    words: *std.ArrayList(u64),
    functions: []const Function,
    file: []const u8,
    data: []Range,
) !void {
    var entries: Entries = .init(data, 8);
    while (entries.next()) |at| {
        const word = std.mem.readInt(u64, file[at..][0..8], .little);
        if (find(functions, word) != null) try words.append(gpa, word);
    }
}

/// Gives each function the pointers into it. Takes the list's allocation.
fn setAddressTaken(gpa: std.mem.Allocator, image: *Image, words: *std.ArrayList(u64)) !void {
    std.mem.sort(u64, words.items, {}, std.sort.asc(u64));
    var kept: usize = 0;
    for (words.items) |w| {
        if (kept > 0 and words.items[kept - 1] == w) continue;
        words.items[kept] = w;
        kept += 1;
    }
    words.shrinkRetainingCapacity(kept);
    const all = try words.toOwnedSlice(gpa);
    image.address_taken = all;
    var i: usize = 0;
    for (image.functions) |*f| {
        while (i < all.len and all[i] <= f.addr) i += 1;
        const first = i;
        while (i < all.len and all[i] - f.addr < f.code.len) i += 1;
        f.address_taken = all[first..i];
    }
}

fn elfSectionNames(file: []const u8, shoff: u64, shentsize: u16, shnum: u16) ?[]const u8 {
    const names_index = int(u16, file, 0x3E) orelse return null;
    if (names_index >= shnum) return null;
    const names_header = shoff +| @as(u64, names_index) *| shentsize;
    const names_off = int(u64, file, names_header +| 24) orelse return null;
    const names_size = int(u64, file, names_header +| 32) orelse return null;
    if (names_off > file.len or names_size > file.len - names_off) return null;
    return file[@intCast(names_off)..][0..@intCast(names_size)];
}

fn elfCounters(file: []const u8, shoff: u64, shentsize: u16, shnum: u16) ?Image.Counters {
    const names = elfSectionNames(file, shoff, shentsize, shnum) orelse return null;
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
    // Sections whose contents may point into the code.
    var data_sections: std.ArrayList(Section) = .empty;
    defer data_sections.deinit(gpa);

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
                    const section: Section = .{
                        .addr = int(u64, file, s +| 32) orelse return null,
                        .size = int(u64, file, s +| 40) orelse return null,
                        .off = int(u32, file, s +| 48) orelse return null,
                        // S_ATTR_PURE_INSTRUCTIONS or S_ATTR_SOME_INSTRUCTIONS
                        .exec = flags & 0x8000_0400 != 0,
                    };
                    try sections.append(gpa, section);
                    // Not zero-filled, and not a coverage table, which holds
                    // the address of every block.
                    const zerofill = switch (flags & 0xFF) {
                        0x1, 0xC, 0x12 => true,
                        else => false,
                    };
                    const name = std.mem.sliceTo(file[@intCast(s)..][0..16], 0);
                    if (!section.exec and !zerofill and !std.mem.startsWith(u8, name, "__sancov"))
                        try data_sections.append(gpa, section);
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
    errdefer image.deinit(gpa);

    var words: std.ArrayList(u64) = .empty;
    defer words.deinit(gpa);
    var ranges: std.ArrayList(Range) = .empty;
    defer ranges.deinit(gpa);
    for (data_sections.items) |sec| {
        if (sec.off > file.len or sec.size > file.len - sec.off) continue;
        try ranges.append(gpa, .{ .start = sec.off, .end = sec.off + sec.size });
    }
    try appendCodePointers(gpa, &words, image.functions, file, ranges.items);
    try setAddressTaken(gpa, &image, &words);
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

test "the pointers into a function come from data and relative relocations" {
    var f: [1024]u8 = @splat(0);
    @memcpy(f[0..6], &[_]u8{ 0x7f, 'E', 'L', 'F', 2, 1 });
    std.mem.writeInt(u16, f[0x12..][0..2], 183, .little); // EM_AARCH64
    std.mem.writeInt(u64, f[0x28..][0..8], 64, .little); // e_shoff
    std.mem.writeInt(u16, f[0x3A..][0..2], 64, .little); // e_shentsize
    std.mem.writeInt(u16, f[0x3C..][0..2], 7, .little); // e_shnum
    std.mem.writeInt(u16, f[0x3E..][0..2], 3, .little); // e_shstrndx
    const names = "\x00.data.rel.ro\x00__sancov_pcs1\x00";
    @memcpy(f[600..][0..names.len], names);
    const Header = struct { name: u32 = 0, typ: u32, flags: u64 = 0, addr: u64 = 0, off: u64, size: u64 };
    const headers = [_]Header{
        .{ .typ = 1, .flags = 0x6, .addr = 0x1000, .off = 512, .size = 32 }, // code
        .{ .typ = 2, .off = 640, .size = 24 }, // symbols
        .{ .typ = 3, .off = 600, .size = names.len },
        .{ .name = 1, .typ = 1, .flags = 0x3, .addr = 0x2000, .off = 672, .size = 16 },
        .{ .name = 14, .typ = 1, .flags = 0x3, .addr = 0x3000, .off = 688, .size = 16 },
        .{ .typ = 4, .flags = 0x2, .off = 704, .size = 48 }, // SHT_RELA
    };
    for (headers, 1..) |header, i| {
        const h = 64 + 64 * i;
        std.mem.writeInt(u32, f[h..][0..4], header.name, .little);
        std.mem.writeInt(u32, f[h + 4 ..][0..4], header.typ, .little);
        std.mem.writeInt(u64, f[h + 8 ..][0..8], header.flags, .little);
        std.mem.writeInt(u64, f[h + 16 ..][0..8], header.addr, .little);
        std.mem.writeInt(u64, f[h + 24 ..][0..8], header.off, .little);
        std.mem.writeInt(u64, f[h + 32 ..][0..8], header.size, .little);
    }
    f[640 + 4] = 0x12; // global function
    std.mem.writeInt(u16, f[640 + 6 ..][0..2], 1, .little);
    std.mem.writeInt(u64, f[640 + 8 ..][0..8], 0x1000, .little);
    std.mem.writeInt(u64, f[640 + 16 ..][0..8], 32, .little);
    std.mem.writeInt(u64, f[672..][0..8], 0x1008, .little); // held in the file
    std.mem.writeInt(u64, f[688..][0..8], 0x100c, .little); // in the coverage table
    // Relative relocations: one into data, one into the coverage table.
    for ([_][2]u64{ .{ 0x2008, 0x1014 }, .{ 0x3008, 0x1018 } }, 0..) |rela, i| {
        const at = 704 + 24 * i;
        std.mem.writeInt(u64, f[at..][0..8], rela[0], .little);
        std.mem.writeInt(u32, f[at + 8 ..][0..4], 1027, .little);
        std.mem.writeInt(u64, f[at + 16 ..][0..8], rela[1], .little);
    }
    var image = (try load(testing.allocator, &f)).?;
    defer image.deinit(testing.allocator);
    try testing.expectEqualSlices(u64, &.{ 0x1008, 0x1014 }, image.functions[0].address_taken);
}

test "sections naming the same bytes are read once" {
    // 1000 data sections, each the same 8 KiB of pointers to the function.
    const sections = 1000;
    const data = 64 + 64 * (sections + 3);
    var f: [data + 8192]u8 = @splat(0);
    @memcpy(f[0..6], &[_]u8{ 0x7f, 'E', 'L', 'F', 2, 1 });
    std.mem.writeInt(u16, f[0x12..][0..2], 183, .little); // EM_AARCH64
    std.mem.writeInt(u64, f[0x28..][0..8], 64, .little); // e_shoff
    std.mem.writeInt(u16, f[0x3A..][0..2], 64, .little); // e_shentsize
    std.mem.writeInt(u16, f[0x3C..][0..2], sections + 3, .little); // e_shnum
    for (1..sections + 3) |i| {
        const h = 64 + 64 * i;
        const typ: u32, const flags: u64, const addr: u64, const off: u64, const size: u64 = switch (i) {
            1 => .{ 1, 0x6, 0x1000, data, 16 }, // code
            2 => .{ 2, 0, 0, 40 + data - 64, 24 }, // symbols
            else => .{ 1, 0x3, 0x2000, data, 8192 },
        };
        std.mem.writeInt(u32, f[h + 4 ..][0..4], typ, .little);
        std.mem.writeInt(u64, f[h + 8 ..][0..8], flags, .little);
        std.mem.writeInt(u64, f[h + 16 ..][0..8], addr, .little);
        std.mem.writeInt(u64, f[h + 24 ..][0..8], off, .little);
        std.mem.writeInt(u64, f[h + 32 ..][0..8], size, .little);
    }
    const symbol = 40 + data - 64;
    f[symbol + 4] = 0x12; // global function
    std.mem.writeInt(u16, f[symbol + 6 ..][0..2], 1, .little);
    std.mem.writeInt(u64, f[symbol + 8 ..][0..8], 0x1000, .little);
    std.mem.writeInt(u64, f[symbol + 16 ..][0..8], 16, .little);
    for (0..1024) |i| std.mem.writeInt(u64, f[data + 8 * i ..][0..8], 0x1008, .little);

    // Far less than the 8 MiB that reading every section in full would hold.
    var memory: [256 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&memory);
    var image = (try load(fixed.allocator(), &f)).?;
    defer image.deinit(fixed.allocator());
    try testing.expectEqualSlices(u64, &.{0x1008}, image.functions[0].address_taken);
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
