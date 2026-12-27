//! HTML coverage report generator.
//!
//! Produces either a self-contained HTML file or a directory of linked pages:
//!   - an overall coverage figure,
//!   - a per-file table with coverage bars, linking to
//!   - one section per file rendering the source with line-level hit/miss
//!     coloring and Zig syntax highlighting.
//!
//! Non-coverable lines (comments, blanks, declarations that produce no code —
//! i.e. lines absent from DWARF) are shown uncolored, matching genhtml/lcov.

const std = @import("std");
const coverage = @import("../coverage.zig");

/// Cap on how much of a source file we read for rendering.
const max_source_bytes = 8 * 1024 * 1024;

/// Write a complete HTML report to `writer`. Reads each file's source from disk
/// (via `io`) to render the annotated source view; files that cannot be read
/// still appear, with a "source not available" note and their line data.
pub fn write(
    gpa: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    data: *const coverage.CoverageData,
) !void {
    const sorted = try sortedFiles(gpa, data);
    defer gpa.free(sorted);

    try writeHead(writer, null);
    try writeOverview(writer, data, sorted, null);
    for (sorted, 0..) |fc, idx| try writeSource(gpa, io, writer, fc, idx);
    try writeFoot(writer);
}

const Layout = enum { single, pages };

/// Create a fresh report directory with portable, source-tree-style page URLs.
pub fn writePages(
    gpa: std.mem.Allocator,
    io: std.Io,
    out_path: []const u8,
    data: *const coverage.CoverageData,
    source_root: ?[]const u8,
) !void {
    const sorted = try sortedFiles(gpa, data);
    defer gpa.free(sorted);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const page_paths = try arena.allocator().alloc([]const u8, sorted.len);
    for (sorted, page_paths) |fc, *path| {
        path.* = try pagePath(arena.allocator(), fc.path, source_root);
    }

    const cwd = std.Io.Dir.cwd();
    try cwd.createDir(io, out_path, .default_dir);
    const out = try cwd.openDir(io, out_path, .{ .follow_symlinks = false });
    defer out.close(io);

    try out.writeFile(io, .{
        .sub_path = "style.css",
        .data = styles,
        .flags = .{ .exclusive = true },
    });

    for (sorted, page_paths, 0..) |fc, path, idx| {
        const depth = std.mem.count(u8, path, "/");
        const file = try createPage(out, io, path);
        defer file.close(io);
        var buf: [4096]u8 = undefined;
        var fw = file.writer(io, &buf);
        const writer = &fw.interface;
        try writeHead(writer, depth);
        try writer.writeAll("<header><a href=\"");
        try writeRootLink(writer, depth, "index.html");
        try writer.writeAll("\">Coverage Report</a></header>\n");
        try writeSource(gpa, io, writer, fc, idx);
        try writeFoot(writer);
        try writer.flush();
    }

    // Publish navigation only after the stylesheet and source pages are ready.
    const index = try out.createFile(io, "index.html", .{ .exclusive = true });
    defer index.close(io);
    var buf: [4096]u8 = undefined;
    var fw = index.writer(io, &buf);
    try writeHead(&fw.interface, 0);
    try writeOverview(&fw.interface, data, sorted, page_paths);
    try fw.interface.writeAll(sort_script);
    try writeFoot(&fw.interface);
    try fw.interface.flush();
}

fn pagePath(gpa: std.mem.Allocator, path: []const u8, source_root: ?[]const u8) ![]u8 {
    var result = std.Io.Writer.Allocating.init(gpa);
    defer result.deinit();
    try result.writer.writeAll("files/");

    // Keep distinct spellings in distinct namespaces. Strip only the exact
    // project prefix and preserve all remaining components, even empty ones.
    const root = source_root orelse "";
    const in_project = root.len != 0 and path.len > root.len and
        std.mem.startsWith(u8, path, root) and (root[root.len - 1] == '/' or path[root.len] == '/');
    const relative = if (in_project) path[root.len + @as(usize, @intFromBool(root[root.len - 1] != '/')) ..] else blk: {
        const absolute = std.mem.startsWith(u8, path, "/");
        try result.writer.writeAll(if (absolute) "~a/" else "~r/");
        break :blk if (absolute) path[1..] else path;
    };

    var components = std.mem.splitScalar(u8, relative, '/');
    while (components.next()) |component| {
        const leaf = components.peek() == null;
        try writePageComponent(&result.writer, component, leaf);
        try result.writer.writeAll(if (leaf) ".html" else "/");
    }
    return result.toOwnedSlice();
}

fn writePageComponent(writer: *std.Io.Writer, component: []const u8, leaf: bool) !void {
    if (component.len == 0) return writer.writeAll("~empty");

    // At most 240 bytes after escaping. The markers cannot occur in ordinary
    // components and keep a split name distinct from actual directories.
    const chunk_size = 80;
    var rest = component;
    while (rest.len > chunk_size) {
        try writer.writeAll("~p");
        try writePageChunk(writer, rest[0..chunk_size], false);
        try writer.writeByte('/');
        rest = rest[chunk_size..];
    }
    if (rest.len != component.len) try writer.writeAll("~s");
    try writePageChunk(writer, rest, leaf);
}

fn writePageChunk(writer: *std.Io.Writer, chunk: []const u8, leaf: bool) !void {
    const stem = chunk[0 .. std.mem.indexOfScalar(u8, chunk, '.') orelse chunk.len];
    const device = std.mem.eql(u8, stem, "con") or std.mem.eql(u8, stem, "prn") or
        std.mem.eql(u8, stem, "aux") or std.mem.eql(u8, stem, "nul") or
        (stem.len == 4 and stem[3] >= '0' and stem[3] <= '9' and
            (std.mem.startsWith(u8, stem, "com") or std.mem.startsWith(u8, stem, "lpt")));
    // File names always end in .html. Reserve that suffix for files.
    const html_dot = if (!leaf and std.mem.endsWith(u8, chunk, ".html")) chunk.len - 5 else chunk.len;
    const hex = "0123456789abcdef";
    for (chunk, 0..) |byte, i| {
        const safe = switch (byte) {
            'a'...'z', '0'...'9', '-', '_' => !(i == 0 and device),
            '.' => i != 0 and i + 1 != chunk.len and i != html_dot,
            else => false,
        };
        // Using only lowercase ASCII and no URL delimiters makes the disk path
        // and href identical, even on case-folding or normalizing filesystems.
        if (safe) {
            try writer.writeByte(byte);
        } else {
            try writer.writeAll(&.{ '~', hex[byte >> 4], hex[byte & 15] });
        }
    }
}

fn createPage(root: std.Io.Dir, io: std.Io, path: []const u8) !std.Io.File {
    var parent = root;
    defer if (parent.handle != root.handle) parent.close(io);

    // Open one component at a time so no intermediate symlink is followed.
    var components = std.mem.splitScalar(u8, path, '/');
    while (components.next()) |component| {
        if (components.peek() == null) return parent.createFile(io, component, .{ .exclusive = true });
        parent.createDir(io, component, .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const child = try parent.openDir(io, component, .{ .follow_symlinks = false });
        if (parent.handle != root.handle) parent.close(io);
        parent = child;
    }
    unreachable;
}

fn writeRootLink(writer: *std.Io.Writer, depth: usize, name: []const u8) !void {
    for (0..depth) |_| try writer.writeAll("../");
    try writer.writeAll(name);
}

fn sortedFiles(gpa: std.mem.Allocator, data: *const coverage.CoverageData) ![]*const coverage.FileCoverage {
    const sorted = try gpa.alloc(*const coverage.FileCoverage, data.files.len);
    for (data.files, sorted) |*fc, *entry| entry.* = fc;
    std.mem.sort(*const coverage.FileCoverage, sorted, {}, struct {
        fn lt(_: void, a: *const coverage.FileCoverage, b: *const coverage.FileCoverage) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lt);
    return sorted;
}

fn writeSource(
    gpa: std.mem.Allocator,
    io: std.Io,
    writer: *std.Io.Writer,
    fc: *const coverage.FileCoverage,
    idx: usize,
) !void {
    const source = readSource(gpa, io, fc.path);
    defer if (source) |s| gpa.free(s);
    try renderFile(gpa, writer, fc, idx, source);
}

fn readSource(gpa: std.mem.Allocator, io: std.Io, path: []const u8) ?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, std.Io.Limit.limited(max_source_bytes)) catch null;
}

// ---------------------------------------------------------------------------
// Per-file line statistics
// ---------------------------------------------------------------------------

const Stats = struct {
    hit: usize,
    found: usize,

    fn percent(self: Stats) f64 {
        if (self.found == 0) return 100.0;
        return @as(f64, @floatFromInt(self.hit)) / @as(f64, @floatFromInt(self.found)) * 100.0;
    }

    fn shown(self: Stats) f64 {
        return coverage.shownPercent(self.hit, self.found, 1);
    }
};

fn lineStats(fc: *const coverage.FileCoverage) Stats {
    var hit: usize = 0;
    for (fc.lines) |lc| if (lc.hit_count > 0) {
        hit += 1;
    };
    return .{ .hit = hit, .found = fc.lines.len };
}

/// CSS class bucketing a percentage into high/mid/low (matches summary colors).
fn pctClass(pct: f64) []const u8 {
    if (pct >= 80.0) return "high";
    if (pct >= 60.0) return "mid";
    return "low";
}

// ---------------------------------------------------------------------------
// Overview: header + file table
// ---------------------------------------------------------------------------

fn writeOverview(
    writer: *std.Io.Writer,
    data: *const coverage.CoverageData,
    sorted: []const *const coverage.FileCoverage,
    page_paths: ?[]const []const u8,
) !void {
    const layout: Layout = if (page_paths == null) .single else .pages;
    const total_pct = data.summary.linePercent();
    try writer.writeAll("<header>\n<h1>Coverage Report</h1>\n");
    try writer.print(
        "<div class=\"overall {s}\">{d:.1}% <span>({d}/{d} lines)</span></div>\n",
        .{ pctClass(total_pct), coverage.shownPercent(data.summary.lines_hit, data.summary.lines_found, 1), data.summary.lines_hit, data.summary.lines_found },
    );

    if (data.summary.functions_found > 0) {
        try writer.print("<p>{d}/{d} functions</p>\n", .{ data.summary.functions_hit, data.summary.functions_found });
    }
    try writer.writeAll("</header>\n");

    switch (layout) {
        .single => try writer.writeAll("<table class=\"files\">\n<thead><tr><th>File</th><th>Coverage</th><th class=\"num\">Lines</th></tr></thead>\n<tbody>\n"),
        .pages => {
            try writer.writeAll("<table class=\"files\" id=\"file-coverage\">\n<thead><tr><th scope=\"col\">File</th>");
            for ([_][]const u8{ "Lines", "Branches", "Functions" }) |label| {
                try writer.print("<th scope=\"col\" class=\"num\"><button type=\"button\" disabled>{s}<span aria-hidden=\"true\"></span></button></th>", .{label});
            }
            try writer.writeAll("</tr></thead>\n<tbody>\n");
        },
    }
    for (sorted, 0..) |fc, idx| {
        try writer.writeAll("<tr><td class=\"path\"><a href=\"");
        switch (layout) {
            .single => try writer.print("#f{d}", .{idx}),
            .pages => try writer.writeAll(page_paths.?[idx]),
        }
        try writer.writeAll("\">");
        try escape(writer, fc.path);
        try writer.writeAll("</a></td>");
        const lines = lineStats(fc);
        switch (layout) {
            .single => try writer.print(
                "<td class=\"bar {s}\"><div class=\"track\"><div class=\"fill\" style=\"width:{d:.1}%\"></div></div><span>{d:.1}%</span></td><td class=\"num\">{d}/{d}</td>",
                .{ pctClass(lines.percent()), lines.shown(), lines.shown(), lines.hit, lines.found },
            ),
            .pages => {
                const functions = fc.functionCounts();
                try writeCoverageCell(writer, lines);
                // The coverage model has no per-file branch counts.
                try writeCoverageCell(writer, .{ .hit = 0, .found = 0 });
                try writeCoverageCell(writer, .{ .hit = functions.hit, .found = functions.found });
            },
        }
        try writer.writeAll("</tr>\n");
    }
    try writer.writeAll("</tbody>\n</table>\n");
}

fn writeCoverageCell(writer: *std.Io.Writer, stats: Stats) !void {
    if (stats.found == 0) return writer.writeAll("<td class=\"num\">not measured</td>");
    const pct = stats.percent();
    try writer.print(
        "<td class=\"num {s}\" data-ratio=\"{d}/{d}\">{d:.1}% ({d}/{d})</td>",
        .{ pctClass(pct), stats.hit, stats.found, stats.shown(), stats.hit, stats.found },
    );
}

const sort_script =
    \\<script>
    \\(() => {
    \\  const table = document.getElementById("file-coverage");
    \\  const body = table.tBodies[0];
    \\  const rows = Array.from(body.rows);
    \\  const headers = Array.from(table.tHead.rows[0].cells).slice(1);
    \\  headers.forEach((header) => {
    \\    const button = header.querySelector("button");
    \\    button.disabled = false;
    \\    button.addEventListener("click", () => {
    \\      const ascending = header.getAttribute("aria-sort") === "descending";
    \\      const sorted = rows.map((row, index) => {
    \\        const ratio = row.cells[header.cellIndex].dataset.ratio;
    \\        return { row, index, counts: ratio ? ratio.split("/").map(BigInt) : null };
    \\      });
    \\      sorted.sort((a, b) => {
    \\        if (!a.counts || !b.counts) {
    \\          if (a.counts) return -1;
    \\          if (b.counts) return 1;
    \\          return a.index - b.index;
    \\        }
    \\        const left = a.counts[0] * b.counts[1];
    \\        const right = b.counts[0] * a.counts[1];
    \\        const order = left < right ? -1 : left > right ? 1 : 0;
    \\        return (ascending ? order : -order) || a.index - b.index;
    \\      });
    \\      for (const entry of sorted) body.appendChild(entry.row);
    \\      for (const column of headers) {
    \\        column.removeAttribute("aria-sort");
    \\        column.querySelector("span").textContent = "";
    \\      }
    \\      header.setAttribute("aria-sort", ascending ? "ascending" : "descending");
    \\      button.querySelector("span").textContent = ascending ? " ↑" : " ↓";
    \\    });
    \\  });
    \\})();
    \\</script>
    \\
;

// ---------------------------------------------------------------------------
// Per-file source section
// ---------------------------------------------------------------------------

fn renderFile(
    gpa: std.mem.Allocator,
    writer: *std.Io.Writer,
    fc: *const coverage.FileCoverage,
    idx: usize,
    source: ?[]const u8,
) !void {
    const st = lineStats(fc);
    try writer.print("<section class=\"file\" id=\"f{d}\">\n<h2>", .{idx});
    try escape(writer, fc.path);
    try writer.print(
        "</h2>\n<div class=\"filepct {s}\">{d:.1}% <span>({d}/{d} lines)</span></div>\n",
        .{ pctClass(st.percent()), st.shown(), st.hit, st.found },
    );

    if (fc.functions.len > 0) {
        const functions = fc.functionCounts();
        if (functions.found > 0) try writer.print("<p>{d}/{d} functions covered</p>\n", .{ functions.hit, functions.found });
        for ([_]bool{ true, false }) |measured| {
            const count = if (measured) functions.found - functions.hit else fc.functions.len - functions.found;
            if (count == 0) continue;
            try writer.print("<h3>{s}</h3>\n<ul>\n", .{if (measured) "Uncovered functions" else "Unmeasured functions"});
            for (fc.functions) |f| {
                if ((f.hit_count != null) != measured or (f.hit_count orelse 0) > 0) continue;
                try writer.writeAll("<li><code>");
                try escape(writer, f.name);
                try writer.writeAll("</code> <span>");
                try escape(writer, fc.path);
                try writer.print(":{d}</span></li>\n", .{f.start_line});
            }
            try writer.writeAll("</ul>\n");
        }
    }

    if (source) |src| {
        // Map of coverable line -> hit count. Presence = coverable.
        var hits: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer hits.deinit(gpa);
        for (fc.lines) |lc| try hits.put(gpa, lc.line, lc.hit_count);

        const highlighted = try highlightSource(gpa, src);
        defer gpa.free(highlighted);

        // Split the highlighted HTML into lines. Highlight spans never cross a
        // newline (Zig tokens and comments are single-line), so each segment is
        // balanced HTML. Drop a trailing empty segment from a final newline.
        var segs: std.ArrayList([]const u8) = .empty;
        defer segs.deinit(gpa);
        var it = std.mem.splitScalar(u8, highlighted, '\n');
        while (it.next()) |seg| try segs.append(gpa, seg);
        if (segs.items.len > 1 and segs.items[segs.items.len - 1].len == 0) _ = segs.pop();

        try writer.writeAll("<table class=\"source\">\n");
        var line_no: u32 = 1;
        for (segs.items) |seg| {
            var hcbuf: [16]u8 = undefined;
            var row_cls: []const u8 = "non";
            var hc_cell: []const u8 = "";
            if (hits.get(line_no)) |hc| {
                row_cls = if (hc > 0) "hit" else "miss";
                hc_cell = std.fmt.bufPrint(&hcbuf, "{d}", .{hc}) catch "";
            }
            try writer.print(
                "<tr class=\"{s}\"><td class=\"ln\">{d}</td><td class=\"hc\">{s}</td><td class=\"src\">{s}</td></tr>\n",
                .{ row_cls, line_no, hc_cell, seg },
            );
            line_no += 1;
        }
        try writer.writeAll("</table>\n");
    } else {
        try writer.writeAll("<p class=\"unavail\">Source file not available. Line coverage:</p>\n<table class=\"source\">\n");
        for (fc.lines) |lc| {
            const row_cls: []const u8 = if (lc.hit_count > 0) "hit" else "miss";
            try writer.print(
                "<tr class=\"{s}\"><td class=\"ln\">{d}</td><td class=\"hc\">{d}</td><td class=\"src\"></td></tr>\n",
                .{ row_cls, lc.line, lc.hit_count },
            );
        }
        try writer.writeAll("</table>\n");
    }
    try writer.writeAll("</section>\n");
}

// ---------------------------------------------------------------------------
// Syntax highlighting
// ---------------------------------------------------------------------------

/// Render `src` to HTML with Zig syntax highlighting and HTML escaping.
/// Newlines are preserved and no `<span>` crosses one, so the result can be
/// split by '\n' into balanced per-line fragments. Caller owns the result.
fn highlightSource(gpa: std.mem.Allocator, src: []const u8) ![]const u8 {
    const srcz = try gpa.allocSentinel(u8, src.len, 0);
    defer gpa.free(srcz);
    @memcpy(srcz, src);

    var out = std.Io.Writer.Allocating.init(gpa);
    defer out.deinit();
    const w = &out.writer;

    var tok = std.zig.Tokenizer.init(srcz);
    var cursor: usize = 0;
    while (true) {
        const t = tok.next();
        if (t.tag == .eof) break;
        // Whitespace / regular comments live in the gap before the token.
        try emitGap(w, srcz[cursor..t.loc.start]);
        const text = srcz[t.loc.start..t.loc.end];
        if (classForTag(t.tag)) |cls| {
            try w.print("<span class=\"{s}\">", .{cls});
            try escape(w, text);
            try w.writeAll("</span>");
        } else {
            try escape(w, text);
        }
        cursor = t.loc.end;
    }
    try emitGap(w, srcz[cursor..]);

    return gpa.dupe(u8, out.written());
}

/// Emit inter-token text (whitespace + regular `//` comments). Inside a gap a
/// `//` can only begin a comment (strings/doc-comments are their own tokens),
/// so each `//` runs to end of line as a comment.
fn emitGap(w: *std.Io.Writer, text: []const u8) !void {
    var rest = text;
    while (rest.len > 0) {
        if (std.mem.indexOf(u8, rest, "//")) |idx| {
            try escape(w, rest[0..idx]);
            const after = rest[idx..];
            const nl = std.mem.indexOfScalar(u8, after, '\n') orelse after.len;
            try w.writeAll("<span class=\"c\">");
            try escape(w, after[0..nl]);
            try w.writeAll("</span>");
            rest = after[nl..];
        } else {
            try escape(w, rest);
            break;
        }
    }
}

fn classForTag(tag: std.zig.Token.Tag) ?[]const u8 {
    if (std.mem.startsWith(u8, @tagName(tag), "keyword_")) return "k";
    return switch (tag) {
        .string_literal, .char_literal, .multiline_string_literal_line => "s",
        .number_literal => "n",
        .builtin => "b",
        .doc_comment, .container_doc_comment => "c",
        else => null,
    };
}

fn escape(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| switch (ch) {
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        '&' => try w.writeAll("&amp;"),
        '"' => try w.writeAll("&quot;"),
        else => try w.writeByte(ch),
    };
}

// ---------------------------------------------------------------------------
// Static shell (head + styles, footer)
// ---------------------------------------------------------------------------

fn writeHead(writer: *std.Io.Writer, depth: ?usize) !void {
    try writer.writeAll(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<title>zig-cov coverage</title>
        \\
    );
    if (depth) |levels| {
        try writer.writeAll("<link rel=\"stylesheet\" href=\"");
        try writeRootLink(writer, levels, "style.css");
        try writer.writeAll("\">\n");
    } else {
        try writer.writeAll("<style>\n");
        try writer.writeAll(styles);
        try writer.writeAll("</style>\n");
    }
    try writer.writeAll(
        \\</head>
        \\<body>
        \\
    );
}

const styles =
    \\:root{color-scheme:light dark}
    \\*{box-sizing:border-box}
    \\body{margin:0;font-family:-apple-system,system-ui,Segoe UI,sans-serif;background:#fff;color:#1a1a1a;line-height:1.5}
    \\header{padding:1.5rem 2rem;border-bottom:1px solid #d8dee4}
    \\h1{margin:0 0 .3rem;font-size:1.35rem}
    \\.overall{font-size:2rem;font-weight:700}
    \\.overall span{font-size:1rem;font-weight:400;opacity:.65}
    \\.high{color:#1a7f37}.mid{color:#9a6700}.low{color:#cf222e}
    \\table.files{border-collapse:collapse;width:100%;font-size:14px}
    \\table.files th,table.files td{text-align:left;padding:.4rem 2rem;border-bottom:1px solid #eaecef}
    \\table.files th{font-size:12px;text-transform:uppercase;letter-spacing:.04em;opacity:.6}
    \\table.files td.num,table.files th.num{text-align:right;font-variant-numeric:tabular-nums;opacity:.8}
    \\td.path a{color:inherit;text-decoration:none}td.path a:hover{text-decoration:underline}
    \\td.bar{display:flex;align-items:center;gap:.6rem}
    \\td.bar .track{flex:1;max-width:180px;height:8px;border-radius:4px;background:#e6e8eb;overflow:hidden}
    \\td.bar .fill{height:100%}
    \\td.bar.high .fill{background:#2da44e}td.bar.mid .fill{background:#d4a72c}td.bar.low .fill{background:#e5534b}
    \\td.bar span{font-variant-numeric:tabular-nums;min-width:3.4rem}
    \\section.file{margin:2rem;border:1px solid #d8dee4;border-radius:8px;overflow:hidden}
    \\section.file h2{margin:0;padding:.7rem 1rem;font-size:13px;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;background:#f6f8fa;border-bottom:1px solid #d8dee4;word-break:break-all}
    \\.filepct{padding:.4rem 1rem;font-size:13px;font-weight:600;border-bottom:1px solid #eaecef}
    \\.filepct span{font-weight:400;opacity:.65}
    \\.unavail{padding:.6rem 1rem;opacity:.7;font-style:italic}
    \\table.source{border-collapse:collapse;width:100%;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:12.5px;overflow-x:auto}
    \\table.source td{padding:0 .5rem;vertical-align:top}
    \\td.ln,td.hc{text-align:right;color:#8c959f;user-select:none;width:1%;white-space:nowrap}
    \\td.src{white-space:pre;width:100%}
    \\tr.hit{background:rgba(45,164,78,.12)}tr.miss{background:rgba(229,83,75,.14)}
    \\tr.hit td.hc{color:#1a7f37}tr.miss td.hc{color:#cf222e;font-weight:600}
    \\.k{color:#cf222e}.s{color:#0a3069}.n{color:#0550ae}.b{color:#8250df}.c{color:#6e7781;font-style:italic}
    \\footer{padding:1.5rem 2rem;font-size:12px;opacity:.55}
    \\@media (prefers-color-scheme:dark){
    \\body{background:#0d1117;color:#c9d1d9}
    \\header,section.file{border-color:#30363d}
    \\table.files th,table.files td,.filepct,.overall span{border-color:#21262d}
    \\.high{color:#3fb950}.mid{color:#d29922}.low{color:#f85149}
    \\section.file h2{background:#161b22;border-color:#30363d}
    \\td.bar .track{background:#21262d}
    \\.k{color:#ff7b72}.s{color:#a5d6ff}.n{color:#79c0ff}.b{color:#d2a8ff}.c{color:#8b949e}
    \\}
    \\
;

fn writeFoot(writer: *std.Io.Writer) !void {
    try writer.writeAll("<footer>Generated by <a href=\"https://github.com/ericsssan/zcov\">zig-cov</a></footer>\n</body>\n</html>\n");
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "html-pages writes deterministic links and rejects an existing output root" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const src_path = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(src_path);
    const source = try std.fs.path.join(alloc, &.{ src_path, "Demo.zig" });
    defer alloc.free(source);
    try tmp.dir.writeFile(io, .{ .sub_path = "Demo.zig", .data = "const sample = 1;\n" });
    const report = try std.fs.path.join(alloc, &.{ src_path, "report" });
    defer alloc.free(report);

    var lines = [_]coverage.LineCoverage{.{ .line = 1, .hit_count = 1 }};
    var functions = [_]coverage.FunctionCoverage{
        .{ .name = "hit", .start_line = 1, .hit_count = 7 },
        .{ .name = "miss", .start_line = 2, .hit_count = 0 },
    };
    // Deliberately unsorted, with source pages at different depths.
    var files = [_]coverage.FileCoverage{
        .{ .path = "other/demo.zig", .lines = &lines, .functions = &.{} },
        .{ .path = source, .lines = &lines, .functions = &functions },
        .{ .path = "../<outside>.zig", .lines = &lines, .functions = &.{} },
    };
    const data: coverage.CoverageData = .{
        .allocator = alloc,
        .files = &files,
        .summary = .{ .lines_found = 3, .lines_hit = 3, .functions_found = 2, .functions_hit = 1 },
    };
    try writePages(alloc, io, report, &data, src_path);
    try std.testing.expectError(error.PathAlreadyExists, writePages(alloc, io, report, &data, src_path));

    const dir = try tmp.dir.openDir(io, "report", .{});
    defer dir.close(io);
    var buf: [4096]u8 = undefined;
    const index = try dir.readFile(io, "index.html", &buf);
    try std.testing.expect(std.mem.indexOf(u8, index, "href=\"style.css\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, index, "<section") == null);
    try std.testing.expect(std.mem.indexOf(u8, index, sort_script) != null);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, index, "data-ratio=\"1/1\">100.0% (1/1)"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, index, "data-ratio=\"1/2\">50.0% (1/2)"));
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, index, ">not measured</td>"));
    const sorted = try sortedFiles(alloc, &data);
    defer alloc.free(sorted);
    const names = [_][]const u8{
        "files/~r/~2e~2e/~3coutside~3e.zig.html",
        "files/~44emo.zig.html",
        "files/~r/other/demo.zig.html",
    };
    var index_tail = index;
    for (sorted, names) |fc, name| {
        var expected = std.Io.Writer.Allocating.init(alloc);
        defer expected.deinit();
        try expected.writer.print("href=\"{s}\">", .{name});
        try escape(&expected.writer, fc.path);
        const offset = std.mem.indexOf(u8, index_tail, expected.written()) orelse return error.TestExpectedEqual;
        index_tail = index_tail[offset + expected.written().len ..];
        var page_buf: [4096]u8 = undefined;
        const page = try dir.readFile(io, name, &page_buf);
        const prefix = if (std.mem.eql(u8, fc.path, source)) "../" else "../../../";
        for ([_][]const u8{ "style.css", "index.html" }) |target| {
            var link_buf: [64]u8 = undefined;
            const link = try std.fmt.bufPrint(&link_buf, "href=\"{s}{s}\"", .{ prefix, target });
            try std.testing.expect(std.mem.indexOf(u8, page, link) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, page, "<script>") == null);
        try std.testing.expect(std.mem.indexOf(u8, page, "class=\"hit\"") != null);
        try std.testing.expectEqual(std.mem.eql(u8, fc.path, source), std.mem.indexOf(u8, page, "sample") != null);
    }
    try std.testing.expect((try dir.readFile(io, "style.css", &buf)).len > 0);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "<outside>.zig", .{}));
}

test "html-pages refuses an output symlink" {
    const alloc = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "outside", "report", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, ".", alloc);
    defer alloc.free(root);
    const report = try std.fs.path.join(alloc, &.{ root, "report" });
    defer alloc.free(report);
    const data: coverage.CoverageData = .{
        .allocator = alloc,
        .files = &.{},
        .summary = .{ .lines_found = 0, .lines_hit = 0, .functions_found = 0, .functions_hit = 0 },
    };
    try std.testing.expectError(error.PathAlreadyExists, writePages(alloc, io, report, &data, null));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/index.html", .{}));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/style.css", .{}));
}

test "html-pages uses distinct portable source tree paths" {
    const io = std.testing.io;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_chunk: [80]u8 = @splat('x');
    const cases = [_]struct { source: []const u8, page: []const u8 }{
        .{ .source = "/proj/src/foo.zig", .page = "files/src/foo.zig.html" },
        .{ .source = "/proj/src/Foo.zig", .page = "files/src/~46oo.zig.html" },
        .{ .source = "/proj/src/~46oo.zig", .page = "files/src/~7e46oo.zig.html" },
        .{ .source = "/proj/src/foo.zig.html/x", .page = "files/src/foo.zig~2ehtml/x.html" },
        .{ .source = "/proj/src/foo.zig/x", .page = "files/src/foo.zig/x.html" },
        .{ .source = "/proj/src/é.zig", .page = "files/src/~c3~a9.zig.html" },
        .{ .source = "/proj/src/e\u{0301}.zig", .page = "files/src/e~cc~81.zig.html" },
        .{ .source = "/proj/src/a%2f #?&\"\\.zig", .page = "files/src/a~252f~20~23~3f~26~22~5c.zig.html" },
        .{ .source = "/proj/con/lpt1.zig", .page = "files/~63on/~6cpt1.zig.html" },
        .{ .source = "/proj/index.html/style.css", .page = "files/index~2ehtml/style.css.html" },
        .{ .source = "/proj/src//foo.zig", .page = "files/src/~empty/foo.zig.html" },
        .{ .source = "/proj/../src/foo.zig", .page = "files/~2e~2e/src/foo.zig.html" },
        .{ .source = "/project/src/foo.zig", .page = "files/~a/project/src/foo.zig.html" },
        .{ .source = "src/foo.zig", .page = "files/~r/src/foo.zig.html" },
        .{ .source = "src/foo.zig.", .page = "files/~r/src/foo.zig~2e.html" },
        .{ .source = "/proj/" ++ long_chunk ++ "x", .page = "files/~p" ++ long_chunk ++ "/~sx.html" },
    };
    for (cases) |case| {
        const path = try pagePath(alloc, case.source, "/proj");
        defer alloc.free(path);
        try std.testing.expectEqualStrings(case.page, path);
        const file = try createPage(tmp.dir, io, path);
        file.close(io);
    }
}

test "html-pages refuses symlinks inside the output tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "files", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.symLink(io, "../outside", "files/src", .{ .is_directory = true });
    if (createPage(tmp.dir, io, "files/src/page.html")) |file| {
        file.close(io);
        return error.TestUnexpectedResult;
    } else |err| try std.testing.expect(err == error.NotDir or err == error.SymLinkLoop);
    try tmp.dir.symLink(io, "../outside/page.html", "files/page.html", .{});
    try std.testing.expectError(error.PathAlreadyExists, createPage(tmp.dir, io, "files/page.html"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "outside/page.html", .{}));
}

test "highlightSource highlights keywords, numbers, and comments" {
    const alloc = std.testing.allocator;
    const hl = try highlightSource(alloc, "const x = 5; // note\n");
    defer alloc.free(hl);
    try std.testing.expect(std.mem.indexOf(u8, hl, "<span class=\"k\">const</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, hl, "<span class=\"n\">5</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, hl, "<span class=\"c\">// note</span>") != null);
}

test "highlightSource escapes HTML metacharacters" {
    const alloc = std.testing.allocator;
    const hl = try highlightSource(alloc, "if (b < c and d > e) {}");
    defer alloc.free(hl);
    try std.testing.expect(std.mem.indexOf(u8, hl, "&lt;") != null);
    try std.testing.expect(std.mem.indexOf(u8, hl, "&gt;") != null);
    // The raw '<' must not survive as a bare character between tokens.
    try std.testing.expect(std.mem.indexOf(u8, hl, " < ") == null);
}

test "highlightSource highlights strings and builtins" {
    const alloc = std.testing.allocator;
    const hl = try highlightSource(alloc, "const s = @import(\"std\");");
    defer alloc.free(hl);
    try std.testing.expect(std.mem.indexOf(u8, hl, "<span class=\"b\">@import</span>") != null);
    try std.testing.expect(std.mem.indexOf(u8, hl, "<span class=\"s\">&quot;std&quot;</span>") != null);
}

test "highlightSource preserves line count for splitting" {
    const alloc = std.testing.allocator;
    const src = "const a = 1;\nconst b = 2;\nconst c = 3;";
    const hl = try highlightSource(alloc, src);
    defer alloc.free(hl);
    var n: usize = 1;
    for (hl) |ch| if (ch == '\n') {
        n += 1;
    };
    try std.testing.expectEqual(@as(usize, 3), n);
}

test "renderFile marks hit, miss, and non-coverable rows" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    // Line 1 hit, line 3 miss; line 2 is not in the map (non-coverable).
    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 4 },
        .{ .line = 3, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{ .path = "x.zig", .lines = @constCast(&lines), .functions = &.{} };
    const src = "const a = 1;\n// a comment\nconst c = 3;\n";

    try renderFile(alloc, &buf.writer, &fc, 0, src);
    const out = buf.written();

    try std.testing.expect(std.mem.indexOf(u8, out, "id=\"f0\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tr class=\"hit\"><td class=\"ln\">1</td><td class=\"hc\">4</td>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tr class=\"non\"><td class=\"ln\">2</td>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tr class=\"miss\"><td class=\"ln\">3</td><td class=\"hc\">0</td>") != null);
}

test "renderFile falls back cleanly when source is null" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 7, .hit_count = 2 },
        .{ .line = 9, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{ .path = "gone.zig", .lines = @constCast(&lines), .functions = &.{} };

    try renderFile(alloc, &buf.writer, &fc, 1, null);
    const out = buf.written();

    try std.testing.expect(std.mem.indexOf(u8, out, "not available") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "gone.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tr class=\"hit\"><td class=\"ln\">7</td>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<tr class=\"miss\"><td class=\"ln\">9</td>") != null);
}

test "writeHead emits a self-contained document shell" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();
    try writeHead(&buf.writer, null);
    const out = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "<!DOCTYPE html>") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "<style>") != null);
    // No external assets.
    try std.testing.expect(std.mem.indexOf(u8, out, "http://") == null);
}

test "writeOverview lists files with coverage" {
    const alloc = std.testing.allocator;
    var buf = std.Io.Writer.Allocating.init(alloc);
    defer buf.deinit();

    const lines = [_]coverage.LineCoverage{
        .{ .line = 1, .hit_count = 1 },
        .{ .line = 2, .hit_count = 0 },
    };
    const fc = coverage.FileCoverage{ .path = "src/demo.zig", .lines = @constCast(&lines), .functions = &.{} };
    const data = coverage.CoverageData{
        .allocator = alloc,
        .files = @constCast(&[_]coverage.FileCoverage{fc}),
        .summary = .{ .lines_found = 2, .lines_hit = 1, .functions_found = 0, .functions_hit = 0 },
    };
    try writeOverview(&buf.writer, &data, &.{&data.files[0]}, null);
    const out = buf.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "src/demo.zig") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "50.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "href=\"#f0\"") != null);
}
