//! Unified coverage data model.
//! All report generators consume this representation.

const std = @import("std");

pub const SourceLocation = struct {
    /// Absolute path to the source file.
    file: []const u8,
    /// 1-based line number.
    line: u32,
    /// 1-based column (0 = unknown).
    column: u32,
};

pub const LineCoverage = struct {
    /// 1-based line number.
    line: u32,
    /// Number of times this line was executed (0 = not executed).
    hit_count: u32,
};

pub const FunctionCoverage = struct {
    /// Linkage name when available, otherwise the name from DWARF.
    name: []const u8,
    /// 1-based source line of the body entry or the inline call site.
    start_line: u32,
    /// Largest observed entry count (8-bit counter, modulo 256).
    /// Null when there was no identifiable concrete entry counter.
    hit_count: ?u32,
};

pub const FileCoverage = struct {
    /// Absolute path to the source file.
    path: []const u8,
    /// Coverage per executed line (sorted by line number, only lines that
    /// appear in DWARF are included).
    lines: []LineCoverage,
    /// Functions defined in this file.
    functions: []FunctionCoverage,

    pub fn functionCounts(self: FileCoverage) struct { found: usize, hit: usize } {
        var found: usize = 0;
        var hit: usize = 0;
        for (self.functions) |f| if (f.hit_count) |count| {
            found += 1;
            if (count > 0) hit += 1;
        };
        return .{ .found = found, .hit = hit };
    }
};

pub const Summary = struct {
    lines_found: u32,
    lines_hit: u32,
    functions_found: u32,
    functions_hit: u32,
    /// Instrumented basic blocks, and how many executed. Unlike the line
    /// figures these involve no inference, only the counters (which wrap at
    /// 256 and do not cover every branch; see the README).
    blocks_found: u32 = 0,
    blocks_hit: u32 = 0,
    /// Lines left out of `lines_found` because the counters could not settle
    /// whether they ran (see the README's Limitations).
    lines_unsettled: u32 = 0,

    pub fn blockPercent(s: Summary) f64 {
        if (s.blocks_found == 0) return 100.0;
        return @as(f64, @floatFromInt(s.blocks_hit)) / @as(f64, @floatFromInt(s.blocks_found)) * 100.0;
    }

    pub fn linePercent(s: Summary) f64 {
        if (s.lines_found == 0) return 100.0;
        return @as(f64, @floatFromInt(s.lines_hit)) / @as(f64, @floatFromInt(s.lines_found)) * 100.0;
    }

    pub fn functionPercent(s: Summary) f64 {
        if (s.functions_found == 0) return 100.0;
        return @as(f64, @floatFromInt(s.functions_hit)) / @as(f64, @floatFromInt(s.functions_found)) * 100.0;
    }
};

pub const CoverageData = struct {
    allocator: std.mem.Allocator,
    files: []FileCoverage,
    summary: Summary,

    pub fn deinit(self: *CoverageData) void {
        for (self.files) |fc| {
            self.allocator.free(fc.lines);
            for (fc.functions) |fn_cov| {
                self.allocator.free(fn_cov.name);
            }
            self.allocator.free(fc.functions);
        }
        self.allocator.free(self.files);
        self.* = undefined;
    }
};

/// Builder accumulates per-file line hit counts, then produces CoverageData.
pub const Builder = struct {
    allocator: std.mem.Allocator,
    /// file_path → (line → hit_count)
    file_map: std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(u32, u32)),
    /// binary path → (block virtual address → executed). Keyed by binary as
    /// well as address so that several test binaries, or repeated runs of one,
    /// merge into a union instead of being counted twice.
    block_map: std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(u64, bool)),
    /// file_path → function records. Keys are borrowed from file_map.
    function_map: std.StringHashMapUnmanaged(std.ArrayList(FunctionCoverage)) = .empty,
    /// file_path → lines whose status could not be settled.
    unsettled_map: std.StringHashMapUnmanaged(std.AutoHashMapUnmanaged(u32, void)),

    pub fn init(allocator: std.mem.Allocator) Builder {
        return .{
            .allocator = allocator,
            .file_map = .empty,
            .block_map = .empty,
            .unsettled_map = .empty,
        };
    }

    pub fn deinit(self: *Builder) void {
        var it = self.file_map.iterator();
        while (it.next()) |entry| {
            self.allocator.free(entry.key_ptr.*); // free the owned copy
            entry.value_ptr.deinit(self.allocator);
        }
        self.file_map.deinit(self.allocator);

        var bit = self.block_map.iterator();
        while (bit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.block_map.deinit(self.allocator);

        var uit = self.unsettled_map.iterator();
        while (uit.next()) |entry| {
            self.allocator.free(entry.key_ptr.*);
            entry.value_ptr.deinit(self.allocator);
        }
        self.unsettled_map.deinit(self.allocator);

        var fit = self.function_map.valueIterator();
        while (fit.next()) |functions| {
            for (functions.items) |f| self.allocator.free(f.name);
            functions.deinit(self.allocator);
        }
        self.function_map.deinit(self.allocator);
    }

    /// Record that whether `line` in `file_path` ran could not be settled. It
    /// is counted in `Summary.lines_unsettled` unless another run reports it.
    pub fn recordUnsettled(self: *Builder, file_path: []const u8, line: u32) !void {
        const gop = try self.unsettled_map.getOrPut(self.allocator, file_path);
        if (!gop.found_existing) {
            errdefer _ = self.unsettled_map.remove(file_path);
            gop.key_ptr.* = try self.allocator.dupe(u8, file_path);
            gop.value_ptr.* = .empty;
        }
        try gop.value_ptr.put(self.allocator, line, {});
    }

    /// Record one instrumented block of `bin_path` at virtual address `vaddr`.
    /// Executing it once is enough: merging runs ORs the flag.
    pub fn recordBlock(self: *Builder, bin_path: []const u8, vaddr: u64, executed: bool) !void {
        const gop = try self.block_map.getOrPut(self.allocator, bin_path);
        if (!gop.found_existing) {
            errdefer _ = self.block_map.remove(bin_path);
            gop.key_ptr.* = try self.allocator.dupe(u8, bin_path);
            gop.value_ptr.* = .empty;
        }
        const b = try gop.value_ptr.getOrPut(self.allocator, vaddr);
        if (!b.found_existing) b.value_ptr.* = false;
        if (executed) b.value_ptr.* = true;
    }

    /// Record that `line` in `file_path` was hit.
    /// Builder copies `file_path` on first insertion and owns the copy.
    pub fn recordHit(self: *Builder, file_path: []const u8, line: u32) !void {
        const count_ptr = try self.getOrPutLine(file_path, line);
        count_ptr.* += 1;
    }

    /// Record that `line` in `file_path` is *coverable* (has generated code) but
    /// say nothing about whether it was hit. Establishes the line with a hit
    /// count of 0 if not already present; never decreases an existing count.
    /// Feeding the full set of coverable lines (e.g. from the DWARF line table)
    /// turns unhit lines into genuine misses instead of leaving them absent.
    pub fn recordCoverable(self: *Builder, file_path: []const u8, line: u32) !void {
        _ = try self.getOrPutLine(file_path, line);
    }

    /// Get (creating if needed, initialized to 0) the hit-count slot for a line.
    fn getOrPutLine(self: *Builder, file_path: []const u8, line: u32) !*u32 {
        const lines = try self.getOrPutFile(file_path);
        const count_gop = try lines.getOrPut(self.allocator, line);
        if (!count_gop.found_existing) count_gop.value_ptr.* = 0;
        return count_gop.value_ptr;
    }

    fn getOrPutFile(self: *Builder, file_path: []const u8) !*std.AutoHashMapUnmanaged(u32, u32) {
        const gop = try self.file_map.getOrPut(self.allocator, file_path);
        if (!gop.found_existing) {
            errdefer _ = self.file_map.remove(file_path);
            gop.key_ptr.* = try self.allocator.dupe(u8, file_path);
            gop.value_ptr.* = .empty;
        }
        return gop.value_ptr;
    }

    pub fn recordFunction(self: *Builder, path: []const u8, record: FunctionCoverage) !void {
        _ = try self.getOrPutFile(path);
        // Reuse the path owned by file_map, including files with no settled lines.
        const key = self.file_map.getKey(path).?;
        const gop = try self.function_map.getOrPut(self.allocator, key);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        const functions = gop.value_ptr;
        for (functions.items) |*f| {
            if (f.start_line != record.start_line or !std.mem.eql(u8, f.name, record.name)) continue;
            if (record.hit_count) |count| f.hit_count = @max(f.hit_count orelse 0, count);
            return;
        }
        const name = try self.allocator.dupe(u8, record.name);
        errdefer self.allocator.free(name);
        try functions.append(self.allocator, .{ .name = name, .start_line = record.start_line, .hit_count = record.hit_count });
    }

    /// Produce the final CoverageData. Caller owns the result (call deinit).
    pub fn build(self: *Builder) !CoverageData {
        var files: std.ArrayList(FileCoverage) = .empty;
        errdefer {
            for (files.items) |file| {
                self.allocator.free(file.lines);
                for (file.functions) |f| self.allocator.free(f.name);
                self.allocator.free(file.functions);
            }
            files.deinit(self.allocator);
        }

        var summary = Summary{
            .lines_found = 0,
            .lines_hit = 0,
            .functions_found = 0,
            .functions_hit = 0,
        };

        var bit = self.block_map.valueIterator();
        while (bit.next()) |blocks| {
            var e = blocks.valueIterator();
            while (e.next()) |executed| {
                summary.blocks_found += 1;
                if (executed.*) summary.blocks_hit += 1;
            }
        }

        var uit = self.unsettled_map.iterator();
        while (uit.next()) |file_entry| {
            const reported = self.file_map.getPtr(file_entry.key_ptr.*);
            var lit = file_entry.value_ptr.keyIterator();
            while (lit.next()) |line| {
                if (reported) |r| if (r.contains(line.*)) continue;
                summary.lines_unsettled += 1;
            }
        }

        var it = self.file_map.iterator();
        while (it.next()) |file_entry| {
            const path = file_entry.key_ptr.*;
            const line_map = file_entry.value_ptr;

            // Build sorted list of line coverages
            var lines: std.ArrayList(LineCoverage) = .empty;
            errdefer lines.deinit(self.allocator);

            var line_it = line_map.iterator();
            while (line_it.next()) |le| {
                try lines.append(self.allocator, .{ .line = le.key_ptr.*, .hit_count = le.value_ptr.* });
            }

            std.mem.sort(LineCoverage, lines.items, {}, struct {
                fn lt(_: void, a: LineCoverage, b: LineCoverage) bool {
                    return a.line < b.line;
                }
            }.lt);

            for (lines.items) |lc| {
                summary.lines_found += 1;
                if (lc.hit_count > 0) summary.lines_hit += 1;
            }

            const originals = if (self.function_map.get(path)) |list| list.items else &.{};
            const functions = try self.allocator.alloc(FunctionCoverage, originals.len);
            var copied: usize = 0;
            errdefer {
                for (functions[0..copied]) |f| self.allocator.free(f.name);
                self.allocator.free(functions);
            }
            for (originals, functions) |src, *dst| {
                dst.* = src;
                dst.name = try self.allocator.dupe(u8, src.name);
                copied += 1;
            }
            std.mem.sort(FunctionCoverage, functions, {}, struct {
                fn lessThan(_: void, a: FunctionCoverage, b: FunctionCoverage) bool {
                    if (a.start_line != b.start_line) return a.start_line < b.start_line;
                    return std.mem.lessThan(u8, a.name, b.name);
                }
            }.lessThan);

            try files.ensureUnusedCapacity(self.allocator, 1);
            const file: FileCoverage = .{
                .path = path,
                .lines = try lines.toOwnedSlice(self.allocator),
                .functions = functions,
            };
            const function_counts = file.functionCounts();
            summary.functions_found += @intCast(function_counts.found);
            summary.functions_hit += @intCast(function_counts.hit);
            files.appendAssumeCapacity(file);
        }

        return CoverageData{
            .allocator = self.allocator,
            .files = try files.toOwnedSlice(self.allocator),
            .summary = summary,
        };
    }
};

test "Builder recordHit increments count" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    try bldr.recordHit("foo.zig", 5);
    try bldr.recordHit("foo.zig", 5);
    try bldr.recordHit("foo.zig", 5);

    const line_map = bldr.file_map.get("foo.zig").?;
    try std.testing.expectEqual(@as(u32, 3), line_map.get(5).?);
}

test "Builder recordHit tracks multiple files independently" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    try bldr.recordHit("a.zig", 1);
    try bldr.recordHit("b.zig", 2);

    try std.testing.expectEqual(@as(usize, 2), bldr.file_map.count());
    try std.testing.expectEqual(@as(u32, 1), bldr.file_map.get("a.zig").?.get(1).?);
    try std.testing.expectEqual(@as(u32, 1), bldr.file_map.get("b.zig").?.get(2).?);
}

test "Builder recordHit copies key string" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    // Allocate a key, record a hit, then free the original.
    // The builder must own its own copy so the map remains valid afterward.
    const key = try std.testing.allocator.dupe(u8, "owned.zig");
    try bldr.recordHit(key, 1);
    std.testing.allocator.free(key);

    try std.testing.expect(bldr.file_map.contains("owned.zig"));
}

test "Builder recordCoverable establishes a miss that hits then upgrade" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    // Coverable-but-unhit line stays at 0 (a miss).
    try bldr.recordCoverable("m.zig", 2);
    // A coverable line that later gets hit becomes a hit, regardless of order.
    try bldr.recordCoverable("m.zig", 4);
    try bldr.recordHit("m.zig", 4);
    // recordCoverable on an already-hit line does not reset the count.
    try bldr.recordHit("m.zig", 6);
    try bldr.recordCoverable("m.zig", 6);

    const line_map = bldr.file_map.get("m.zig").?;
    try std.testing.expectEqual(@as(u32, 0), line_map.get(2).?);
    try std.testing.expectEqual(@as(u32, 1), line_map.get(4).?);
    try std.testing.expectEqual(@as(u32, 1), line_map.get(6).?);
}

test "Builder build counts coverable misses in the summary" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    try bldr.recordHit("s.zig", 1); // hit
    try bldr.recordCoverable("s.zig", 2); // miss
    try bldr.recordCoverable("s.zig", 3); // miss

    var cov = try bldr.build();
    defer cov.deinit();

    try std.testing.expectEqual(@as(u32, 3), cov.summary.lines_found);
    try std.testing.expectEqual(@as(u32, 1), cov.summary.lines_hit);
    try std.testing.expectApproxEqAbs(@as(f64, 33.333), cov.summary.linePercent(), 0.01);
}

test "Builder build produces sorted lines and correct summary" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    try bldr.recordHit("z.zig", 10);
    try bldr.recordHit("z.zig", 2);
    try bldr.recordHit("z.zig", 2); // line 2 hit twice

    var cov = try bldr.build();
    defer cov.deinit(); // runs before bldr.deinit() (LIFO)

    try std.testing.expectEqual(@as(usize, 1), cov.files.len);
    const lines = cov.files[0].lines;
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    // Lines sorted by number: 2 then 10
    try std.testing.expectEqual(@as(u32, 2), lines[0].line);
    try std.testing.expectEqual(@as(u32, 2), lines[0].hit_count);
    try std.testing.expectEqual(@as(u32, 10), lines[1].line);
    try std.testing.expectEqual(@as(u32, 1), lines[1].hit_count);
    try std.testing.expectEqual(@as(u32, 2), cov.summary.lines_found);
    try std.testing.expectEqual(@as(u32, 2), cov.summary.lines_hit);
}

test "CoverageData deinit frees owned function names" {
    const alloc = std.testing.allocator;
    // Mirrors what the resolver produces: function names are heap-allocated and
    // owned by the data, so deinit must free them (the testing allocator fails
    // the test if it does not).
    const names = [_][]const u8{ "alpha", "beta" };
    var funcs = try alloc.alloc(FunctionCoverage, names.len);
    for (names, 0..) |n, i| {
        funcs[i] = .{ .name = try alloc.dupe(u8, n), .start_line = @intCast(i + 1), .hit_count = 1 };
    }
    const lines = try alloc.alloc(LineCoverage, 1);
    lines[0] = .{ .line = 1, .hit_count = 1 };
    const files = try alloc.alloc(FileCoverage, 1);
    files[0] = .{ .path = "owned.zig", .lines = lines, .functions = funcs };

    var data = CoverageData{
        .allocator = alloc,
        .files = files,
        .summary = .{ .lines_found = 1, .lines_hit = 1, .functions_found = 2, .functions_hit = 2 },
    };
    data.deinit();
}

test "Builder build returns an empty model when nothing was recorded" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    var cov = try bldr.build();
    defer cov.deinit();

    try std.testing.expectEqual(@as(usize, 0), cov.files.len);
    try std.testing.expectEqual(@as(u32, 0), cov.summary.lines_found);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), cov.summary.linePercent(), 0.001);
}

test "Builder build reports several files independently" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    try bldr.recordHit("a.zig", 1);
    try bldr.recordCoverable("a.zig", 2);
    try bldr.recordHit("b.zig", 7);

    var cov = try bldr.build();
    defer cov.deinit();

    try std.testing.expectEqual(@as(usize, 2), cov.files.len);
    try std.testing.expectEqual(@as(u32, 3), cov.summary.lines_found);
    try std.testing.expectEqual(@as(u32, 2), cov.summary.lines_hit);
    for (cov.files) |fc| {
        if (std.mem.eql(u8, fc.path, "a.zig")) {
            try std.testing.expectEqual(@as(usize, 2), fc.lines.len);
        } else {
            try std.testing.expectEqual(@as(usize, 1), fc.lines.len);
            try std.testing.expectEqual(@as(u32, 7), fc.lines[0].line);
        }
    }
}

test "Summary linePercent and functionPercent" {
    const s = Summary{
        .lines_found = 10,
        .lines_hit = 5,
        .functions_found = 4,
        .functions_hit = 3,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 50.0), s.linePercent(), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), s.functionPercent(), 0.001);
}

test "Summary returns 100 percent when no items" {
    const s = Summary{
        .lines_found = 0,
        .lines_hit = 0,
        .functions_found = 0,
        .functions_hit = 0,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), s.linePercent(), 0.001);
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), s.functionPercent(), 0.001);
}

test "Builder block accounting is a union, not a sum" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();

    // Two runs of the same binary report the same three blocks; the second run
    // reaches one the first missed. Counting them twice would be wrong.
    try bldr.recordBlock("/bin/t", 0x100, true);
    try bldr.recordBlock("/bin/t", 0x200, false);
    try bldr.recordBlock("/bin/t", 0x300, false);
    try bldr.recordBlock("/bin/t", 0x100, true);
    try bldr.recordBlock("/bin/t", 0x200, true); // reached this time
    try bldr.recordBlock("/bin/t", 0x300, false);
    // A different binary has its own address space.
    try bldr.recordBlock("/bin/u", 0x100, true);

    var cov = try bldr.build();
    defer cov.deinit();

    try std.testing.expectEqual(@as(u32, 4), cov.summary.blocks_found);
    try std.testing.expectEqual(@as(u32, 3), cov.summary.blocks_hit);
    try std.testing.expectApproxEqAbs(@as(f64, 75.0), cov.summary.blockPercent(), 0.01);
}

test "Summary blockPercent with no blocks" {
    const s = Summary{ .lines_found = 0, .lines_hit = 0, .functions_found = 0, .functions_hit = 0 };
    try std.testing.expectApproxEqAbs(@as(f64, 100.0), s.blockPercent(), 0.001);
}

test "Builder counts unsettled lines that no run reported" {
    var bldr = Builder.init(std.testing.allocator);
    defer bldr.deinit();
    try bldr.recordCoverable("a.zig", 1);
    try bldr.recordUnsettled("a.zig", 1); // another run settled it
    try bldr.recordUnsettled("a.zig", 2);
    try bldr.recordUnsettled("a.zig", 2); // the same line twice
    try bldr.recordUnsettled("b.zig", 7);
    var cov = try bldr.build();
    defer cov.deinit();
    try std.testing.expectEqual(@as(u32, 2), cov.summary.lines_unsettled);
    try std.testing.expectEqual(@as(u32, 1), cov.summary.lines_found);
}
