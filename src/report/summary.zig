//! Terminal summary report.
//!
//! Prints a table like:
//!
//!   File                       Lines      Functions
//!   src/parser.zig             87.3% (32/36)   92.0% (11/12)
//!   src/tokenizer.zig          94.1% (16/17)   100%  (5/5)
//!   ─────────────────────────────────────────────────
//!   Total                      90.6% (48/53)   95.3% (16/17)
//!
//! zig-cov does not collect function data yet, so the Functions column reads
//! "not measured" rather than a vacuous "100.0% (0/0)".
//!
//! Color coding (when terminal supports it):
//!   Green  ≥ 80%
//!   Yellow ≥ 60%
//!   Red    < 60%

const std = @import("std");
const coverage = @import("../coverage.zig");
const paths = @import("paths.zig");

const ANSI_GREEN = "\x1b[32m";
const ANSI_YELLOW = "\x1b[33m";
const ANSI_RED = "\x1b[31m";
const ANSI_BOLD = "\x1b[1m";
const ANSI_RESET = "\x1b[0m";

const COL_FILE = 40;
const COL_LINES = 22;
const COL_FUNCS = 22;

pub const Options = struct {
    /// Emit ANSI color codes.
    color: bool = true,
    /// Minimum coverage to exit 0 (0 = no threshold check).
    fail_under: f64 = 0,
    /// Project root stripped from file paths so they show relative to it.
    /// Paths outside it stay absolute.
    source_root: ?[]const u8 = null,
};

/// Write the summary table to `writer`.
/// Returns true if coverage passes `opts.fail_under` (or no threshold set).
pub fn write(writer: *std.Io.Writer, data: *const coverage.CoverageData, opts: Options) !bool {
    // Header
    try writePadded(writer, "File", COL_FILE);
    try writePadded(writer, "Lines", COL_LINES);
    try writer.writeAll("Functions\n");

    const sep_len = COL_FILE + COL_LINES + COL_FUNCS;
    try writeRepeat(writer, "─", sep_len);
    try writer.writeByte('\n');

    // Sort files by path for deterministic output.
    // (data.files is already unsorted; we sort here without modifying data)
    var sorted: std.ArrayList(*const coverage.FileCoverage) = .empty;
    defer sorted.deinit(std.heap.page_allocator);
    for (data.files) |*fc| try sorted.append(std.heap.page_allocator, fc);
    // By the path as shown, which is relative to the root when inside it.
    std.mem.sort(*const coverage.FileCoverage, sorted.items, opts.source_root, struct {
        fn lt(root: ?[]const u8, a: *const coverage.FileCoverage, b: *const coverage.FileCoverage) bool {
            return std.mem.lessThan(u8, paths.relativize(a.path, root), paths.relativize(b.path, root));
        }
    }.lt);

    for (sorted.items) |fc| {
        const lf = fc.lines.len;
        var lh: usize = 0;
        for (fc.lines) |lc| if (lc.hit_count > 0) {
            lh += 1;
        };
        const lpct: f64 = if (lf == 0) 100.0 else @as(f64, @floatFromInt(lh)) / @as(f64, @floatFromInt(lf)) * 100.0;

        const functions = fc.functionCounts();
        // Trim long paths to fit column
        var trim_buf: [COL_FILE]u8 = undefined;
        const display_path = trimPath(&trim_buf, paths.relativize(fc.path, opts.source_root), COL_FILE - 2);
        try writePadded(writer, display_path, COL_FILE);
        try writePercent(writer, lpct, lh, lf, COL_LINES, opts.color);
        try writeFunctions(writer, functions.hit, functions.found, opts.color);
        try writer.writeByte('\n');
    }

    // Footer total
    try writeRepeat(writer, "─", sep_len);
    try writer.writeByte('\n');

    const total_lf = data.summary.lines_found;
    const total_lh = data.summary.lines_hit;
    const total_ff = data.summary.functions_found;
    const total_fh = data.summary.functions_hit;
    const total_lpct = data.summary.linePercent();

    if (opts.color) try writer.writeAll(ANSI_BOLD);
    try writePadded(writer, "Total", COL_FILE);
    try writePercent(writer, total_lpct, total_lh, total_lf, COL_LINES, opts.color);
    try writeFunctions(writer, total_fh, total_ff, opts.color);
    if (opts.color) try writer.writeAll(ANSI_RESET);
    try writer.writeByte('\n');

    // Block coverage, when available. This is what the counters recorded,
    // with no line attribution in between — worth showing next to the line
    // figure, which is an estimate. It is not exact either: the counters wrap
    // at 256 and Zig puts none on some branches.
    if (data.summary.blocks_found > 0) {
        try writer.print(
            "Blocks (counters)                       {d:.1}% ({d}/{d})\n",
            .{ coverage.shownPercent(data.summary.blocks_hit, data.summary.blocks_found, 1), data.summary.blocks_hit, data.summary.blocks_found },
        );
    }

    // Lines whose status the counters could not settle are in neither figure
    // above; say how many, so the percentage does not hide them.
    if (data.summary.lines_unsettled > 0) {
        try writer.print(
            "Not settled                             {d} {s} (left out of Lines)\n",
            .{ data.summary.lines_unsettled, if (data.summary.lines_unsettled == 1) "line" else "lines" },
        );
    }

    const passes = opts.fail_under == 0 or total_lpct >= opts.fail_under;
    if (!passes) {
        try writer.print(
            "Coverage {d:.1}% is below the threshold of {f}%\n",
            .{ coverage.shownPercent(total_lh, total_lf, 1), coverage.Threshold{ .value = opts.fail_under } },
        );
    }
    return passes;
}

fn writePadded(writer: *std.Io.Writer, s: []const u8, width: usize) !void {
    try writer.writeAll(s);
    if (s.len < width) {
        try writeRepeat(writer, " ", width - s.len);
    }
}

fn writeRepeat(writer: *std.Io.Writer, s: []const u8, n: usize) !void {
    var i: usize = 0;
    while (i < n) : (i += 1) try writer.writeAll(s);
}

fn writePercent(
    writer: *std.Io.Writer,
    pct: f64,
    hit: usize,
    total: usize,
    col_width: usize,
    color: bool,
) !void {
    var buf: [32]u8 = undefined;
    // With nothing to cover there is no figure.
    const text = if (total == 0)
        "- (0/0)"
    else
        std.fmt.bufPrint(&buf, "{d:.1}% ({d}/{d})", .{ coverage.shownPercent(hit, total, 1), hit, total }) catch buf[0..0];

    if (color and total != 0) {
        const code = colorFor(pct);
        try writer.writeAll(code);
    }
    try writePadded(writer, text, col_width);
    if (color and total != 0) try writer.writeAll(ANSI_RESET);
}

/// The Functions column. With nothing found there is nothing to report: a
/// percentage of 0/0 would read as "all functions covered".
fn writeFunctions(writer: *std.Io.Writer, hit: usize, total: usize, color: bool) !void {
    if (total == 0) return writePadded(writer, "not measured", COL_FUNCS);
    const pct = @as(f64, @floatFromInt(hit)) / @as(f64, @floatFromInt(total)) * 100.0;
    try writePercent(writer, pct, hit, total, COL_FUNCS, color);
}

fn colorFor(pct: f64) []const u8 {
    if (pct >= 80.0) return ANSI_GREEN;
    if (pct >= 60.0) return ANSI_YELLOW;
    return ANSI_RED;
}

/// Shorten `path` to at most `max_len` bytes, keeping the file name visible:
/// the leading directories are cut from the middle ("src/.../file.zig"). A file
/// name that alone is too long keeps its start and end ("long...name.zig").
fn trimPath(buf: []u8, path: []const u8, max_len: usize) []const u8 {
    std.debug.assert(max_len >= 8 and buf.len >= max_len);
    if (path.len <= max_len) return path;
    const ellipsis = "...";
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const base = if (slash) |i| path[i..] else path; // includes leading '/'
    if (slash != null and base.len + ellipsis.len < max_len) {
        const head = path[0..leadBoundary(path, max_len - ellipsis.len - base.len)];
        return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ head, ellipsis, base }) catch unreachable;
    }
    const name = if (slash) |i| path[i + 1 ..] else path;
    const keep = max_len - ellipsis.len;
    const tail = keep / 2 + keep % 2;
    const head_end = leadBoundary(name, keep - tail);
    var tail_start = name.len - tail;
    // Move forward past continuation bytes so the tail starts on a lead byte.
    while (tail_start < name.len and name[tail_start] & 0xC0 == 0x80) tail_start += 1;
    return std.fmt.bufPrint(buf, "{s}{s}{s}", .{ name[0..head_end], ellipsis, name[tail_start..] }) catch unreachable;
}

/// Largest index <= `i` that does not split a UTF-8 sequence.
fn leadBoundary(s: []const u8, i: usize) usize {
    var j = i;
    while (j > 0 and j < s.len and s[j] & 0xC0 == 0x80) j -= 1;
    return j;
}

test "trimPath never splits a UTF-8 sequence" {
    var buf: [64]u8 = undefined;
    const t = trimPath(&buf, "src/ééééééééééééé/ünïcødé_ñàmé_ëëëëëëëë.zig", 20);
    try std.testing.expect(t.len <= 20);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    const d = trimPath(&buf, "ééééééééééééééé/x.zig", 12);
    try std.testing.expect(std.unicode.utf8ValidateSlice(d));
    try std.testing.expect(std.mem.endsWith(u8, d, ".../x.zig"));
}

test "trimPath keeps short paths and the file name of long ones" {
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("src/a.zig", trimPath(&buf, "src/a.zig", 20));
    const t = trimPath(&buf, "src/very/deep/nested/directory/tree/module.zig", 30);
    try std.testing.expectEqual(@as(usize, 30), t.len);
    try std.testing.expect(std.mem.endsWith(u8, t, ".../module.zig"));
    try std.testing.expect(std.mem.startsWith(u8, t, "src/very/"));
    const n = trimPath(&buf, "a/an_extremely_long_file_name_that_overflows.zig", 20);
    try std.testing.expectEqual(@as(usize, 20), n.len);
    try std.testing.expect(std.mem.endsWith(u8, n, "flows.zig"));
}

test "summary shows paths relative to source_root, absolute outside it" {
    var lines = [_]coverage.LineCoverage{.{ .line = 1, .hit_count = 1 }};
    var files = [_]coverage.FileCoverage{
        .{ .path = "/home/u/proj/src/a.zig", .lines = &lines, .functions = &.{} },
        .{ .path = "/opt/lib/b.zig", .lines = &lines, .functions = &.{} },
    };
    const data = coverage.CoverageData{ .allocator = std.testing.allocator, .files = &files, .summary = .{ .lines_found = 2, .lines_hit = 2, .functions_found = 0, .functions_hit = 0 } };
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    _ = try write(&out.writer, &data, .{ .color = false, .source_root = "/home/u/proj" });
    const s = out.written();
    try std.testing.expect(std.mem.indexOf(u8, s, "\nsrc/a.zig ") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "/home/u/proj") == null);
    try std.testing.expect(std.mem.indexOf(u8, s, "/opt/lib/b.zig") != null);
}

test "summary write no crash" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 1 },
        .{ .line = 2, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{
        .path = "src/main.zig",
        .lines = @constCast(&lines),
        .functions = &.{},
    };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{
            .lines_found = 2,
            .lines_hit = 1,
            .functions_found = 0,
            .functions_hit = 0,
        },
    };
    const passes = try write(&buf.writer, &data, .{ .color = false });
    try std.testing.expect(passes);
    try std.testing.expect(buf.written().len > 0);
}

test "summary output contains file path and percentage" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 1 },
        .{ .line = 2, .hit_count = 1 },
        .{ .line = 3, .hit_count = 0 },
        .{ .line = 4, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{
        .path = "src/parser.zig",
        .lines = @constCast(&lines),
        .functions = &.{},
    };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 4, .lines_hit = 2, .functions_found = 0, .functions_hit = 0 },
    };

    _ = try write(&buf.writer, &data, .{ .color = false });
    const out = buf.written();

    try std.testing.expect(std.mem.indexOf(u8, out, "src/parser.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "50.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "Total") != null);
}

test "summary shows functions as not measured when there is no function data" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{.{ .line = 1, .hit_count = 1 }};
    const fc = coverage.FileCoverage{ .path = "src/a.zig", .lines = @constCast(&lines), .functions = &.{} };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 1, .lines_hit = 1, .functions_found = 0, .functions_hit = 0 },
    };

    _ = try write(&buf.writer, &data, .{ .color = false });
    const out = buf.written();

    // "100.0% (0/0)" would claim every function is covered.
    try std.testing.expect(std.mem.indexOf(u8, out, "(0/0)") == null);
    try std.testing.expect(std.mem.indexOf(u8, out, "not measured") != null);
}

test "summary fail_under passes when coverage is above threshold" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 1 },
        .{ .line = 2, .hit_count = 1 },
    };
    const fc = coverage.FileCoverage{
        .path = "src/x.zig",
        .lines = @constCast(&lines),
        .functions = &.{},
    };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 2, .lines_hit = 2, .functions_found = 0, .functions_hit = 0 },
    };

    const passes = try write(&buf.writer, &data, .{ .color = false, .fail_under = 80.0 });
    try std.testing.expect(passes); // 100% >= 80%
}

test "summary fail_under fails when coverage is below threshold" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 1 },
        .{ .line = 2, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{
        .path = "src/y.zig",
        .lines = @constCast(&lines),
        .functions = &.{},
    };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 2, .lines_hit = 1, .functions_found = 0, .functions_hit = 0 },
    };

    const passes = try write(&buf.writer, &data, .{ .color = false, .fail_under = 80.0 });
    try std.testing.expect(!passes); // 50% < 80%
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "below the threshold") != null);
}

test "summary no-color output contains no ANSI escape codes" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{.{ .line = 1, .hit_count = 1 }};
    const fc = coverage.FileCoverage{
        .path = "src/z.zig",
        .lines = @constCast(&lines),
        .functions = &.{},
    };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 1, .lines_hit = 1, .functions_found = 0, .functions_hit = 0 },
    };

    _ = try write(&buf.writer, &data, .{ .color = false });
    try std.testing.expect(std.mem.indexOf(u8, buf.written(), "\x1b[") == null);
}

test "summary says how many lines were left out as not settled" {
    const alloc = std.testing.allocator;
    const lines = [_]coverage.LineCoverage{.{ .line = 1, .hit_count = 1 }};
    const fc = coverage.FileCoverage{ .path = "src/a.zig", .lines = @constCast(&lines), .functions = &.{} };
    for ([_]u32{ 0, 1, 3 }) |n| {
        var buf = std.Io.Writer.Allocating.init(alloc);
        defer buf.deinit();
        const data = coverage.CoverageData{
            .allocator = alloc,
            .files = @constCast(&[_]coverage.FileCoverage{fc}),
            .summary = .{ .lines_found = 1, .lines_hit = 1, .functions_found = 0, .functions_hit = 0, .lines_unsettled = n },
        };
        _ = try write(&buf.writer, &data, .{ .color = false });
        const shown = std.mem.indexOf(u8, buf.written(), "Not settled") != null;
        try std.testing.expectEqual(n > 0, shown);
        if (n == 1) try std.testing.expect(std.mem.indexOf(u8, buf.written(), "1 line (") != null);
        if (n == 3) try std.testing.expect(std.mem.indexOf(u8, buf.written(), "3 lines") != null);
    }
}
