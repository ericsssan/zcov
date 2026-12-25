//! Finds the source line spans of bodies that only run conditionally.
//!
//! The compiler places coverage points where *fuzzing* benefits, not at every
//! branch, so a loop or `if` body often has no point of its own and inherits the
//! status of the code before it. That makes a never-taken body look covered —
//! the one error a coverage tool must not make, since it hides untested code.
//!
//! Knowing where those bodies are lets the reporter decline to claim them unless
//! something inside actually recorded a hit. Reading the source is enough: this
//! walks the token stream and records the `{ ... }` that follow `if`, `while`,
//! `for`, `switch`, `else`, `catch`, `orelse`, `errdefer` and switch prongs.
//! A plain block, a function body, a struct literal or a `defer` is not
//! conditional and is deliberately not reported.

const std = @import("std");

/// Inclusive line range, 1-based, of a conditionally-executed body.
pub const Span = struct {
    start_line: u32,
    end_line: u32,
    /// Line of the body's first token, where its first statement starts; 0
    /// for an empty body.
    first_line: u32 = 0,

    /// Whether `line` is part of the conditional body itself.
    ///
    /// The opening line is excluded: `if (x) {` carries the condition, which
    /// runs whenever control reaches the statement, so it must not be judged by
    /// whether the body ran.
    pub fn contains(s: Span, line: u32) bool {
        return line > s.start_line and line <= s.end_line;
    }

    pub fn lineCount(s: Span) u32 {
        return s.end_line - s.start_line + 1;
    }
};

/// Line spans of every conditionally-executed body in `source`.
/// Caller owns the result. Never fails on malformed input — the tokenizer is
/// error tolerant, and an unbalanced brace simply yields no span.
pub fn conditionalBodies(gpa: std.mem.Allocator, source: [:0]const u8) ![]Span {
    var out: std.ArrayList(Span) = .empty;
    errdefer out.deinit(gpa);

    // Open braces, innermost last.
    const Open = struct { line: u32, conditional: bool, first_line: u32 = 0 };
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(gpa);

    var tok = std.zig.Tokenizer.init(source);
    // Tokens arrive in source order, so the line number can be tracked by
    // walking forward through the text rather than rescanning it each time.
    var scanned: usize = 0;
    var line: u32 = 1;
    // Whether a branch keyword has been seen since the last statement boundary.
    var pending_branch = false;

    while (true) {
        const t = tok.next();
        while (scanned < t.loc.start) : (scanned += 1) {
            if (source[scanned] == '\n') line += 1;
        }
        if (stack.items.len > 0 and t.tag != .r_brace and t.tag != .eof) {
            const top = &stack.items[stack.items.len - 1];
            if (top.first_line == 0) top.first_line = line;
        }
        switch (t.tag) {
            .eof => break,
            .keyword_if,
            .keyword_while,
            .keyword_for,
            .keyword_switch,
            .keyword_else,
            .keyword_catch,
            .keyword_orelse,
            .keyword_errdefer,
            // A switch prong body: `.a => { ... }`.
            .equal_angle_bracket_right,
            => pending_branch = true,
            // A statement boundary ends the reach of a keyword, so the `{` of a
            // following unrelated block is not mistaken for a branch body.
            .semicolon => pending_branch = false,
            .l_brace => {
                try stack.append(gpa, .{ .line = line, .conditional = pending_branch });
                pending_branch = false;
            },
            .r_brace => {
                const open = stack.pop() orelse continue; // unbalanced source
                if (open.conditional) {
                    try out.append(gpa, .{ .start_line = open.line, .end_line = line, .first_line = open.first_line });
                }
            },
            else => {},
        }
    }

    return out.toOwnedSlice(gpa);
}

/// For every function with a body in `source`: the line its declaration starts
/// on, with `pub` or another modifier (DWARF's `DW_AT_decl_line`), to the line
/// of the body's opening brace.
/// Allocates the result and the parse tree with `arena`.
pub fn functionBodyLines(arena: std.mem.Allocator, source: [:0]const u8) !std.AutoHashMapUnmanaged(u32, u32) {
    var out: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const tree = try std.zig.Ast.parse(arena, source, .{});
    // Offsets of the newlines, to turn a token's offset into its line.
    var newlines: std.ArrayList(usize) = .empty;
    for (source, 0..) |c, i| if (c == '\n') try newlines.append(arena, i);
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        _, const body = tree.nodeData(node).node_and_node;
        try out.put(
            arena,
            lineOf(newlines.items, tree.tokenStart(tree.firstToken(node))),
            lineOf(newlines.items, tree.tokenStart(tree.firstToken(body))),
        );
    }
    return out;
}

/// The lines where a line-table row in shared code can pass for the line's own:
/// the body of a `switch`'s `else` prong, whose last line the join after the
/// switch carries, and the right side of an `and` or `or`, whose line the code
/// that runs when it is skipped carries.
/// Allocates the result and the parse tree with `arena`.
pub fn sharedCodeLines(arena: std.mem.Allocator, source: [:0]const u8) !std.AutoHashMapUnmanaged(u32, void) {
    var out: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const tree = try std.zig.Ast.parse(arena, source, .{});
    var newlines: std.ArrayList(usize) = .empty;
    for (source, 0..) |c, i| if (c == '\n') try newlines.append(arena, i);
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        var first: u32 = undefined;
        var last: u32 = undefined;
        switch (tree.nodeTag(node)) {
            .bool_and, .bool_or => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                first = lineOf(newlines.items, tree.tokenStart(tree.firstToken(rhs)));
                last = lineOf(newlines.items, tree.tokenStart(tree.lastToken(rhs)));
                // A line that also holds the left side runs with it.
                if (first == lineOf(newlines.items, tree.tokenStart(tree.lastToken(lhs)))) first += 1;
            },
            else => {
                const case = tree.fullSwitchCase(node) orelse continue;
                if (case.ast.values.len != 0) continue;
                first = lineOf(newlines.items, tree.tokenStart(tree.firstToken(case.ast.target_expr)));
                last = lineOf(newlines.items, tree.tokenStart(tree.lastToken(case.ast.target_expr)));
            },
        }
        while (first <= last) : (first += 1) try out.put(arena, first, {});
    }
    return out;
}

/// The 1-based line of `offset`, given the offsets of the newlines.
fn lineOf(newlines: []const usize, offset: usize) u32 {
    return @intCast(std.sort.lowerBound(usize, newlines, offset, struct {
        fn order(a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) + 1);
}

/// A 1-based source position, as DWARF line tables give it.
pub const Pos = struct {
    line: u32,
    column: u32,

    pub fn lessThan(_: void, a: Pos, b: Pos) bool {
        return a.line < b.line or (a.line == b.line and a.column < b.column);
    }
};

/// For each position (sorted with `Pos.lessThan`), whether the code there is
/// a conditional nested inside its statement rather than the statement
/// itself: the arm of a braceless `if`, `else`, `while`, `for`, `catch` or
/// `orelse`, or a `try`.
///
/// A counter found at such a position belongs to that inner branch. It is not
/// the entry of the braced body around the statement: the first statement of
/// a switch prong can be `if (len < 2) return -1;` or `const a = try f();`,
/// and the counter of that early return or error path says nothing about
/// whether the prong ran.
pub fn markNested(source: [:0]const u8, positions: []const Pos, out: []bool) void {
    @memset(out, false);
    if (positions.len == 0) return;
    var tok = std.zig.Tokenizer.init(source);
    var scanned: usize = 0;
    var line: u32 = 1;
    var line_start: usize = 0;
    var next: usize = 0; // the next position to answer

    // Statement state.
    var nested = false;
    var depth: u32 = 0; // ( and [ nesting
    var cond_depth: ?u32 = null; // depth at the `(` of an if/while/for condition
    var await_cond = false; // just saw if/while/for, expecting `(`
    var bdepth: u32 = 0; // { nesting
    var defer_level: ?u32 = null; // brace depth of a `defer`/`errdefer` statement in progress

    while (next < positions.len) {
        const t = tok.next();
        while (scanned < t.loc.start) : (scanned += 1) {
            if (source[scanned] == '\n') {
                line += 1;
                line_start = scanned + 1;
            }
        }
        const here: Pos = .{ .line = line, .column = @intCast(t.loc.start - line_start + 1) };
        // Answer every position this token is at or past.
        while (next < positions.len and !Pos.lessThan({}, here, positions[next])) : (next += 1) {
            const at_token = here.line == positions[next].line and here.column == positions[next].column;
            out[next] = nested or (at_token and t.tag == .keyword_try);
        }
        switch (t.tag) {
            .eof => break,
            .semicolon, .l_brace, .r_brace, .equal_angle_bracket_right => {
                if (t.tag == .l_brace) bdepth += 1;
                if (t.tag == .r_brace) bdepth -|= 1;
                cond_depth = null;
                await_cond = false;
                if (defer_level) |lvl| {
                    // Inside a deferred expression or block: still nested.
                    const ends = (t.tag == .semicolon and bdepth == lvl) or (t.tag == .r_brace and bdepth == lvl);
                    if (!ends) continue;
                    defer_level = null;
                }
                nested = false;
            },
            .keyword_defer, .keyword_errdefer => {
                nested = true;
                defer_level = bdepth;
            },
            .comma => if (depth == 0) {
                nested = false;
                cond_depth = null;
            },
            .keyword_if, .keyword_while, .keyword_for => await_cond = true,
            .keyword_else, .keyword_catch, .keyword_orelse => nested = true,
            .l_paren, .l_bracket => {
                if (await_cond and t.tag == .l_paren and cond_depth == null) cond_depth = depth;
                await_cond = false;
                depth += 1;
            },
            .r_paren, .r_bracket => {
                depth -|= 1;
                if (cond_depth) |d| if (d == depth and t.tag == .r_paren) {
                    nested = true;
                    cond_depth = null;
                };
            },
            else => {},
        }
    }
}

/// The tightest span containing `line`, or null when it is not inside any
/// conditional body.
pub fn innermost(spans: []const Span, line: u32) ?Span {
    var best: ?Span = null;
    for (spans) |s| {
        if (!s.contains(line)) continue;
        if (best == null or s.lineCount() < best.?.lineCount()) best = s;
    }
    return best;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn spansOf(gpa: std.mem.Allocator, src: [:0]const u8) ![]Span {
    return conditionalBodies(gpa, src);
}

test "finds if and else bodies, not the function body" {
    const alloc = std.testing.allocator;
    const src =
        \\pub fn f(x: i32) i32 {
        \\    if (x > 0) {
        \\        return 1;
        \\    } else {
        \\        return 2;
        \\    }
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);

    // The `fn` body must not be reported: it is not conditional.
    try std.testing.expectEqual(@as(usize, 2), spans.len);
    try std.testing.expect(innermost(spans, 3) != null); // inside `if`
    try std.testing.expect(innermost(spans, 5) != null); // inside `else`
    try std.testing.expect(innermost(spans, 1) == null); // fn signature
    try std.testing.expect(innermost(spans, 7) == null); // closing fn brace
}

test "finds while and for bodies" {
    const alloc = std.testing.allocator;
    const src =
        \\pub fn f(n: i32) void {
        \\    var i: i32 = 0;
        \\    while (i < n) : (i += 1) {
        \\        total += i;
        \\    }
        \\    for (items) |it| {
        \\        use(it);
        \\    }
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);

    // The `:` continuation and the `|it|` payload must not break the keyword's
    // reach to its `{`.
    try std.testing.expect(innermost(spans, 4) != null); // while body
    try std.testing.expect(innermost(spans, 7) != null); // for body
    try std.testing.expect(innermost(spans, 2) == null); // plain statement
}

test "a plain block and a struct literal are not conditional" {
    const alloc = std.testing.allocator;
    const src =
        \\pub fn f() void {
        \\    {
        \\        scoped();
        \\    }
        \\    const s = .{
        \\        .a = 1,
        \\    };
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);
    try std.testing.expectEqual(@as(usize, 0), spans.len);
}

test "catch, orelse and errdefer bodies are conditional" {
    const alloc = std.testing.allocator;
    const src =
        \\pub fn f() void {
        \\    const a = get() catch {
        \\        recover();
        \\    };
        \\    const b = opt orelse {
        \\        fallback();
        \\    };
        \\    errdefer {
        \\        cleanup();
        \\    }
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);
    try std.testing.expectEqual(@as(usize, 3), spans.len);
    try std.testing.expect(innermost(spans, 3) != null);
    try std.testing.expect(innermost(spans, 6) != null);
    try std.testing.expect(innermost(spans, 9) != null);
}

test "switch prong bodies are conditional" {
    const alloc = std.testing.allocator;
    const src =
        \\pub fn f(x: u8) void {
        \\    switch (x) {
        \\        1 => {
        \\            one();
        \\        },
        \\        else => {},
        \\    }
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);
    try std.testing.expect(innermost(spans, 4) != null); // inside the prong
}

test "innermost picks the tightest enclosing span" {
    const spans = [_]Span{
        .{ .start_line = 1, .end_line = 100 },
        .{ .start_line = 10, .end_line = 20 },
        .{ .start_line = 30, .end_line = 40 },
    };
    try std.testing.expectEqual(@as(u32, 10), innermost(&spans, 15).?.start_line);
    try std.testing.expectEqual(@as(u32, 1), innermost(&spans, 5).?.start_line);
    try std.testing.expect(innermost(&spans, 200) == null);
}

test "unbalanced source does not crash or report a span" {
    const alloc = std.testing.allocator;
    const spans = try spansOf(alloc, "pub fn f() void { if (x) {");
    defer alloc.free(spans);
    // The unclosed braces never produce an end line, so nothing is reported.
    try std.testing.expectEqual(@as(usize, 0), spans.len);
}

test "a body records the line its first statement starts on" {
    const alloc = std.testing.allocator;
    const src =
        \\fn f(op: u8) void {
        \\    switch (op) {
        \\        1 => {
        \\
        \\            if (len < 2) return;
        \\            g();
        \\        },
        \\        else => {},
        \\    }
        \\}
    ;
    const spans = try spansOf(alloc, src);
    defer alloc.free(spans);
    const prong = innermost(spans, 6).?;
    try std.testing.expectEqual(@as(u32, 3), prong.start_line);
    try std.testing.expectEqual(@as(u32, 5), prong.first_line);
}

test "markNested: guards and trys inside a statement are nested" {
    const src =
        \\fn f(op: u8, len: usize) !i32 {
        \\    switch (op) {
        \\        1 => {
        \\            if (len < 2) return -1;
        \\            const a = try g(len);
        \\            r = x * 2;
        \\            if (i == 3) break;
        \\            if (b)
        \\                return 5;
        \\            return a;
        \\        },
        \\        else => return 0,
        \\    }
        \\}
    ;
    const ps = [_]Pos{
        .{ .line = 4, .column = 13 }, // `if` of the guard: the statement itself
        .{ .line = 4, .column = 26 }, // its `return -1`
        .{ .line = 5, .column = 13 }, // `const`
        .{ .line = 5, .column = 23 }, // `try`
        .{ .line = 6, .column = 17 }, // `x * 2`
        .{ .line = 7, .column = 17 }, // `i` in the condition
        .{ .line = 9, .column = 17 }, // braceless body on its own line
        .{ .line = 10, .column = 13 }, // `return a`
    };
    var got: [ps.len]bool = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(bool, &.{ false, true, false, true, false, false, true, false }, &got);
}

test "markNested: a deferred statement is nested until it ends" {
    const src =
        \\fn f(op: u8, len: usize) !i32 {
        \\    switch (op) {
        \\        1 => {
        \\            defer sink += 1;
        \\            errdefer {
        \\                sink += 2;
        \\            }
        \\            if (len < 2) return -1;
        \\            return 1;
        \\        },
        \\        else => return 0,
        \\    }
        \\}
    ;
    const ps = [_]Pos{
        .{ .line = 4, .column = 13 }, // `defer`
        .{ .line = 4, .column = 19 }, // the deferred expression
        .{ .line = 6, .column = 17 }, // inside the errdefer block
        .{ .line = 8, .column = 13 }, // the guard after both: a statement again
        .{ .line = 9, .column = 13 }, // `return 1`
    };
    var got: [ps.len]bool = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(bool, &.{ false, true, true, false, false }, &got);
}

test "functionBodyLines keys on the line the declaration starts on" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = try functionBodyLines(arena.allocator(),
        \\/// Doc comment.
        \\pub
        \\fn f(comptime T: type) T {
        \\}
        \\const S = struct {
        \\    pub inline fn
        \\    g(x: u8)
        \\    u8 {
        \\        return x;
        \\    }
        \\};
    );
    try std.testing.expectEqual(2, lines.count());
    try std.testing.expectEqual(3, lines.get(2).?);
    try std.testing.expectEqual(8, lines.get(6).?);
}

test "sharedCodeLines: else prongs and the right sides of and and or" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = try sharedCodeLines(arena.allocator(),
        \\fn f(a: bool, b: bool, n: u8) void {
        \\    if (a and
        \\        b or
        \\        a) g();
        \\    if (a and b) g();
        \\    switch (n) {
        \\        0 => {
        \\            g();
        \\        },
        \\        else => {
        \\            g();
        \\        },
        \\    }
        \\}
    );
    for (1..15) |line| {
        const want = switch (line) {
            3, 4, 10, 11, 12 => true,
            else => false,
        };
        try std.testing.expectEqual(want, lines.contains(@intCast(line)));
    }
}
