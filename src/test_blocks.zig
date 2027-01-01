//! Finds the lines of `test` declarations, for `--exclude-tests`.
//!
//! `test` is a keyword, so a field or declaration of that name has to be
//! written `@"test"` and is an identifier to the tokenizer. A `test` keyword
//! therefore always starts a test declaration, and braces inside strings and
//! comments are never brace tokens.

const std = @import("std");
const Sources = @import("sources.zig").Sources;

/// Inclusive line range, 1-based: the `test` keyword to its closing brace.
pub const Span = struct {
    start_line: u32,
    end_line: u32,
};

/// Spans of every test declaration in `source`, in source order. A test whose
/// closing brace is missing yields no span; `unclosed` is set to the line of its
/// `test` keyword. Caller owns the result.
pub fn find(gpa: std.mem.Allocator, source: [:0]const u8, unclosed: *?u32) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);

    var tok = std.zig.Tokenizer.init(source);
    var scanned: usize = 0;
    var line: u32 = 1;
    // Line of the `test` keyword of the declaration being read, if any.
    var start: ?u32 = null;
    var depth: u32 = 0; // brace depth inside that declaration

    while (true) {
        const t = tok.next();
        while (scanned < t.loc.start) : (scanned += 1) {
            if (source[scanned] == '\n') line += 1;
        }
        switch (t.tag) {
            .eof => break,
            .keyword_test => if (start == null) {
                start = line;
            },
            .l_brace => if (start != null) {
                depth += 1;
            },
            .r_brace => if (start != null and depth > 0) {
                depth -= 1;
                if (depth == 0) {
                    try out.append(gpa, .{ .start_line = start.?, .end_line = line });
                    start = null;
                }
            },
            else => {},
        }
    }

    unclosed.* = start;
    return out.toOwnedSlice(gpa);
}

/// Answers whether a source line belongs to a test, reading each file once.
pub const Lines = struct {
    gpa: std.mem.Allocator,
    sources: *Sources,
    /// Destination for unclosed-test warnings. Defaults to stderr.
    warning_writer: ?*std.Io.Writer = null,
    /// file path → what was read from it.
    files: std.StringHashMapUnmanaged(File) = .empty,
    /// When the test binary being reported was built, if known.
    built: ?std.Io.Timestamp = null,
    /// Whether the lines of some file could not be told.
    failed: bool = false,

    const File = struct {
        spans: []Span,
        modified: std.Io.Timestamp,
        warned: bool = false,
    };

    pub fn deinit(self: *Lines) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.spans);
        }
        self.files.deinit(self.gpa);
    }

    /// Set `built` from the test binary that the next lines come from.
    pub fn setBinary(self: *Lines, path: []const u8) void {
        const stat = std.Io.Dir.cwd().statFile(self.sources.io, path, .{}) catch null;
        self.built = if (stat) |st| st.mtime else null;
    }

    /// The spans used to filter this file, in source order. Does not read it again.
    pub fn cachedSpans(self: *const Lines, path: []const u8) []const Span {
        const file = self.files.get(path) orelse return &.{};
        return file.spans;
    }

    /// A file that cannot be read is an error: its test lines would otherwise
    /// be counted although the user asked for them to be left out. Line 0
    /// (unknown) is in no test, and neither is any line of a file that is not
    /// Zig source.
    pub fn contains(self: *Lines, path: []const u8, line: u32) !bool {
        if (line == 0 or !std.mem.endsWith(u8, path, ".zig")) return false;
        const file = self.files.getPtr(path) orelse try self.load(path);
        // The tests of an edited file may not be where they were when the
        // binary was built, so code outside them could be left out.
        if (!file.warned) if (self.built) |built| if (file.modified.nanoseconds > built.nanoseconds) {
            file.warned = true;
            std.debug.print(
                "zig-cov: warning: --exclude-tests: '{s}' was modified after the test binary was built; if its contents changed, rerun the tests\n",
                .{path},
            );
        };
        for (file.spans) |s| {
            if (line >= s.start_line and line <= s.end_line) return true;
        }
        return false;
    }

    fn load(self: *Lines, path: []const u8) !*File {
        errdefer self.failed = true;
        const source = switch (try self.sources.read(path)) {
            .text => |text| text,
            .unreadable => |err| {
                std.debug.print("zig-cov: --exclude-tests: cannot read '{s}': {t}\n", .{ path, err });
                return error.TestSourceUnreadable;
            },
        };

        const stat = std.Io.Dir.cwd().statFile(self.sources.io, path, .{}) catch |err| {
            std.debug.print("zig-cov: --exclude-tests: cannot read '{s}': {t}\n", .{ path, err });
            return error.TestSourceUnreadable;
        };
        var unclosed: ?u32 = null;
        const spans = try find(self.gpa, source, &unclosed);
        errdefer self.gpa.free(spans);
        const key = try self.gpa.dupe(u8, path);
        errdefer self.gpa.free(key);
        const entry = try self.files.getOrPut(self.gpa, key);
        entry.value_ptr.* = .{ .spans = spans, .modified = stat.mtime };
        // Printed once: each file is loaded once.
        if (unclosed) |line| {
            var buffer: [64]u8 = undefined;
            const writer = self.warning_writer orelse &std.debug.lockStderr(&buffer).file_writer.interface;
            defer if (self.warning_writer == null) std.debug.unlockStderr();
            writer.print(
                "zig-cov: warning: --exclude-tests: '{s}': the test at line {d} has no closing brace. The filter keeps lines from there to the end of the file.\n",
                .{ path, line },
            ) catch {};
        }
        return entry.value_ptr;
    }
};

fn expectSpans(source: [:0]const u8, expected: []const Span) !void {
    var unclosed: ?u32 = null;
    const spans = try find(std.testing.allocator, source, &unclosed);
    defer std.testing.allocator.free(spans);
    try std.testing.expectEqualSlices(Span, expected, spans);
    try std.testing.expectEqual(null, unclosed);
}

test "named, unnamed and declaration tests" {
    try expectSpans(
        \\fn f() void {}
        \\test "named" {
        \\    f();
        \\}
        \\test {
        \\    f();
        \\}
        \\test f {
        \\    f();
        \\}
        \\fn g() void {}
    , &.{
        .{ .start_line = 2, .end_line = 4 },
        .{ .start_line = 5, .end_line = 7 },
        .{ .start_line = 8, .end_line = 10 },
    });
}

test "nested braces, and a test inside a container" {
    try expectSpans(
        \\const S = struct {
        \\    test "inner" {
        \\        const T = struct {
        \\            fn f(x: u8) void {
        \\                if (x > 0) {}
        \\            }
        \\        };
        \\        T.f(1);
        \\    }
        \\    fn g() void {}
        \\};
    , &.{.{ .start_line = 2, .end_line = 9 }});
}

test "braces in strings, characters and comments do not count" {
    try expectSpans(
        \\test "a } in the name {" {
        \\    // }
        \\    const s =
        \\        \\}
        \\        \\test {
        \\    ;
        \\    const c = '}';
        \\    _ = .{ s, c, "}" };
        \\}
        \\fn f() void {}
    , &.{.{ .start_line = 1, .end_line = 9 }});
}

test "`test` as a field or declaration name, in a comment or a string" {
    try expectSpans(
        \\/// test { in a doc comment
        \\const S = struct {
        \\    @"test": u8 = 0,
        \\    fn @"test"() void {}
        \\};
        \\const s = S{ .@"test" = 1 };
        \\const t = "test {";
        \\const m =
        \\    \\test "x" {
        \\;
    , &.{});
}

test "an unclosed test yields no span, and its line is given" {
    var unclosed: ?u32 = null;
    const spans = try find(std.testing.allocator, "test {}\n\ntest {\n    if (true) {}\n", &unclosed);
    defer std.testing.allocator.free(spans);
    try std.testing.expectEqualSlices(Span, &.{.{ .start_line = 1, .end_line = 1 }}, spans);
    try std.testing.expectEqual(3, unclosed);
}

test "Lines warns once about an unclosed test and keeps the remaining lines" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "a.zig",
        .data = "fn f() void {}\ntest {\n    f();\n}\n\ntest {\n    f();\n    if (true) {}\n",
    });
    const path = try tmp.dir.realPathFileAlloc(io, "a.zig", gpa);
    defer gpa.free(path);
    var warnings: std.Io.Writer.Allocating = .init(gpa);
    defer warnings.deinit();
    var sources: Sources = .init(gpa, io);
    defer sources.deinit();
    var lines: Lines = .{ .gpa = gpa, .sources = &sources, .warning_writer = &warnings.writer };
    defer lines.deinit();

    for ([_]bool{ false, true, true, true, false, false, false, false }, 1..) |excluded, line| {
        try std.testing.expectEqual(excluded, try lines.contains(path, @intCast(line)));
    }
    const expected = try std.fmt.allocPrint(
        gpa,
        "zig-cov: warning: --exclude-tests: '{s}': the test at line 6 has no closing brace. The filter keeps lines from there to the end of the file.\n",
        .{path},
    );
    defer gpa.free(expected);
    try std.testing.expectEqualStrings(expected, warnings.written());
}

test "Lines answers by line, and fails on a file it cannot read" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn f() void {}\ntest {\n    f();\n}\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", std.testing.allocator);
    defer std.testing.allocator.free(path);

    var sources: Sources = .init(std.testing.allocator, std.testing.io);
    defer sources.deinit();
    var lines: Lines = .{ .gpa = std.testing.allocator, .sources = &sources };
    defer lines.deinit();
    try std.testing.expect(!try lines.contains(path, 1));
    for (2..5) |line| try std.testing.expect(try lines.contains(path, @intCast(line)));
    try std.testing.expect(!try lines.contains(path, 5));
}

test "Lines notes a source modified after the test binary was built" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "fn f() void {}\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.zig", std.testing.allocator);
    defer std.testing.allocator.free(path);

    var sources: Sources = .init(std.testing.allocator, std.testing.io);
    defer sources.deinit();
    var lines: Lines = .{ .gpa = std.testing.allocator, .sources = &sources };
    defer lines.deinit();
    // The source itself stands in for a binary built no earlier than it.
    lines.setBinary(path);
    _ = try lines.contains(path, 1);
    try std.testing.expect(!lines.files.get(path).?.warned);
    // The file is read once, but checked against every binary.
    lines.built = .{ .nanoseconds = 0 };
    _ = try lines.contains(path, 1);
    try std.testing.expect(lines.files.get(path).?.warned);
}

test "Lines fails on a missing Zig source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    const path = try std.fs.path.join(std.testing.allocator, &.{ dir, "gone.zig" });
    defer std.testing.allocator.free(path);

    var sources: Sources = .init(std.testing.allocator, std.testing.io);
    defer sources.deinit();
    var lines: Lines = .{ .gpa = std.testing.allocator, .sources = &sources };
    defer lines.deinit();
    try std.testing.expectError(error.TestSourceUnreadable, lines.contains(path, 1));
    try std.testing.expect(lines.failed);

    // These do not say that the file is unreadable, but stop the report too.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.zig", .data = "" });
    const readable = try std.fs.path.join(std.testing.allocator, &.{ dir, "a.zig" });
    defer std.testing.allocator.free(readable);
    lines.failed = false;
    const old = try std.posix.getrlimit(.NOFILE);
    try std.posix.setrlimit(.NOFILE, .{ .cur = 0, .max = old.max });
    const got = lines.contains(readable, 1);
    try std.posix.setrlimit(.NOFILE, old);
    try std.testing.expectError(error.ProcessFdQuotaExceeded, got);
    try std.testing.expect(lines.failed);
    sources.deinit();
    sources = .init(std.testing.failing_allocator, std.testing.io);
    lines.failed = false;
    try std.testing.expectError(error.OutOfMemory, lines.contains(readable, 1));
    try std.testing.expect(lines.failed);
}

test "Lines leaves out nothing from a file that is not Zig source" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // A C function named `test` would otherwise start a "test".
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.c", .data = "void test(void) {\n}\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "a.c", std.testing.allocator);
    defer std.testing.allocator.free(path);

    var sources: Sources = .init(std.testing.allocator, std.testing.io);
    defer sources.deinit();
    var lines: Lines = .{ .gpa = std.testing.allocator, .sources = &sources };
    defer lines.deinit();
    try std.testing.expect(!try lines.contains(path, 1));
    // It is not read, so it need not be there.
    try std.testing.expect(!try lines.contains("/nonexistent/zig-cov-test/a.h", 1));
}
