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
    /// Column of the closing brace.
    end_column: u32 = 0,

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
    var line_start: usize = 0;
    // Whether a branch keyword has been seen since the last statement boundary.
    var pending_branch = false;

    while (true) {
        const t = tok.next();
        while (scanned < t.loc.start) : (scanned += 1) {
            if (source[scanned] != '\n') continue;
            line += 1;
            line_start = scanned + 1;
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
                    try out.append(gpa, .{ .start_line = open.line, .end_line = line, .first_line = open.first_line, .end_column = @intCast(t.loc.start - line_start + 1) });
                }
            },
            else => {},
        }
    }

    return out.toOwnedSlice(gpa);
}

/// The parse tree of `source`, allocated with `arena`, or null when it does not
/// parse: a file can be edited after the tests ran. The functions that read a
/// tree assume one without errors, so every source is parsed here.
fn parseSource(arena: std.mem.Allocator, source: [:0]const u8) !?std.zig.Ast {
    const tree = try std.zig.Ast.parse(arena, source, .{});
    return if (tree.errors.len == 0) tree else null;
}

/// Every line of the functions that may be compiled more than once under one
/// name: those in a local type that refers to a local name of a generic
/// function or of a loop or `inline` switch prong around it, or to a value of
/// another function around it that can differ from one call to the next. Each
/// instance, call or pass then has its own type. It may say so of a function
/// that has one copy. Null when `source` does not parse.
/// Allocates the result and the parse tree with `arena`.
pub fn copiedFunctionLines(arena: std.mem.Allocator, source: [:0]const u8) !?std.AutoHashMapUnmanaged(u32, void) {
    var out: std.AutoHashMapUnmanaged(u32, void) = .empty;
    const tree = try parseSource(arena, source) orelse return null;
    var newlines: std.ArrayList(usize) = .empty;
    for (source, 0..) |c, i| if (c == '\n') try newlines.append(arena, i);

    var functions: std.ArrayList(Tokens) = .empty;
    var types: std.ArrayList(Tokens) = .empty;
    var scopes: std.ArrayList(Scope) = .empty;
    var declared: std.ArrayList(Declared) = .empty;
    var fields: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, void) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
        const tag = tree.nodeTag(node);
        if (tag == .root) continue;
        const span: Tokens = .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
        var container_buf: [2]std.zig.Ast.Node.Index = undefined;
        if (tree.fullContainerDecl(&container_buf, node)) |container| {
            try types.append(arena, span);
            // Only a struct has fields without names.
            if (tree.tokenTag(container.ast.main_token) != .keyword_struct) {
                for (container.ast.members) |member| {
                    const field = tree.fullContainerField(member) orelse continue;
                    try fields.put(arena, field.ast.main_token, {});
                }
            }
        }
        if (tree.fullFor(node) != null or tree.fullWhile(node) != null) try scopes.append(arena, .{ .span = span });
        if (tree.fullSwitchCase(node)) |case| {
            if (case.inline_token != null) try scopes.append(arena, .{ .span = span });
        }
        try addDeclared(arena, &declared, tree, node);
        if (tree.fullContainerField(node)) |field| {
            const t = field.ast.main_token;
            if (tree.tokenTag(t + 1) == .colon) try fields.put(arena, t, {});
        }
        if (tag != .fn_decl) continue;
        try functions.append(arena, span);
        var proto_buf: [1]std.zig.Ast.Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buf, node) orelse continue;
        var params: Names = .empty;
        var generic = false;
        var it = proto.iterate(&tree);
        while (it.next()) |param| {
            if (param.name_token) |t| {
                try params.put(arena, tree.tokenSlice(t), {});
                try declared.append(arena, .{ .name = t });
            }
            if (param.anytype_ellipsis3 != null) generic = true;
            if (param.comptime_noalias) |t| generic = generic or tree.tokenTag(t) == .keyword_comptime;
        }
        if (proto.ast.return_type.unwrap()) |r| {
            var t = tree.firstToken(r);
            while (t <= tree.lastToken(r)) : (t += 1) generic = generic or std.mem.eql(u8, tree.tokenSlice(t), "type");
        }
        // A call at compile time or an inlined one can make any function's
        // parameters known to a local type, so all are looked at.
        try scopes.append(arena, .{ .span = span, .params = params, .generic = generic });
    }
    std.mem.sort(Declared, declared.items, {}, Declared.lessThan);

    for (types.items) |local| {
        for (scopes.items) |scope| {
            if (!scope.span.contains(local)) continue;
            var names = try scope.params.clone(arena);
            // In source order, so that what a constant follows from is known.
            for (declared.items) |d| {
                if (!scope.span.holds(d.name) or local.holds(d.name)) continue;
                if (!scope.generic) if (d.last) |last| {
                    // The same in every call unless its declaration says
                    // otherwise.
                    if (!refersTo(tree, .{ .first = d.name + 1, .last = last }, names, fields)) continue;
                };
                try names.put(arena, tree.tokenSlice(d.name), {});
            }
            // A type's own name is not a capture.
            if (local.first >= 2 and tree.tokenTag(local.first - 1) == .equal) {
                _ = names.remove(tree.tokenSlice(local.first - 2));
            }
            // What the type declares itself is not the enclosing scope's: Zig
            // lets no name shadow another.
            for (declared.items) |d| {
                if (local.holds(d.name)) _ = names.remove(tree.tokenSlice(d.name));
            }
            if (!refersTo(tree, local, names, fields)) continue;
            for (functions.items) |f| {
                if (!local.contains(f)) continue;
                var line = lineOf(newlines.items, tree.tokenStart(f.first));
                const last = lineOf(newlines.items, tree.tokenStart(f.last));
                while (line <= last) : (line += 1) try out.put(arena, line, {});
            }
            break;
        }
    }
    return out;
}

const Names = std.StringHashMapUnmanaged(void);

const Tokens = struct {
    first: std.zig.Ast.TokenIndex,
    last: std.zig.Ast.TokenIndex,

    fn contains(a: Tokens, b: Tokens) bool {
        return a.first < b.first and a.last >= b.last;
    }

    fn holds(a: Tokens, t: std.zig.Ast.TokenIndex) bool {
        return t >= a.first and t <= a.last;
    }
};

/// A loop, an `inline` prong or a function, around a local type.
const Scope = struct {
    span: Tokens,
    params: Names = .empty,
    /// Whether every name bound in it can differ from one copy to the next.
    generic: bool = true,
};

/// A parameter, variable or capture.
const Declared = struct {
    name: std.zig.Ast.TokenIndex,
    /// The last token of a constant's declaration, when that holds its value.
    last: ?std.zig.Ast.TokenIndex = null,

    fn lessThan(_: void, a: Declared, b: Declared) bool {
        return a.name < b.name;
    }
};

/// Appends the variables and captures that `node` declares.
fn addDeclared(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Declared),
    tree: std.zig.Ast,
    node: std.zig.Ast.Node.Index,
) !void {
    if (tree.fullVarDecl(node)) |v| {
        // A destructured constant's value is not part of its declaration.
        const constant = tree.tokenTag(v.ast.mut_token) == .keyword_const and v.ast.init_node != .none;
        try out.append(arena, .{ .name = v.ast.mut_token + 1, .last = if (constant) tree.lastToken(node) else null });
    } else if (tree.fullIf(node)) |full| {
        if (full.payload_token) |t| try addCaptures(arena, out, tree, t);
        if (full.error_token) |t| try addCaptures(arena, out, tree, t);
    } else if (tree.fullWhile(node)) |full| {
        if (full.payload_token) |t| try addCaptures(arena, out, tree, t);
        if (full.error_token) |t| try addCaptures(arena, out, tree, t);
    } else if (tree.fullFor(node)) |full| {
        try addCaptures(arena, out, tree, full.payload_token);
    } else if (tree.fullSwitchCase(node)) |case| {
        if (case.payload_token) |t| try addCaptures(arena, out, tree, t);
    } else switch (tree.nodeTag(node)) {
        .@"catch" => {
            const t = tree.nodeMainToken(node) + 1;
            if (tree.tokenTag(t) == .pipe) try addCaptures(arena, out, tree, t + 1);
        },
        else => {},
    }
}

/// Appends the names from `first` to the `|` that closes the captures.
fn addCaptures(
    arena: std.mem.Allocator,
    out: *std.ArrayList(Declared),
    tree: std.zig.Ast,
    first: std.zig.Ast.TokenIndex,
) !void {
    var t = first;
    while (tree.tokenTag(t) != .pipe) : (t += 1) {
        if (tree.tokenTag(t) == .identifier) try out.append(arena, .{ .name = t });
    }
}

fn refersTo(
    tree: std.zig.Ast,
    span: Tokens,
    names: Names,
    fields: std.AutoHashMapUnmanaged(std.zig.Ast.TokenIndex, void),
) bool {
    var t = span.first;
    while (t <= span.last) : (t += 1) {
        if (tree.tokenTag(t) != .identifier or !names.contains(tree.tokenSlice(t))) continue;
        // `x.name` and a field's `name:` are members, not the local.
        if (t > 0 and tree.tokenTag(t - 1) == .period) continue;
        if (fields.contains(t)) continue;
        return true;
    }
    return false;
}

/// For every function with a body in `source`: the line its declaration starts
/// on, with `pub` or another modifier (DWARF's `DW_AT_decl_line`), to the line
/// of the body's opening brace. Null when `source` does not parse.
/// Allocates the result and the parse tree with `arena`.
pub fn functionBodyLines(arena: std.mem.Allocator, source: [:0]const u8) !?std.AutoHashMapUnmanaged(u32, u32) {
    var out: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    const tree = try parseSource(arena, source) orelse return null;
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

/// The lines where a line-table row in shared code can pass for the line's own.
/// The code after a `switch`, a skipped operand or a branch carries the line
/// written last, which is the last of a switch prong, of the right side of an
/// `and`, `or`, `orelse` or `catch`, or of a body without braces. Every prong
/// counts, not only `else` and `_`: which one is written last depends on the
/// switch.
/// The same goes for the code after a braced body, which carries the line of the
/// body's last statement, or of its first `defer`, which runs last. Left out are
/// the bodies of functions and tests, which nothing follows, and a `defer`'s own
/// block, as its copies sit on paths that do not lead to one another.
/// Null when `source` does not parse.
/// Allocates the result and the parse tree with `arena`.
///
/// The value is true for the line of `} else x;`. Nothing else is generated for
/// that line before the code of `x`, so a row of it on the counter of a block is
/// the line's own, unlike those of other lines (see `flow.Region.counter_end`).
pub fn sharedCodeLines(arena: std.mem.Allocator, source: [:0]const u8) !?std.AutoHashMapUnmanaged(u32, bool) {
    const Ast = std.zig.Ast;
    const tree = try parseSource(arena, source) orelse return null;
    var newlines: std.ArrayList(usize) = .empty;
    for (source, 0..) |c, i| if (c == '\n') try newlines.append(arena, i);
    const Lines = struct {
        arena: std.mem.Allocator,
        tree: Ast,
        newlines: []const usize,
        out: std.AutoHashMapUnmanaged(u32, bool) = .empty,

        /// Adds the lines of `node`, without a first line that also holds
        /// `before`, the token it follows: that one runs with what precedes.
        fn add(l: *@This(), node: Ast.Node.Index, before: ?Ast.TokenIndex) !void {
            var first = lineOf(l.newlines, l.tree.tokenStart(l.tree.firstToken(node)));
            const last = lineOf(l.newlines, l.tree.tokenStart(l.tree.lastToken(node)));
            if (before) |t| if (first == lineOf(l.newlines, l.tree.tokenStart(t))) {
                first += 1;
            };
            while (first <= last) : (first += 1) _ = try l.out.getOrPutValue(l.arena, first, false);
        }

        /// Whether `node` is a block, labelled or not.
        fn isBlock(l: *@This(), node: Ast.Node.Index) bool {
            var t = l.tree.firstToken(node);
            if (l.tree.tokenTag(t) == .identifier and l.tree.tokenTag(t + 1) == .colon) t += 2;
            return l.tree.tokenTag(t) == .l_brace;
        }

        fn addBodies(l: *@This(), then: Ast.Node.Index, otherwise: ?Ast.Node.Index) !void {
            if (!l.isBlock(then)) try l.add(then, l.tree.firstToken(then) - 1);
            const e = otherwise orelse return;
            if (l.isBlock(e)) return;
            const end = l.tree.lastToken(then);
            const after_brace = l.onlyBraces(end);
            // An `else if` chains: its own bodies are looked at by themselves.
            if (l.tree.fullIf(e) != null) {
                const own_line = lineOf(l.newlines, l.tree.tokenStart(end)) != lineOf(l.newlines, l.tree.tokenStart(l.tree.firstToken(e)));
                return if (after_brace or own_line) l.addOneLine(e);
            }
            try l.add(e, end);
            // In `} else x;` the brace is no code of what precedes.
            if (after_brace) try l.out.put(l.arena, lineOf(l.newlines, l.tree.tokenStart(end)), true);
        }

        /// Whether the line of token `t` has only closing braces up to it.
        fn onlyBraces(l: *@This(), t: Ast.TokenIndex) bool {
            const line = lineOf(l.newlines, l.tree.tokenStart(t));
            var at = t;
            while (l.tree.tokenTag(at) == .r_brace) : (at -= 1) {
                if (at == 0 or lineOf(l.newlines, l.tree.tokenStart(at - 1)) != line) return true;
            }
            return false;
        }

        /// Adds the line of an `if` or loop that has its body there too. The
        /// code after it can carry that line when not even the condition ran.
        fn addOneLine(l: *@This(), node: Ast.Node.Index) !void {
            const line = lineOf(l.newlines, l.tree.tokenStart(l.tree.firstToken(node)));
            if (line == lineOf(l.newlines, l.tree.tokenStart(l.tree.lastToken(node)))) try l.add(node, null);
        }

        /// Adds what the code after the block `node` can carry the line of.
        fn addLast(l: *@This(), node: Ast.Node.Index) !void {
            var buf: [2]Ast.Node.Index = undefined;
            const statements = l.tree.blockStatements(&buf, node) orelse return;
            if (statements.len == 0) return;
            for (statements) |s| if (l.tree.nodeTag(s) == .@"defer") {
                const deferred = l.tree.nodeData(s).node;
                return if (l.isBlock(deferred)) l.addLast(deferred) else l.addStatement(deferred, l.tree.firstToken(s) - 1);
            };
            const last = statements[statements.len - 1];
            try l.addStatement(last, l.tree.firstToken(last) - 1);
        }

        fn addStatement(l: *@This(), node: Ast.Node.Index, before: Ast.TokenIndex) !void {
            // Their own bodies are looked at by themselves.
            if (l.isBlock(node) or l.tree.fullSwitch(node) != null) return;
            if (l.tree.fullIf(node) != null or l.tree.fullWhile(node) != null or l.tree.fullFor(node) != null) {
                const starts_line = lineOf(l.newlines, l.tree.tokenStart(before)) != lineOf(l.newlines, l.tree.tokenStart(l.tree.firstToken(node)));
                return if (starts_line) l.addOneLine(node);
            }
            try l.add(node, before);
        }
    };
    var l: Lines = .{ .arena = arena, .tree = tree, .newlines = newlines.items };
    // The blocks that `addLast` leaves out.
    var whole: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .fn_decl => try whole.put(arena, tree.nodeData(node).node_and_node[1], {}),
            .test_decl => try whole.put(arena, tree.nodeData(node).opt_token_and_node[1], {}),
            .@"defer", .@"errdefer" => try whole.put(arena, tree.nodeData(node).node, {}),
            else => {},
        }
    }
    for (0..tree.nodes.len) |i| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(i));
        if (!whole.contains(node)) try l.addLast(node);
        if (tree.fullIf(node)) |full| {
            try l.addBodies(full.ast.then_expr, full.ast.else_expr.unwrap());
        } else if (tree.fullWhile(node)) |full| {
            try l.addBodies(full.ast.then_expr, full.ast.else_expr.unwrap());
        } else if (tree.fullFor(node)) |full| {
            try l.addBodies(full.ast.then_expr, full.ast.else_expr.unwrap());
        } else if (tree.fullSwitchCase(node)) |case| {
            try l.add(case.ast.target_expr, null);
        } else switch (tree.nodeTag(node)) {
            .bool_and, .bool_or, .@"orelse", .@"catch" => |tag| {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if ((tag == .@"orelse" or tag == .@"catch") and l.isBlock(rhs)) continue;
                try l.add(rhs, tree.lastToken(lhs));
            },
            else => {},
        }
    }
    return l.out;
}

/// The lines of the bodies of every `if` and its `else`. Left out is a line a
/// body shares with what comes before it, or, in braces, with the `else` that
/// follows, and an `else if` as a whole: its own bodies are listed for it.
pub const IfBodies = struct {
    arms: []const Arm = &.{},
    /// The arm each line is in, that of the innermost `if`.
    lines: std.AutoHashMapUnmanaged(u32, u32) = .empty,

    pub const Arm = struct {
        /// First and last line of the condition.
        first: u32,
        last: u32,
        /// Whether this is the `else`.
        otherwise: bool,
        /// Where the condition's first and last token start.
        condition: [2]Pos,
        parts: Parts,
        /// First and last line of the body itself.
        body: [2]u32,
        /// The line that has only the closing brace, if there is one.
        brace: ?u32 = null,
        /// The arm around this one.
        outer: ?u32 = null,
    };

    /// The parts of a condition that run or not and so have counters too:
    /// `none`, the operands of `and` and `or` that are not negated or compared
    /// (`plain`), or anything else, such as `!(a or b)` or a `catch`.
    pub const Parts = enum { none, plain, other };

    fn partsOf(tree: *const std.zig.Ast, condition: std.zig.Ast.Node.Index) Parts {
        // Down the left of `a and b and c`, which nests as deep as it is long.
        // The right nests only in parentheses.
        var parts: Parts = .none;
        var node = condition;
        while (true) switch (tree.nodeTag(node)) {
            .grouped_expression => node = tree.nodeData(node).node_and_token[0],
            .bool_and, .bool_or => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (partsOf(tree, rhs) == .other) return .other;
                parts = .plain;
                node = lhs;
            },
            else => break,
        };
        for (tree.firstToken(node)..tree.lastToken(node) + 1) |t| switch (tree.tokenTag(@intCast(t))) {
            .keyword_and, .keyword_or, .keyword_orelse, .keyword_catch, .keyword_try, .keyword_if, .keyword_switch, .keyword_while, .keyword_for => return .other,
            else => {},
        };
        return parts;
    }

    /// Null when `source` does not parse.
    /// Allocates the result and the parse tree with `arena`.
    pub fn parse(arena: std.mem.Allocator, source: [:0]const u8) !?IfBodies {
        var arms: std.ArrayList(Arm) = .empty;
        var newlines: std.ArrayList(usize) = .empty;
        for (source, 0..) |c, i| if (c == '\n') try newlines.append(arena, i);
        const tree = try parseSource(arena, source) orelse return null;
        for (0..tree.nodes.len) |i| {
            const node: std.zig.Ast.Node.Index = @fromBackingInt(@intCast(i));
            const full = tree.fullIf(node) orelse continue;
            for ([_]?std.zig.Ast.Node.Index{ full.ast.then_expr, full.ast.else_expr.unwrap() }, [_]bool{ false, true }) |arm, otherwise| {
                const body = arm orelse continue;
                if (otherwise and tree.fullIf(body) != null) continue;
                const start = tree.firstToken(body);
                var first = lineOf(newlines.items, tree.tokenStart(start));
                if (first == lineOf(newlines.items, tree.tokenStart(start - 1))) first += 1;
                const end = tree.lastToken(body);
                var last = lineOf(newlines.items, tree.tokenStart(end));
                if (tree.tokenTag(end) == .r_brace and tree.tokenTag(end + 1) == .keyword_else and
                    lineOf(newlines.items, tree.tokenStart(end - 1)) < last) last -= 1;
                if (first <= last) try arms.append(arena, .{
                    .first = lineOf(newlines.items, tree.tokenStart(full.ast.if_token)),
                    .last = lineOf(newlines.items, tree.tokenStart(tree.firstToken(full.ast.then_expr) - 1)),
                    .otherwise = otherwise,
                    .condition = .{
                        posOf(newlines.items, tree.tokenStart(tree.firstToken(full.ast.cond_expr))),
                        posOf(newlines.items, tree.tokenStart(tree.lastToken(full.ast.cond_expr))),
                    },
                    .parts = partsOf(&tree, full.ast.cond_expr),
                    .body = .{ first, last },
                    .brace = switch (tree.nodeTag(body)) {
                        .block, .block_semicolon, .block_two, .block_two_semicolon => if (lineOf(newlines.items, tree.tokenStart(end - 1)) < last) last else null,
                        else => null,
                    },
                });
            }
        }
        // From the outside in.
        std.mem.sort(Arm, arms.items, {}, struct {
            fn lt(_: void, a: Arm, b: Arm) bool {
                return if (a.body[0] != b.body[0]) a.body[0] < b.body[0] else a.body[1] > b.body[1];
            }
        }.lt);
        var lines: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        for (arms.items, 0..) |*arm, i| {
            arm.outer = lines.get(arm.body[0]);
            for (arm.body[0]..arm.body[1] + 1) |line| try lines.put(arena, @intCast(line), @intCast(i));
        }
        return .{ .arms = arms.items, .lines = lines };
    }
};

/// The 1-based line of `offset`, given the offsets of the newlines.
fn lineOf(newlines: []const usize, offset: usize) u32 {
    return @intCast(std.sort.lowerBound(usize, newlines, offset, struct {
        fn order(a: usize, b: usize) std.math.Order {
            return std.math.order(a, b);
        }
    }.order) + 1);
}

fn posOf(newlines: []const usize, offset: usize) Pos {
    const line = lineOf(newlines, offset);
    const start = if (line == 1) 0 else newlines[line - 2] + 1;
    return .{ .line = line, .column = @intCast(offset - start + 1) };
}

/// A 1-based source position, as DWARF line tables give it.
pub const Pos = struct {
    line: u32,
    column: u32,

    pub fn lessThan(_: void, a: Pos, b: Pos) bool {
        return a.line < b.line or (a.line == b.line and a.column < b.column);
    }
};

/// What a counter at a position says about the braced body around it.
pub const Place = union(enum) {
    /// It is the entry of the body, if it is on its first statement.
    entry,
    /// In the right side of an `and` or `or` on this line. Its counter proves
    /// that the statement was reached when it is not zero, and nothing when it
    /// is. A body opened inside the operand still has its entry there.
    operand: u32,
    /// In a branch nested inside the statement.
    nested,
};

/// For each position (sorted with `Pos.lessThan`), whether the code there is
/// the right side of an `and` or `or`, or a conditional nested inside its
/// statement rather than the statement itself: the arm of a braceless `if`,
/// `else`, `while`, `for`, `catch` or `orelse`, or a `try`.
///
/// A counter found at such a position belongs to that inner branch. It is not
/// the entry of the braced body around the statement: the first statement of
/// a switch prong can be `if (len < 2) return -1;` or `const a = try f();`,
/// and the counter of that early return or error path says nothing about
/// whether the prong ran.
pub fn markNested(source: [:0]const u8, positions: []const Pos, out: []Place) void {
    @memset(out, .entry);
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
    // The `and`s and `or`s whose right side is in progress, one per nesting of
    // braces, with the depths they are at.
    var operators: [32]struct { line: u32, depth: u32, bdepth: u32 } = undefined;
    var open: usize = 0;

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
            out[next] = if (nested or (at_token and t.tag == .keyword_try)) .nested else if (open != 0) .{ .operand = operators[open - 1].line } else .entry;
        }
        // What ends the right sides in progress. Braces inside one do not.
        while (open != 0) : (open -= 1) {
            const o = operators[open - 1];
            const ends = switch (t.tag) {
                .semicolon, .equal_angle_bracket_right, .r_brace => bdepth <= o.bdepth,
                .comma => depth == 0 and bdepth <= o.bdepth,
                .r_paren, .r_bracket => depth <= o.depth,
                else => false,
            };
            if (!ends) break;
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
            .keyword_and, .keyword_or => if (open < operators.len and (open == 0 or operators[open - 1].bdepth < bdepth)) {
                operators[open] = .{ .line = line, .depth = depth, .bdepth = bdepth };
                open += 1;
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
    var got: [ps.len]Place = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(Place, &.{ .entry, .nested, .entry, .nested, .entry, .entry, .nested, .entry }, &got);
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
    var got: [ps.len]Place = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(Place, &.{ .entry, .nested, .nested, .entry, .entry }, &got);
}

test "markNested: the right side of `and` and `or` is an operand up to its end" {
    const src =
        \\fn f(a: bool, b: bool) void {
        \\    if (a or b)
        \\        g(a and b, a);
        \\    g(h(a or b), a);
        \\    g(a, b);
        \\}
    ;
    const ps = [_]Pos{
        .{ .line = 2, .column = 9 }, // `a`
        .{ .line = 2, .column = 14 }, // `b`
        .{ .line = 3, .column = 9 }, // the body without braces
        .{ .line = 4, .column = 14 }, // `b`
        .{ .line = 4, .column = 18 }, // the next argument
        .{ .line = 5, .column = 5 }, // the next statement
    };
    var got: [ps.len]Place = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(Place, &.{ .entry, .{ .operand = 2 }, .nested, .{ .operand = 4 }, .entry, .entry }, &got);
}

test "markNested: braces in the right side of `or` do not end it, a comma after it does" {
    const src =
        \\fn f(a: bool, b: bool) void {
        \\    x = a or (S{ .a = b, .b = a }).get(b);
        \\    x = a or y: { g(1); break :y h(b); };
        \\    x = switch (a or z: { g(2); break :z b; }) { true => g(3), false => g(4) };
        \\    x = a or switch (n) { 1 => h(b), 2 => h(a) };
        \\    x = .{ .a = a or b, .b = g(5) };
        \\    g(6);
        \\    g(a or b, h(b));
        \\    x = a or b
        \\        or h(b);
        \\}
    ;
    const ps = [_]Pos{
        .{ .line = 2, .column = 31 }, // `a`, past a comma in the literal
        .{ .line = 2, .column = 40 }, // the argument of `get`
        .{ .line = 3, .column = 25 }, // past a semicolon in the block
        .{ .line = 4, .column = 33 }, // the same in a condition
        .{ .line = 4, .column = 58 }, // a prong after the condition
        .{ .line = 5, .column = 32 }, // a prong in the operand
        .{ .line = 5, .column = 43 }, // the one after it
        .{ .line = 6, .column = 30 }, // the next field
        .{ .line = 7, .column = 5 }, // the next statement
        .{ .line = 8, .column = 15 }, // past a comma in parentheses
        .{ .line = 10, .column = 12 }, // the operand of the second `or`
    };
    var got: [ps.len]Place = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(Place, &.{
        .{ .operand = 2 }, .{ .operand = 2 }, .{ .operand = 3 },
        .{ .operand = 4 }, .entry,            .{ .operand = 5 },
        .{ .operand = 5 }, .entry,            .entry,
        .{ .operand = 8 }, .{ .operand = 9 },
    }, &got);
}

test "markNested: operators nested deeper than it keeps count for the last one kept" {
    var buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    for (0..40) |_| try w.writeAll("x = a or z: {\n");
    try w.writeAll("g(1);\n");
    for (0..40) |_| try w.writeAll("};\n");
    try w.writeAll("g(2);\n\x00");
    const src = buf[0 .. w.end - 1 :0];
    const ps = [_]Pos{ .{ .line = 41, .column = 1 }, .{ .line = 82, .column = 1 } };
    var got: [ps.len]Place = undefined;
    markNested(src, &ps, &got);
    try std.testing.expectEqualSlices(Place, &.{ .{ .operand = 32 }, .entry }, &got);
}

test "a span knows the column of its closing brace" {
    const alloc = std.testing.allocator;
    const spans = try spansOf(alloc,
        \\fn f(a: bool, b: bool) void {
        \\    if (a) {
        \\        g();
        \\    } else if (b) { h(); }
        \\}
    );
    defer alloc.free(spans);
    try std.testing.expectEqual(2, spans.len);
    try std.testing.expectEqual(5, spans[0].end_column);
    try std.testing.expectEqual(26, spans[1].end_column);
}

test "functionBodyLines keys on the line the declaration starts on" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = (try functionBodyLines(arena.allocator(),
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
    )).?;
    try std.testing.expectEqual(2, lines.count());
    try std.testing.expectEqual(3, lines.get(2).?);
    try std.testing.expectEqual(8, lines.get(6).?);
}

fn expectCopied(want: []const u32, source: [:0]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var got = (try copiedFunctionLines(arena.allocator(), source)).?;
    try std.testing.expectEqual(want.len, got.count());
    for (want) |line| try std.testing.expect(got.contains(line));
}

test "copiedFunctionLines: local types that capture from a generic function or a loop" {
    try expectCopied(&.{ 3, 4, 5, 9, 10, 11 },
        \\fn G(comptime T: type) type {
        \\    const H = struct {
        \\        fn get(x: T) T {
        \\            return x;
        \\        }
        \\    };
        \\    return struct {
        \\        const h = H;
        \\        pub fn run(x: T) T {
        \\            return h.get(x);
        \\        }
        \\    };
        \\}
    );
    try expectCopied(&.{ 4, 5, 6 },
        \\fn f(x: u32) u32 {
        \\    inline for (0..2) |i| {
        \\        const S = struct {
        \\            fn add(v: u32) u32 {
        \\                return v + i;
        \\            }
        \\        };
        \\        if (i == 1) return S.add(x);
        \\    }
        \\    return x;
        \\}
    );
    try expectCopied(&.{ 3, 4, 5 },
        \\fn f(x: anytype) void {
        \\    const H = struct {
        \\        fn g(y: @TypeOf(x)) void {
        \\            _ = y;
        \\        }
        \\    };
        \\    H.g(x);
        \\}
    );
}

test "copiedFunctionLines: a function with one copy" {
    // Only the returned struct's `run`, which refers to `T`.
    try expectCopied(&.{ 16, 17, 18 },
        \\pub fn shared(x: u32) u32 {
        \\    return x;
        \\}
        \\const S = struct {
        \\    fn m(x: u32) u32 {
        \\        return shared(x);
        \\    }
        \\};
        \\fn G(comptime T: type) type {
        \\    const P = struct {
        \\        fn one(x: u32) u32 {
        \\            return P.two(x).T;
        \\        }
        \\    };
        \\    return struct {
        \\        fn run(x: T) T {
        \\            return P.one(x);
        \\        }
        \\    };
        \\}
        \\fn f(x: u32) u32 {
        \\    const limit = 3;
        \\    const L = struct {
        \\        fn over(v: u32) bool {
        \\            return v > limit;
        \\        }
        \\    };
        \\    return @intFromBool(L.over(x));
        \\}
    );
}

test "copiedFunctionLines: a captured type after `const` in a signature" {
    try expectCopied(&.{ 3, 4, 5 },
        \\fn G(comptime T: type) type {
        \\    const H = struct {
        \\        fn get(v: []const T) T {
        \\            return v[0];
        \\        }
        \\    };
        \\    return H;
        \\}
    );
}

test "copiedFunctionLines: a captured value after a bitwise or" {
    try expectCopied(&.{ 3, 4, 5 },
        \\fn G(comptime mask: u32) type {
        \\    const H = struct {
        \\        fn get(v: u32) u32 {
        \\            return v | mask;
        \\        }
        \\    };
        \\    return H;
        \\}
    );
}

test "copiedFunctionLines: a captured length before `:`" {
    try expectCopied(&.{ 3, 4, 5 },
        \\fn G(comptime n: usize) type {
        \\    const H = struct {
        \\        fn get(v: [:0]u8) [:0]u8 {
        \\            return v[0..n :0];
        \\        }
        \\    };
        \\    return H;
        \\}
    );
}

test "copiedFunctionLines: a field named like the captured value" {
    try expectCopied(&.{ 4, 5, 6 },
        \\fn G(comptime n: u32) type {
        \\    const H = struct {
        \\        n: u32,
        \\        fn get(v: u32) u32 {
        \\            return v + n;
        \\        }
        \\    };
        \\    return H;
        \\}
    );
}

test "copiedFunctionLines: a constant of an `inline` function" {
    try expectCopied(&.{ 4, 5, 6 },
        \\inline fn f(x: u32) u32 {
        \\    const y = x + 1;
        \\    const S = struct {
        \\        fn get() u32 {
        \\            return y;
        \\        }
        \\    };
        \\    return S.get();
        \\}
    );
}

test "copiedFunctionLines: a block label named like the captured value" {
    try expectCopied(&.{ 3, 4, 5, 6, 7 },
        \\fn G(comptime n: u32) type {
        \\    return struct {
        \\        fn get() u32 {
        \\            return n: {
        \\                break :n n;
        \\            };
        \\        }
        \\    };
        \\}
    );
}

test "copiedFunctionLines: a loop's value on the right of a bitwise or" {
    try expectCopied(&.{ 4, 5, 6 },
        \\fn f(v: u32) u32 {
        \\    inline for (0..2) |k| {
        \\        const S = struct {
        \\            fn get(x: u32) u32 {
        \\                return x | k;
        \\            }
        \\        };
        \\        _ = S.get(v);
        \\    }
        \\    return v;
        \\}
    );
}

test "copiedFunctionLines: a value computed from the parameter of a function called at compile time" {
    try expectCopied(&.{ 5, 6, 7 },
        \\fn f(x: u32) *const fn () u32 {
        \\    const y = x + 1;
        \\    const z = y * 2;
        \\    const S = struct {
        \\        fn get() u32 {
        \\            return z;
        \\        }
        \\    };
        \\    return &S.get;
        \\}
    );
}

test "copiedFunctionLines: an enum tag named like a parameter" {
    try expectCopied(&.{},
        \\fn f(on: bool) u32 {
        \\    const E = enum {
        \\        on,
        \\        off,
        \\        fn get() u32 {
        \\            return 1;
        \\        }
        \\    };
        \\    _ = on;
        \\    return E.get();
        \\}
    );
}

test "copiedFunctionLines: captures of an enclosing function" {
    try expectCopied(&.{ 4, 9, 14 },
        \\fn G(comptime T: type) void {
        \\    if (of(T)) |a| {
        \\        const A = struct {
        \\            fn get() u32 { return a; }
        \\        };
        \\    }
        \\    switch (of(T)) {
        \\        .x => |*b| {
        \\            const B = struct { fn get() u32 { return b.*; } };
        \\        },
        \\    }
        \\    _ = of(T) catch |c| {
        \\        const C = struct {
        \\            fn get() anyerror { return c; }
        \\        };
        \\    };
        \\}
    );
}

test "copiedFunctionLines: names a local type declares are its own" {
    try expectCopied(&.{},
        \\fn G(comptime T: type) type {
        \\    _ = T;
        \\    for (0..2) |a| _ = a;
        \\    if (opt) |b| _ = b else |c| _ = c;
        \\    while (next()) |*d| _ = d else |e| _ = e;
        \\    _ = f() catch |g| g;
        \\    switch (u) {
        \\        .x => |*i, j| _ = .{ i, j },
        \\    }
        \\    const k, var l = pair;
        \\    const Own = struct {
        \\        a: u32,
        \\        fn all(b: u32, c: u32) void {
        \\            for (s, t) |d, *e| _ = .{ d, e };
        \\            if (o) |g| _ = g else |h| _ = h;
        \\            while (p) |i| _ = i else |j| _ = j;
        \\            const k, var l = q;
        \\            _ = r() catch |a| a;
        \\            _ = .{ b, c, k, l };
        \\        }
        \\    };
        \\    return Own;
        \\}
    );
}

test "sharedCodeLines: switch prongs and the right sides of and, or, orelse and catch" {
    try expectSharedLines(&.{ 3, 4, 7, 8, 9, 10, 11, 12, 13, 17, 19, 21 },
        \\fn f(a: bool, b: bool, n: u8) void {
        \\    if ((a and
        \\        b) or
        \\        a) g();
        \\    if (a and b) g();
        \\    switch (n) {
        \\        0 => {
        \\            g();
        \\        },
        \\        else => {
        \\            g();
        \\        },
        \\        _ => g(),
        \\    }
        \\    h() catch {};
        \\    const x = o() orelse
        \\        7;
        \\    const y = e() catch |err|
        \\        of(err);
        \\    const z = o() orelse blk: {
        \\        break :blk x;
        \\    };
        \\}
    );
}

test "sharedCodeLines: bodies without braces, and the end of those with" {
    try expectSharedLines(&.{ 3, 5, 7, 10, 12, 14, 16, 17 },
        \\fn f(a: bool, b: bool, list: []const u8) void {
        \\    if (a)
        \\        g()
        \\    else if (b)
        \\        g()
        \\    else {
        \\        g();
        \\    }
        \\    while (a) g(1,
        \\        2);
        \\    for (list) |v|
        \\        g(v);
        \\    const x = if (a) 1 else g(
        \\        2);
        \\    const y = if (a) blk: {
        \\        break :blk x;
        \\    } else 3;
        \\    if (a) g();
        \\}
    );
}

test "IfBodies: the lines of each arm, with the innermost condition" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const bodies = (try IfBodies.parse(arena.allocator(),
        \\fn f(a: bool, b: bool, x: *u8) void {
        \\    if (a)
        \\        x.* = 1;
        \\    if (a and
        \\        b)
        \\    {
        \\        g();
        \\        if (b) {
        \\            x.* = 2;
        \\        }
        \\    } else if (b) {
        \\        g();
        \\    } else {
        \\        x.* = if (a)
        \\            3
        \\        else
        \\            4;
        \\    }
        \\    if (a) x.* = 5;
        \\    while (a)
        \\        x.* = 6;
        \\    if (a) {}
        \\    x.* = 7;
        \\}
    )).?;
    // Per line: the condition's first and last, whether it is the `else`, and
    // the line of the condition around it.
    const Want = struct { u32, u32, u32, bool, ?u32 };
    const want = [_]Want{
        .{ 3, 2, 2, false, null },
        .{ 6, 4, 5, false, null },
        .{ 7, 4, 5, false, null },
        .{ 8, 4, 5, false, null },
        .{ 9, 8, 8, false, 4 },
        .{ 10, 8, 8, false, 4 },
        .{ 12, 11, 11, false, null },
        .{ 14, 11, 11, true, null },
        .{ 15, 14, 14, false, 11 },
        .{ 16, 11, 11, true, null },
        .{ 17, 14, 14, true, 11 },
        .{ 18, 11, 11, true, null },
    };
    for (want) |w| {
        const line, const first, const last, const otherwise, const outer = w;
        const arm = bodies.arms[bodies.lines.get(line).?];
        try std.testing.expectEqual(.{ first, last, otherwise }, .{ arm.first, arm.last, arm.otherwise });
        try std.testing.expectEqual(outer, if (arm.outer) |o| bodies.arms[o].first else null);
    }
    try std.testing.expectEqual(want.len, bodies.lines.count());
    for (want) |w| {
        const arm = bodies.arms[bodies.lines.get(w[0]).?];
        try std.testing.expectEqual(w[0] == 10 or w[0] == 18, arm.brace == w[0]);
    }
}

test "a source that does not parse" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each after a function that parses and has something for every reader.
    const good = "fn g(a: bool) void {\n if (a)\n  g(a);\n}\n";
    try std.testing.expect((try copiedFunctionLines(arena, good)) != null);
    try std.testing.expectEqual(1, (try functionBodyLines(arena, good)).?.count());
    try std.testing.expectEqual(1, (try sharedCodeLines(arena, good)).?.count());
    try std.testing.expectEqual(1, (try IfBodies.parse(arena, good)).?.arms.len);
    for ([_][:0]const u8{
        good ++ "fn f() void { if (a) fn() }",
        good ++ "fn f() void { if (a) fn",
        good ++ "fn f( void {",
        good ++ "const S = struct {",
        good ++ "}",
        good ++ "fn f() void { for }",
        good ++ "\x00",
        "fn f() void {\n if (a)\n g();",
    }) |source| {
        try std.testing.expectEqual(null, try copiedFunctionLines(arena, source));
        try std.testing.expectEqual(null, try functionBodyLines(arena, source));
        try std.testing.expectEqual(null, try sharedCodeLines(arena, source));
        try std.testing.expectEqual(null, try IfBodies.parse(arena, source));
    }
    // An empty file parses.
    try std.testing.expectEqual(0, (try copiedFunctionLines(arena, "")).?.count());
    try std.testing.expectEqual(0, (try functionBodyLines(arena, "")).?.count());
    try std.testing.expectEqual(0, (try sharedCodeLines(arena, "")).?.count());
    try std.testing.expectEqual(0, (try IfBodies.parse(arena, "")).?.arms.len);
}

test "only parseSource calls the parser" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // build.zig runs the tests in the project directory.
    var dir = try std.Io.Dir.cwd().openDir(io, "src", .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    var calls: usize = 0;
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const source = try dir.readFileAllocOptions(io, entry.path, arena, .unlimited, .of(u8), 0);
        var tok = std.zig.Tokenizer.init(source);
        var before: [2][]const u8 = .{ "", "" };
        while (true) {
            const t = tok.next();
            if (t.tag == .eof) break;
            const text = source[t.loc.start..t.loc.end];
            if (std.mem.eql(u8, before[0], "Ast") and std.mem.eql(u8, before[1], ".") and std.mem.startsWith(u8, text, "parse")) {
                calls += 1;
                errdefer std.debug.print("{s} calls the parser; use parseSource\n", .{entry.path});
                try std.testing.expect(calls == 1 and std.mem.eql(u8, entry.path, "branches.zig"));
            }
            before = .{ before[1], text };
        }
    }
    try std.testing.expectEqual(1, calls);
}

test "IfBodies: which conditions have parts with counters" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { [:0]const u8, IfBodies.Parts }{
        .{ "a", .none },
        .{ "!(a == b)", .none },
        .{ "a and (b or c)", .plain },
        .{ "!(a or b)", .other },
        .{ "a and !(b or c)", .other },
        .{ "(a and b) == c", .other },
        .{ "f() catch false", .other },
        .{ "a orelse b", .other },
    }) |case| {
        const cond, const want = case;
        const src = try std.fmt.allocPrintSentinel(arena.allocator(), "fn f() void {{\n if ({s})\n g();\n}}", .{cond}, 0);
        const bodies = (try IfBodies.parse(arena.allocator(), src)).?;
        try std.testing.expectEqual(want, bodies.arms[0].parts);
    }
    var source: std.ArrayList(u8) = .empty;
    try source.appendSlice(arena.allocator(), "fn f() void {\n if (a");
    for (0..60_000) |_| try source.appendSlice(arena.allocator(), " and a");
    try source.appendSlice(arena.allocator(), ")\n g();\n}");
    const long = try arena.allocator().dupeSentinel(u8, source.items, 0);
    const bodies = (try IfBodies.parse(arena.allocator(), long)).?;
    try std.testing.expectEqual(.plain, bodies.arms[0].parts);
}

fn expectSharedLines(want: []const u32, source: [:0]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const lines = (try sharedCodeLines(arena.allocator(), source)).?;
    var got: std.ArrayList(u32) = .empty;
    var it = lines.keyIterator();
    while (it.next()) |line| try got.append(arena.allocator(), line.*);
    std.mem.sort(u32, got.items, {}, std.sort.asc(u32));
    try std.testing.expectEqualSlices(u32, want, got.items);
}

test "sharedCodeLines: what the code after a body can carry the line of" {
    try expectSharedLines(&.{ 5, 9, 14, 16, 20, 24, 29, 30, 31 },
        \\fn f(a: bool, b: bool, list: []const u8) void {
        \\    defer g();
        \\    if (a) {
        \\        g();
        \\        return;
        \\    }
        \\    const at = for (list) |v| { if (v == 1) break v; } else 9;
        \\    defer if (a) {
        \\        defer h();
        \\        g();
        \\        g();
        \\    };
        \\    const c = if (a) 1 else
        \\        2;
        \\    if (b) {
        \\        defer g();
        \\        h();
        \\    }
        \\    if (a) {
        \\        g();
        \\    } else {
        \\        // An inner body ends the outer one.
        \\        while (a) {
        \\            g();
        \\        }
        \\    }
        \\    if (b) {
        \\        if (a)
        \\            g(at, c)
        \\        else if (b) g();
        \\    } else if (a) return;
        \\    errdefer {
        \\        g();
        \\    }
        \\}
    );
}
