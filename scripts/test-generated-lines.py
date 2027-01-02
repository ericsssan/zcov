#!/usr/bin/env python3
"""Checks reported lines against programs that know which of their lines ran.

Usage: test-generated-lines.py <zig-cov> [<seed>...]

Each seed gives a random program. A copy with a mark in front of every
statement is run first, which tells the lines that ran. The program itself, in
which those lines are labelled `//@T` and the others `//@M`, is then measured
with `zig-cov test`. In Debug no line that ran may be reported missed. For the
programs in RECORDED, no fewer of the lines that ran may be reported run than it
says, no more of them missed, and as many of the lines that never ran run.

Without seeds, the programs in RECORDED are checked. Those of the seeds named
are checked in Debug and in ReleaseSafe.
"""
import os
import platform
import random
import re
import subprocess
import sys
import tempfile

FUNCTIONS = 150
# Per platform, seed and mode: the lines that ran and are reported run, those
# that ran and are reported missed, the others being not settled, and the lines
# that never ran and are reported run.
RECORDED = {
    'Darwin arm64': {
        (1, 'Debug'): (1407, 0, 0), (2, 'Debug'): (1541, 0, 0), (3, 'Debug'): (1589, 0, 0),
        (16, 'ReleaseSafe'): (1214, 10, 2), (19, 'ReleaseSafe'): (1067, 14, 5), (27, 'ReleaseSafe'): (1195, 12, 3),
    },
    'Linux x86_64': {
        (1, 'Debug'): (1418, 0, 0), (2, 'Debug'): (1566, 0, 0), (3, 'Debug'): (1607, 0, 0),
        (16, 'ReleaseSafe'): (1228, 3, 5), (19, 'ReleaseSafe'): (1087, 10, 5), (27, 'ReleaseSafe'): (1197, 10, 7),
    },
}

HEAD = '''const std = @import("std");
noinline fn act(v: u64) void { std.mem.doNotOptimizeAway(v); }
noinline fn act2(v: u64, w: u64) void { std.mem.doNotOptimizeAway(v +% w); }
noinline fn ask(v: u64) u64 { std.mem.doNotOptimizeAway(v); return v; }
noinline fn may(d: bool) error{X}!void { std.mem.doNotOptimizeAway(d); if (d) return error.X; }
noinline fn get(d: bool, v: u64) error{X}!u64 { std.mem.doNotOptimizeAway(d); return if (d) error.X else v; }
noinline fn opt(d: bool, v: u64) ?u64 { std.mem.doNotOptimizeAway(d); return if (d) null else v; }
var glob: u64 = 0;
const Box = struct {
    b: bool,
    noinline fn open(x: Box) bool { std.mem.doNotOptimizeAway(x); return x.b; }
};
const In = struct { c: [4]bool, n: u64, xs: []const u64 };
'''
MARKS = '''var hits: [{}]bool = @splat(false);
fn hit(i: usize) void {{ hits[i] = true; }}
fn hc(i: usize, c: bool) bool {{ hits[i] = true; return c; }}
'''
RUN = '''fn run(f: anytype, a0: In) void {
    var a = a0;
    std.mem.doNotOptimizeAway(&a);
    var r: u64 = 1;
    f(&a, &r, a.n) catch {};
    std.mem.doNotOptimizeAway(&r);
    std.mem.doNotOptimizeAway(&glob);
}
'''
# How a labelled line is written, plain and marked: a statement, the body of a
# conditional without braces, the same before an `else`, the condition of an
# `else if`, the value of a switch prong, and the value of a last `else`.
FORMS = {
    'statement': ('{st}', 'hit({m}); {st}'),
    'body': ('{st}', '{{ hit({m}); {st} }}'),
    'body_else': ('{expr}', '{{ hit({m}); {st} }}'),
    'condition': ('{st}{post}', 'hc({m}, {st}){post}'),
    'prong': ('{st},', 'q{m}: {{ hit({m}); break :q{m} {st}; }},'),
    'else_value': ('{st};', 'q{m}: {{ hit({m}); break :q{m} {st}; }};'),
}


class Scope:
    """What a statement may do to leave: whether it is in a loop, and whether
    its function returns errors."""

    def __init__(self, loop, errors):
        self.loop = loop
        self.errors = errors

    def leave(self):
        ways = ['return;', 'return;']
        if self.errors:
            ways.append('return error.X;')
        if self.loop:
            ways += ['break;', 'continue;']
        return ways


class Program:
    def __init__(self, seed, functions):
        self.rng = random.Random(seed)
        self.out = []  # (indent, text) or (indent, prefix, statement, form, post, mark)
        self.marks = 0
        self.names = 0
        self.helpers = []
        self.calls = []
        for k in range(functions):
            if k % 6 == 0:
                self.helpers = [self.function('inline fn' if (k // 6 + j) % 2 else 'fn', k * 2 + j) for j in range(2)]
            f = self.function('noinline fn', k)
            for _ in range(self.rng.choice((1, 1, 2, 3, 4))):
                c = ', '.join('true' if self.chance(.5) else 'false' for _ in range(4))
                xs = ', '.join(str(self.rng.randrange(9)) for _ in range(self.rng.choice((0, 1, 3))))
                self.calls.append(f'run({f}, .{{ .c = .{{ {c} }}, .n = {self.rng.randrange(16)}, .xs = &.{{ {xs} }} }});')

    def chance(self, p):
        return self.rng.random() < p

    def name(self, prefix):
        self.names += 1
        return f'{prefix}{self.names}'

    def line(self, ind, text):
        self.out.append((ind, text))

    def mark(self, ind, st, form='statement', pre='', post=''):
        self.marks += 1
        self.out.append((ind, pre, st, form, post, self.marks))

    def cond(self, deep=False):
        r = self.rng
        k = r.randrange(5 if deep else 9)
        if k < 3:
            return f'in.c[{r.randrange(4)}]'
        if k == 3:
            return f'(in.n +% {r.randrange(4)}) & {r.choice((1, 2, 4))} == 0'
        if k == 4:
            return f'n & {r.choice((1, 2, 4))} != 0'
        if k == 5:
            return f'({self.cond(True)}) and ({self.cond(True)})'
        if k == 6:
            return f'({self.cond(True)}) or ({self.cond(True)})'
        if k == 7:
            return f'!({self.cond(True)})'
        return f'ask(n) & {r.choice((1, 2, 4))} == 0'

    def simple(self):
        c = self.rng.randrange(1, 99)
        return self.rng.choice((
            f'r.* +%= {c};', f'act({c});', f's = n +% {c};', f'n +%= {c};', f'glob = {c};',
            'glob +%= n;', f'act2(n, {c});', 'r.* = s;', 'r.* ^= n;', 's +%= ask(n);',
        ))

    def body(self, ind, scope, depth):
        for _ in range(self.rng.randrange(1, 4)):
            self.statement(ind, scope, depth - 1)
        if self.chance(.15):
            self.mark(ind, self.rng.choice(scope.leave()))

    def value(self, ind, label, scope):
        if self.chance(.6):
            self.statement(ind, Scope(False, scope.errors), 0)
        self.mark(ind, f'break :{label} {self.rng.choice(("n", "s", "7"))};')

    def else_if(self, ind, post):
        self.mark(ind, self.cond(), 'condition', '} else if (', f'){post}')

    def statement(self, i, scope, depth):
        r = self.rng
        c = self.cond()
        k = r.randrange(31) if depth > 0 else r.randrange(6)
        if k == 0 and scope.errors:
            self.mark(i, f'try may({c});')
        elif k == 1:
            self.mark(i, f's = get({c}, n) catch {r.randrange(9)};')
        elif k == 2:
            self.mark(i, f's = opt({c}, n) orelse return;')
        elif k == 3 and self.helpers:
            self.mark(i, f'{r.choice(self.helpers)}(in, r, n +% {r.randrange(4)});')
        elif k <= 5:
            self.mark(i, self.simple())
        elif k <= 8:  # if, with else ifs and an else
            self.mark(i, f'if ({c}) {{')
            self.body(i + 1, scope, depth)
            for _ in range(r.choice((0, 0, 1, 2))):
                self.else_if(i, ' {')
                self.body(i + 1, scope, depth)
            if self.chance(.6):
                self.line(i, '} else {')
                self.body(i + 1, scope, depth)
            self.line(i, '}')
        elif k <= 10:  # the last arm shares the line of the brace before it
            self.mark(i, f'if ({c}) {{')
            self.body(i + 1, scope, depth)
            for _ in range(r.randrange(3)):
                self.else_if(i, ' {')
                self.body(i + 1, scope, depth)
            last = r.choice([self.simple()] + scope.leave())
            form = r.randrange(3)
            if form == 0:
                self.mark(i, last, 'body', '} else ')
            else:
                self.else_if(i, f' {last}' if form == 1 else f' {{ {last} }}')
        elif k == 11:  # an if with braces as the body of one without
            self.mark(i, f'if ({c})')
            self.mark(i + 1, self.cond(), 'condition', 'if (', ') {')
            self.body(i + 2, scope, depth)
            self.else_if(i + 1, f' {{ {self.simple()} }};')
        elif k == 12:  # bodies without braces
            self.mark(i, f'if ({c})')
            if self.chance(.5):
                self.mark(i + 1, self.simple(), 'body_else')
                self.line(i, 'else')
            self.mark(i + 1, self.simple(), 'body')
        elif k <= 14:  # an if as a value
            a, b = self.name('b'), self.name('b')
            self.mark(i, f'{r.choice(("s =", "r.* +%=", "n +%="))} if ({c}) {a}: {{')
            self.value(i + 1, a, scope)
            if self.chance(.5):
                self.else_if(i, f' {b}: {{')
                self.value(i + 1, b, scope)
                self.mark(i, r.choice(('n', 'ask(s)', 'n +% 5')), 'else_value', '} else ')
            else:
                self.line(i, f'}} else {b}: {{')
                self.value(i + 1, b, scope)
                self.line(i, '};')
        elif k == 15:
            self.mark(i, 'switch (n & 3) {')
            for p in r.choice((('0', '1', '2, 3'), ('0', '2'))):
                self.line(i + 1, f'{p} => {{')
                self.body(i + 2, scope, depth)
                self.line(i + 1, '},')
            self.line(i + 1, 'else => {')
            self.body(i + 2, scope, depth)
            self.line(i + 1, '},')
            self.line(i, '}')
        elif k == 16:
            self.mark(i, 's = switch (n & 7) {')
            for p in range(r.randrange(2, 6)):
                self.mark(i + 1, r.choice((f'n +% {p}', str(p), 'ask(n)')), 'prong', f'{p} => ')
            self.mark(i + 1, r.choice(('n', '7', 'ask(s)')), 'prong', 'else => ')
            self.line(i, '};')
        elif k == 17:
            x = self.name('x')
            self.mark(i, f'for (in.xs) |{x}| {{')
            self.line(i + 1, f'n +%= {x};')
            self.body(i + 1, Scope(True, scope.errors), depth)
            self.line(i, '}')
        elif k == 18:
            w = self.name('w')
            self.line(i, '{')
            self.line(i + 1, f'var {w}: u64 = 0;')
            self.mark(i + 1, f'while ({w} < in.xs.len) : ({w} += 1) {{')
            self.body(i + 2, Scope(True, scope.errors), depth)
            self.line(i + 1, '}')
            self.line(i, '}')
        elif k == 19:
            self.mark(i, self.simple(), 'body', 'defer ')
        elif k == 20 and scope.errors:
            self.mark(i, self.simple(), 'body', 'errdefer ')
        elif k == 21:
            self.mark(i, f'if ({c}) {r.choice(scope.leave())}')
        elif k == 22:
            self.mark(i, f'may({c}) catch {{')
            self.body(i + 1, scope, depth)
            self.line(i, '};')
        elif k == 23:
            b = self.name('b')
            self.mark(i, f's = opt({c}, n) orelse {b}: {{')
            self.value(i + 1, b, scope)
            self.line(i, '};')
        elif k == 24:
            v = self.name('v')
            self.mark(i, f'if (opt({c}, n)) |{v}| {{')
            self.mark(i + 1, f's +%= {v};')
            self.body(i + 1, scope, depth)
            self.line(i, '} else {')
            self.body(i + 1, scope, depth)
            self.line(i, '}')
        elif k <= 26:  # a loop with an else
            x = self.name('x')
            if self.chance(.5):
                self.mark(i, f'for (in.xs) |{x}| {{')
                self.line(i + 1, f'n +%= {x};')
            else:
                self.line(i, f'var {x}: u64 = 0;')
                self.mark(i, f'while ({x} < in.xs.len) : ({x} += 1) {{')
            self.body(i + 1, Scope(True, scope.errors), depth)
            if self.chance(.5):
                self.line(i, '} else {')
                self.body(i + 1, scope, depth)
                self.line(i, '}')
            else:
                self.mark(i, r.choice([self.simple()] + scope.leave()), 'body', '} else ')
        elif k == 27:  # two braces on a line
            self.mark(i, f'if ({c}) {{')
            self.mark(i + 1, f'if ({self.cond()}) {{')
            self.body(i + 2, scope, depth)
            end = r.randrange(3)
            if end == 0:
                self.line(i + 1, '} }')
            elif end == 1:
                self.mark(i + 1, self.simple(), 'body', '} } else ')
            else:
                self.mark(i + 1, self.cond(), 'condition', '} } else if (', ') {')
                self.body(i + 1, scope, depth)
                self.line(i, '}')
        elif k == 28:  # the next statement shares the line of the brace
            self.mark(i, f'if ({c}) {{')
            self.body(i + 1, scope, depth)
            self.mark(i, self.simple(), 'statement', '} ')
        else:  # braces in the right side of an `and` or `or`
            left, right, b = f'({c}) {r.choice(("and", "or"))}', self.cond(True), self.name('b')
            form = r.randrange(4)
            if form == 0:
                self.mark(i, f'glob +%= @intFromBool({left} (Box{{ .b = {right} }}).open());')
            elif form == 1:
                self.mark(i, f'if ({left} Box.open(.{{ .b = {right} }})) {self.simple()}')
            elif form == 2:
                self.mark(i, f'n +%= @intFromBool({left} {b}: {{ act(4); break :{b} {right}; }});')
            else:
                self.mark(i, f'glob +%= @intFromBool({left} {b}: {{')
                self.statement(i + 1, Scope(False, scope.errors), depth - 1)
                self.mark(i + 1, f'break :{b} {right};')
                self.line(i, '});')

    def function(self, kind, k):
        main = kind == 'noinline fn'
        f = self.name('main' if main else 'helper')
        self.line(0, f'{kind} {f}(in: *const In, r: *u64, n0: u64) {"error{X}!void" if main else "void"} {{')
        self.line(1, 'var n = n0;')
        self.line(1, 'var s: u64 = 3;')
        self.line(1, '_ = .{ &n, &s, in, r };')
        for _ in range(self.rng.randrange(2, 5) if main else 2):
            self.statement(1, Scope(False, main), self.rng.choice((2, 3)) if main else 1)
        self.line(1, 'std.mem.doNotOptimizeAway(&s);')
        self.line(0, '}')
        return f

    def source(self, ran=None):
        """The labelled program, or the one with marks when `ran` is None."""
        s = [HEAD, RUN]
        if ran is None:
            s.append(MARKS.format(self.marks + 1))
        for ind, *x in self.out:
            text = x[0]
            if len(x) > 1:
                pre, st, form, post, m = x
                plain, marked = FORMS[form]
                text = pre + (marked if ran is None else plain).format(st=st, expr=st.rstrip(';'), post=post, m=m)
                if ran is not None:
                    text += ' //@T' if m in ran else ' //@M'
            s.append('    ' * ind + text + '\n')
        s.append('test "all" {\n    ' + '\n    '.join(self.calls) + '\n')
        if ran is None:
            s.append('    for (hits, 0..) |h, i| if (h) std.debug.print("RAN {d}\\n", .{i});\n')
        s.append('}\n')
        return ''.join(s)


BUILD = '''const std = @import("std");
pub fn build(b: *std.Build) void {
    // The optimiser's choices, and so the numbers in RECORDED, depend on the CPU.
    const target = b.resolveTargetQuery(.{ .cpu_model = .baseline });
    const t = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("root.zig"), .target = target, .optimize = b.standardOptimizeOption(.{}) }) });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(t).step);
}
'''


def run(args, cwd):
    p = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if p.returncode != 0:
        sys.exit(f'{" ".join(args)} failed:\n{p.stdout[-4000:]}')
    return p.stdout


def write(path, text):
    with open(path, 'w') as f:
        f.write(text)


def check(cov, seed, mode):
    """Returns how many lines that ran are reported run, those reported missed,
    and the lines reported run that never ran."""
    program = Program(seed, FUNCTIONS)
    with tempfile.TemporaryDirectory() as tmp:
        write(f'{tmp}/marked.zig', program.source())
        ran = {int(m) for m in re.findall(r'RAN (\d+)$', run(['zig', 'test', 'marked.zig', '--cache-dir', 'marked-cache'], tmp), re.M)}
        os.remove(f'{tmp}/marked.zig')
        source = program.source(ran)
        write(f'{tmp}/root.zig', source)
        write(f'{tmp}/build.zig', BUILD)
        run([cov, 'test', '--format=lcov', '--output=cov.lcov', '--', f'-Doptimize={mode}'], tmp)
        with open(f'{tmp}/cov.lcov') as f:
            report = f.read()
    count, here = {}, False
    for l in report.splitlines():
        if l.startswith('SF:'):
            here = l.endswith('root.zig')
        elif here and l.startswith('DA:'):
            n, c = l[3:].split(',')[:2]
            count[int(n)] = int(c)
    right, missed, false_runs, labels = 0, [], [], 0
    for n, text in enumerate(source.splitlines(), 1):
        label = text[-4:]
        labels += label in ('//@T', '//@M')
        right += label == '//@T' and count.get(n, 0) > 0
        if label == '//@T' and count.get(n) == 0:
            missed.append(f'{seed} {mode}:{n}: {text.strip()}')
        if label == '//@M' and count.get(n, 0) > 0:
            false_runs.append(f'{seed} {mode}:{n}: {text.strip()}')
    print(f'seed {seed} {mode}: {len(ran)} of {labels} lines ran, {right} of them reported run and {len(missed)} missed, {len(false_runs)} others reported run')
    return right, missed, false_runs


def main():
    cov = os.path.abspath(sys.argv[1])
    here = f'{platform.system()} {platform.machine()}'
    recorded = RECORDED.get(here, {})
    programs = [(int(s), m) for s in sys.argv[2:] for m in ('Debug', 'ReleaseSafe')] or list(recorded)
    if not programs:
        sys.exit(f'nothing is recorded for {here}: name the seeds to check')
    failed = False
    for seed, mode in programs:
        name = f'seed {seed} {mode}'
        right, missed, false_runs = check(cov, seed, mode)
        least, most, false = recorded.get((seed, mode), (1, 0 if mode == 'Debug' else None, None))
        if right < least:
            print(f'{name}: only {right} lines that ran are reported run, not {least}')
        if most is not None and len(missed) > most:
            for l in missed:
                print('ran, reported missed:', l)
            print(f'{name}: {len(missed)} lines that ran are reported missed, not {most}')
        if false is not None and len(false_runs) != false:
            for l in false_runs:
                print('never ran, reported run:', l)
            print(f'{name}: {len(false_runs)} lines that never ran are reported run, not {false}.'
                  + (' Lower the number in RECORDED.' if len(false_runs) < false else ''))
        failed |= right < least or most is not None and len(missed) > most or false not in (None, len(false_runs))
    sys.exit(failed)


main()
