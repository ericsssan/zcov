# zig-cov

[![CI](https://github.com/ericsssan/zcov/actions/workflows/ci.yml/badge.svg)](https://github.com/ericsssan/zcov/actions/workflows/ci.yml)
[![codecov](https://codecov.io/gh/ericsssan/zcov/branch/main/graph/badge.svg)](https://codecov.io/gh/ericsssan/zcov)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

> The coverage badge is measured by zig-cov on its own test suite.

Cross-platform code coverage for Zig. One command, no external dependencies.

```
zig-cov test
```

```
Filename                        Lines      Hit    Miss   Coverage
----------------------------------------------------------------
src/main.zig                       84       71      13      84.5%
src/coverage.zig                   58       58       0     100.0%
src/report/lcov.zig                32       32       0     100.0%
src/report/summary.zig             61       55       6      90.2%
----------------------------------------------------------------
Total                             235      216      19      91.9%
```

## Why

Zig has no native coverage tool. [Issue #352](https://github.com/ziglang/zig/issues/352) has been open since May 2017. Existing workarounds are fragmented:

| Tool | Platform | Requires |
|------|----------|---------|
| kcov | Linux; macOS works but requires build-from-source, code signing, and breaks on DWARF/clang updates; ARM64 untested | Homebrew deps + codesign |
| grindcov | Linux only | Valgrind (no ARM64 support) |

None work on all platforms. None produce standard output formats without configuration. Apple Silicon is the worst-served target — Valgrind has no ARM64 support, kcov's macOS support is partial.

zig-cov is written in Zig, ships as a single binary, and works on Linux and macOS without any additional tools.

## How it works

zig-cov uses the same SanitizerCoverage instrumentation Zig's built-in fuzzer relies on: inline 8-bit counters plus a table of the program counters they correspond to. The runtime:

1. Reads `__sancov_cntrs` (one byte per instrumented block) and `__sancov_pcs1` (that block's address) at process exit
2. Writes both to a `.zcov` binary file

Recording the whole table rather than only what ran is what makes misses real: a block with a zero counter never executed (or, since the 8-bit counters wrap, ran an exact multiple of 256 times). The table's addresses, together with each function's decoded control flow, then tell which of the code without a counter of its own ran too. An optimised build can move a counter's increment away from the table's address, so there the report is approximate (see [Limitations](#limitations)).

The CLI then maps those PC addresses back to `file:line` locations using DWARF debug information via `std.debug.Info` (supports ELF on Linux, Mach-O on macOS).

### Why SanitizerCoverage over alternatives

| | SanitizerCoverage | LLVM source-based | ptrace (kcov) | Source rewriting |
|-|:-----------------:|:-----------------:|:-------------:|:----------------:|
| Compile overhead | < 2x | 14x | none | needs Zig parser |
| Runtime overhead | 5–15% | 5–30% | 10–50% | ~3% |
| Cross-platform | yes | yes | platform-specific | yes |
| Accuracy | line-level | expression-level | line-level | line-level |
| Uses existing Zig infra | yes | needs flag exposure | external tool | full parser needed |

There is no zig-cov code on the instrumentation hot path: LLVM emits an inline byte increment per block, and the runtime reads the counters once, at process exit.

## Installation

zig-cov supports these Zig versions, on Linux and macOS:

- `0.17.1`, the stable release
- `0.18.0-dev.1708+99ab0934a`, a development build

CI builds and tests zig-cov with both on Linux; macOS is not run in CI. Newer
development builds may not work.
zig-cov must be built with the same Zig version as the project you measure.

The line tables of 0.17.1 give some functions, seen with generic ones, a wrong
line at the start and at some places further on. zig-cov corrects the start, and
later rows that have no column, so a few lines can keep the wrong number. It
reads the source file for this, which must be present, unchanged since the tests
were built and at most 64 MB.

The two versions compile the same code differently, so their reports for one
project can differ: in whether test-body lines and test functions are measured,
in per-line hit counts and in block totals. Compare coverage figures only
between runs made with the same version.

### Download

Releases after v0.3.0 carry archives for Linux on x86_64 and aarch64, one for
each Zig version above. On a glibc system, run the following, with `zig` set to
the version you use (`0.17.1` or `0.18.0-dev.1708`):

```sh
zig=0.17.1
name=zig-cov-$(uname -m)-linux-zig-$zig
url=https://github.com/ericsssan/zcov/releases/latest/download
curl -fLO "$url/$name.tar.gz" -O "$url/SHA256SUMS" &&
  sha256sum --check --ignore-missing SHA256SUMS &&
  tar -xzf "$name.tar.gz" &&
  export PATH="$PWD/$name:$PATH"
```

Then run `zig-cov test` in your project. `zig-cov` and `zig-cov-rt.o` must stay
in the same directory. If the download gives a 404, the latest release has no
archives: build from source.

The same releases carry macOS archives, named
`zig-cov-<x86_64|aarch64>-macos-zig-<version>-untested.tar.gz`. They are
cross-compiled on Linux, and are not run or tested before they are published.

### Nix

The flake builds zig-cov for Linux with Zig 0.17.1. It uses the `zig` on your
`PATH`, which must be 0.17.1 too:

```sh
nix run github:ericsssan/zcov -- test
```

### Build from source

```sh
git clone https://github.com/ericsssan/zcov
cd zcov
zig build -Doptimize=ReleaseSafe
# Produces: zig-out/bin/zig-cov  and  zig-out/lib/zig-cov-rt.o
```

Copy both to a directory on your `$PATH` (they must stay in the same directory).

To see what it produces before setting up your own project, run the demo from
the checkout:

```sh
scripts/demo.sh
```

It builds zig-cov, runs the sample project's tests (`test/sample`) under
coverage, and prints the summary table, part of the JSON, the lines LCOV
records as missed, and where the HTML page is. It also shows `--fail-under`
failing the run. The reports are written to `zig-out/demo/`. Each step reruns
the sample's tests, so it takes a minute or two. Arguments are passed to
`zig build`, e.g. `scripts/demo.sh -j4`.

## Setup

None: nothing needs to be added to your `build.zig`. Run `zig-cov test` in a
project that has a `build.zig` with a `test` step.

`zig build` has no flag that reaches into a project's test compiles, so
`zig-cov test` runs your build through a small wrapper build script instead:

1. It writes `.zig-cov-build-<random>.zig` next to your `build.zig` (it has to
   sit there: `zig build` treats the build file's directory as the build root,
   and the wrapper imports your `build.zig`).
2. It runs `zig build --build-file .zig-cov-build-<random>.zig test`. The
   wrapper calls your `build` function unchanged, then walks every step your
   build declared and instruments each test compile step it reaches (see
   below).
3. It deletes the wrapper, and its per-run temp directory `zig-cov-<random>`
   under `$TMPDIR` (or `/tmp`), when the run ends, pass or fail, and also when
   zig-cov is interrupted with Ctrl-C, SIGTERM (a cancelled CI job) or SIGHUP.
   A signal that was ignored when zig-cov started (`nohup`, `trap '' HUP`)
   stays ignored, and the run carries on. Ctrl-C reaches the whole process
   group; a SIGTERM sent to zig-cov alone ends zig-cov but leaves its
   `zig build` running until it finishes.

Your `build.zig` and the rest of the project are not modified. A process
killed with SIGKILL, or a crash, can still leave the wrapper and the
`zig-cov-<random>` temp directory behind; both are safe to delete, and you can
keep the wrapper out of version control with this line in `.gitignore`:

```
.zig-cov-build-*.zig
```

zig-cov runs the tests with
`zig build test -Dcoverage=true -Dcoverage-rt=<path>` on your own `build.zig`,
not through the wrapper, in these cases:

- Your `build.zig` contains the exact string literal `"coverage-rt"` outside
  comments. That literal triggers the bypass, and the build script still
  needs to implement the manual coverage setup below. zig-cov still writes the
  wrapper in this case, and after the run configures the project a second time
  through it (`zig build --build-file .zig-cov-build-<random>.zig
  --list-steps`, which builds and runs nothing) to list the tests built for
  another target, among what `test` runs and any step named in the arguments
  after `--`. The listing fails when the wrapper cannot be written, when the
  arguments after `--` name a build file (`--build-file`), or on Zig 0.18 when
  `build.zig` calls `b.lazyImport`; the run then counts as
  [not checked](#incomplete-runs). On 0.17 the listing works with
  `b.lazyImport`.
- Your `build.zig` calls `b.lazyImport` and does not contain that literal.
  zig-cov does not use the wrapper for it, on either Zig version: on 0.18 the
  call only compiles when your `build.zig` is the build script `zig build`
  runs. Such a project needs the optional setup; without it, the run fails
  with `invalid option: "coverage"`, after a note saying why.
- The project directory is not writable, or zig-cov cannot open it to clean
  up after a signal. zig-cov says so; this, too, works when the project has
  the optional setup.
- Your `build.zig` is over 16 MiB, too large for zig-cov to check. zig-cov
  says so.

In the last three cases nothing can list the tests built for another target,
so the run counts as [not checked](#incomplete-runs) and does not meet a
`--fail-under` above 0.

Instrumented test binaries take turns. `zig-cov test` sets `ZIG_COV_LOCK`
to a lock file, and each instrumented binary holds it from before `main`
until the process exits. This also protects tests that initialize Zig's fuzzer,
which can race on `tmp/libfuzzer.log` on macOS. A binary whose tests fail or
crash does not stop the others from running and being measured.

Arguments after `--` still go to `zig build`.

The wrapper applies these settings to each test compile step built for the
machine zig-cov runs on (same CPU architecture, OS and ABI). Tests for other
targets, as in a cross-compiled test matrix, are left as they are: the runtime
object is built for the host, and they could not run here to produce coverage
anyway. zig-cov lists the ones it leaves out. That includes a test for this
machine built for another C ABI (`-Dtarget=native-native-musl` on a glibc
system), which could run here but would link the runtime against the wrong
libc. Each instrumented test gets its own copy of its root module, so a
module it shares with an executable or with other tests (as in the `zig init`
template, where the exe's tests use the exe's root module) is not changed:
the executable is built as usual, and each test binary links the runtime once.
The copy keeps its debug info, which a release mode such as `ReleaseSmall`
would otherwise strip; `strip = true` set by the project stands, and that test
binary cannot be measured.
If the root module imports itself, or sits in an import cycle, the modules in
that cycle are copied with it. C and C++ sources are compiled without
instrumentation (see Limitations).

For tests using the default Zig test runner and standard library, including
the fresh `zig init` template, the wrapper uses a copy of the installed test
runner that runs `std.testing.fuzz` as an ordinary unit test. The callback
runs once for each supplied corpus entry and once with an empty input, just
as it does in a plain unit test run. This keeps the coverage counters without
starting a fuzzing campaign. Use `zig build test --fuzz` to fuzz the project.

If the installed default runner lacks the expected source markers, automatic
coverage aborts with `zig-cov: unsupported default Zig test runner at <path>`,
even for projects without fuzz tests. The CI check for coverage of the
`zig init` template runs on both supported Zig versions.

Projects with a custom runner, a per-test Zig library override, or the
optional setup below control their own test runner.

```zig
unit_tests.use_llvm = true;                  // required (see note below)
unit_tests.root_module.fuzz = true;          // emits counters + PC table
unit_tests.root_module.link_libc = true;     // required (see note below)
unit_tests.root_module.addObjectFile(.{ .cwd_relative = "<path to zig-cov-rt.o>" });
```

> **Why these three?**
> - `fuzz`: this switch makes LLVM emit the inline 8-bit counters and their table of block addresses (`__sancov_cntrs` / `__sancov_pcs1`) that zig-cov reads. It also makes Zig's default test binary require the build runner. With the optional setup and Zig's unmodified runner, calling `std.testing.fuzz` in an instrumented binary can crash. Use the wrapper for those tests, or leave their binaries uninstrumented when configuring coverage manually.
> - `use_llvm`: instrumentation is only emitted by the LLVM backend. The self-hosted backends emit **none**, silently, so forcing LLVM is required.
> - `link_libc`: the runtime writes the `.zcov` from a libc `atexit` handler (and uses `fopen`). Without libc, `std.process.exit` exits via a raw syscall on Linux and the handler never runs.
>
> `zig-cov-rt.o` is a relocatable object, so the sancov symbols are force-included (a static archive gets dropped by `lld`).

### Optional: choosing what gets instrumented

Every step with `kind == .test` that any top-level step depends on is
instrumented, including tests from dependencies that your steps pull in. A run
step that has its own environment (`clearEnvironment()`) and uses a test binary
(`addRunArtifact`, `addArtifactArg`, `addFileArg(t.getEmittedBin())`) also
gets `ZIG_COV_DIR` and `ZIG_COV_LOCK`; other run steps are left as they are. If
you want to choose for yourself (for instance to leave one test binary
uninstrumented), configure coverage manually. When `build.zig` contains the
exact string literal `"coverage-rt"` outside comments, zig-cov bypasses the
wrapper. Your build script still needs to declare both options zig-cov passes
and instrument the steps you want:

```zig
const coverage = b.option(bool, "coverage", "Enable zig-cov") orelse false;
const rt_path  = b.option([]const u8, "coverage-rt", "zig-cov-rt path") orelse null;

if (coverage) {
    unit_tests.use_llvm = true;
    unit_tests.root_module.fuzz = true;
    unit_tests.root_module.link_libc = true;
    if (rt_path) |p| unit_tests.root_module.addObjectFile(.{ .cwd_relative = p });
}
```

This snippet is optional. Earlier versions of zig-cov required it, so projects
that have it keep working unchanged.

If you instrument an executable this way that starts instrumented children,
note `ZIG_COV_LOCK`: the runtime takes the lock in a constructor before `main`
and then removes the variable, so children started afterwards do not wait for
it. A process that copied its environment before that constructor ran, and
passes the copy to an instrumented child, would make the child wait for the
parent to exit: a deadlock if the parent waits for the child. zig-cov's own `build.zig` uses it, to keep the test
binary whose root module is the runtime itself uninstrumented.

## Usage

### Run tests and generate a report

```sh
# Summary to stdout (default)
zig-cov test

# LCOV format (for Codecov, Coveralls, lcov --genhtml, etc.)
zig-cov test --format=lcov --output=coverage.lcov

# Self-contained HTML report (source view with syntax highlighting)
zig-cov test --format=html --output=coverage.html

# Multi-page HTML report (open coverage/index.html)
zig-cov test --format=html-pages --output=coverage

# JSON for scripting (stdout by default, so it pipes)
zig-cov test --format=json | jq '.summary.line_percent'

# Cobertura XML (Jenkins, GitLab CI, Codecov)
zig-cov test --format=cobertura --output=coverage.xml

# Inline annotations on the PR diff (inside GitHub Actions)
zig-cov test --format=github

# Fail the build if coverage drops below a threshold
zig-cov test --fail-under=80

# Pass extra args to zig build
zig-cov test -- --summary all
```

When a recorded source path matches the project directory lexically at a path
component boundary, the multi-page report strips the project prefix. For
example, with project directory `/project`, `/project/src/math.zig` opens at
`files/src/math.zig.html`. Other absolute spellings go under `files/~a/`,
and relative spellings go under `files/~r/`. The report escapes `.` and
`..` components as literal path data. It uses lowercase ASCII filenames,
escaping bytes such as uppercase letters, spaces, and Unicode as `~hh`
(two hexadecimal digits). The index displays the original paths.

Sorting the multi-page HTML index requires JavaScript. The Lines and Functions
columns sort measured coverage by the exact fraction of items covered. Ties
preserve the original file path order, and rows with unmeasured coverage sort
last in both directions. The Branches column currently shows “not measured”
for every file.

If tests fail or crash, `zig-cov test` still writes the report for everything
that ran, then exits with `zig build test`'s exit code, so CI still goes red.

### Exit codes

| Code | Meaning |
|------|---------|
| `0` | Tests passed and coverage met `--fail-under` (if given) |
| `1` | Line coverage is below `--fail-under`, or `--fail-under` is above 0 and the run is not [known to be complete](#incomplete-runs) (any `--format`) |
| `n` | `zig build test` failed and exited with code `n`; this is `zig build`'s own exit code, passed through unchanged (normally `1`) |
| `128+n` | `zig build test` was killed by signal `n` |
| `125` | zig-cov itself failed: bad arguments, I/O error, no coverage data, `zig build` stopped or ended in an unknown way, or an internal error |

Because `n` is passed through, a `zig build` that itself exits with `125` or
with `128+n` (for example because a child it ran was killed by a signal) looks
the same as zig-cov's own codes. Read the log to tell them apart.

A test failure takes precedence over `--fail-under`.

### Incomplete runs

zig-cov keeps a list of what a run is missing or could not check, and
a `--fail-under` above 0 is met only when that list is empty, however high the
figure (`completeness_unknown`, below, does not count).
It warns about each entry:

| Kind in the status file | Class | What happened |
|------|------|------|
| `stale_capture` | lost | `report` left out a `.zcov` that is [not from the build on disk](#generate-a-report-from-existing-zcov-files) |
| `unreadable_capture` | lost | A `.zcov` file cannot be read or resolved, including one whose test binary has no debug info (`strip = true`, or with the optional setup also `ReleaseSmall`) |
| `unwritten_capture` | lost | Under `zig-cov test`, a test process could not write its `.zcov` (a full disk, a file size limit); it leaves an empty `coverage-<pid>.lost` file instead |
| `stray_capture` | lost | A test process wrote its `.zcov` into the project directory, as happens with the optional setup when a run step calls `clearEnvironment()`. Under the wrapper, zig-cov puts its variables back into the environment of a run step that uses a test binary |
| `unreadable_line_table` | lost | A line table in a test binary cannot be read, so its lines are missing |
| `foreign_target` | lost | A test is built for another target and was not measured. Under the wrapper this covers every test compile that any top-level step reaches, run or not; with the optional setup, those reached from `test` and from steps named after `--` |
| `no_coverage` | lost | There is nothing to report |
| `unchecked_source` | unchecked | A source file cannot be read or does not parse, so lines that need a check of it are [left out as not settled](#limitations) |
| `targets_unchecked` | unchecked | zig-cov could not look for tests built for another target: it ran `build.zig` directly and could not list them (see [Setup](#setup)) |
| `strays_unchecked` | unchecked | The project directory cannot be listed |
| `completeness_unknown` | unchecked | `report` cannot know that it was given every capture. This one does not fail `--fail-under` |

#### Status file

`--status-file=<path>`, with any format, writes the list as JSON:

```json
{"version":1,"complete":false,"tests_exit_code":0,"gaps":[{"kind":"foreign_target","class":"lost","detail":"test (x86_64-windows-gnu)"}]}
```

`complete` is true only when `gaps` is empty and the tests exited 0.
`tests_exit_code` is null for `report`. The path must not exist yet, so that an
earlier run's file cannot pass for this one's. The file is written last, under
another name and then renamed. zig-cov does not write it when it fails before
`zig build` has run or while writing the report, so a caller must treat a
missing file as a failed run. `version` changes if a field changes meaning; new
kinds can appear without that.

#### What is not detected

A run can be missing code and still be called complete:

- zig-cov does not track each test compile. One that never runs (its run step
  is missing or skipped, or the build does not depend on it), one with the
  optional setup that the setup does not instrument, or a test process killed
  before it could write (a timeout the run does not report as a failure)
  leaves no entry.
- With the optional setup, a test for another target in a step reached only
  by some other route than `test` and the arguments after `--` is not listed.
- A single stripped module inside an otherwise debuggable test binary is left
  out without a warning.
- A capture written to a directory other than zig-cov's or the project's is not
  seen. A failed write goes unnoticed if not even the empty file can be created
  (no free inodes, say), or if the process does not have `ZIG_COV_DIR`.
- `report` sees only the files you give it.

Some lines that did not run can also be reported as run
([#70](https://github.com/ericsssan/zcov/issues/70), and
[Limitations](#limitations)).

### Generate a report from existing .zcov files

```sh
zig-cov report coverage-1234.zcov
zig-cov report --format=lcov *.zcov
```

`report` says that it cannot tell whether these files are all of a run's
coverage. `--fail-under` still judges them, and can pass on part of a run; use
`zig-cov test` to gate a build.

A `.zcov` file does not say which build it is from, beyond the path of its test
binary. So that captures of an earlier build are not merged with current ones,
`report` leaves a file out, with a warning, when:

- its test binary is newer than the file (it was rebuilt at the same path);
- its test binary has another number of blocks than the file;
- a source the binary was built from, under `--project` or in the report, is
  newer than the binary, or is gone.

Test binaries of one build are merged as before, whatever sources they share. A
file left out fails `--fail-under` (above 0), and with none left there is no
report (exit 125). Not every earlier build is told apart: a capture from a build
that differs only in options, `build.zig` or dependencies is still merged. Delete
old `.zcov` files before collecting new ones. Sources in a Zig cache, such as
generated files, are not checked.

The last two are judged by modification time, so they can be wrong both ways:

- A source that was only touched, or checked out again after the build (binaries
  restored from a cache or an artifact), leaves its captures out. So does a file
  that a build writes into the source tree again, as `addUpdateSourceFiles`
  does. Delete the old `.zcov` files, clear `.zig-cache` and run the tests again:
  a cached test run writes no new ones. Files copied without their times can
  trip the first check the same way.
- An edit is missed if the file kept an older time, or if no code of the binary
  comes from the edited file (one holding only constants, say).

### Options

| Flag | Default | Description |
|------|---------|-------------|
| `--format=summary\|lcov\|html\|html-pages\|json\|cobertura\|github` | `summary` | Output format |
| `--output=<path>` | Varies by format | Output file (HTML defaults to `coverage.html`, others to stdout) or a new directory for `html-pages` (defaults to `coverage`) |
| `--fail-under=<pct>` | `0` | Exit 1 if line coverage is below this percentage, or, above 0, if the run is [not known to be complete](#incomplete-runs) (every format) |
| `--color=on\|off\|auto` | `auto` | Terminal colour in summary output |
| `--project=<dir>` | `.` | Directory containing `build.zig` |
| `--include=<substr>` | — | Only report files matching (repeatable; overrides the default filter below) |
| `--exclude=<substr>` | — | Drop files matching (repeatable) |
| `--exclude-tests` | off | Leave lines inside `test` blocks out (see below) |
| `--status-file=<path>` | none | Write what the run is missing as JSON ([Status file](#status-file)) |
| `--max-annotations=<n>` | `10` | Cap for `--format=github` (`0` = no cap) |

By default only files under `--project` are reported — the Zig standard library
and other out-of-tree files are hidden — and fetched dependencies are left out,
in every format and in `--fail-under`:

- Zig fetches `.url` dependencies, `file://` URLs included, into `zig-pkg/`
  beside your `build.zig`. That directory is left out. A directory named
  `zig-pkg` anywhere deeper is yours and is reported.
- A `.path` dependency is used where it is, so it is reported if it is under
  `--project` and outside that `zig-pkg/`. Use `--exclude` to leave it out.
- If you move the package directory inside the project (`--pkg-dir`,
  `--system` or `ZIG_LOCAL_PKG_DIR`), leave it out with `--exclude`.

Any `--include` replaces both rules, so it has to name your own files too:
`--include=src/ --include=zig-pkg/` adds the dependencies' files, and also any
other path containing those substrings. To report everything, the std library
included, pass `--include=.zig`.

A source generated into a cache inside the project is reported by where it is,
such as `.zig-cache/o/<hash>/gen.zig`. The debug info gives it a path in the
directory of the test's root module, such as `src/.zig-cache/o/<hash>/gen.zig`.
So `--include=src/` keeps it.
If several test roots use the file, `--include` and `--exclude` each match its
path under any of them, as well as where it is. The file is kept or left out as a
whole, and a kept file counts the lines that any of them ran. A match by
`--exclude` on any of the paths leaves the file out.

zig-cov takes the cache that the test binary is in. When the binary was run from
elsewhere, such as `zig-out/bin`, or the cache is a link to a directory of
another name, it takes the cache in the build root that the debug info names.
The debug info names it when the binary has code from a source in the directory
of the root module, or below it. If it does not, the path stays as the debug info has it, and
the file [cannot be read](#limitations).

`--exclude-tests` leaves out every line of a `test` declaration, from the `test`
keyword to its closing brace, in every format and in `--fail-under`. Functions
and blocks located there are left out too. It works by line, so code on the same
line as the `test` keyword or the closing brace is left out with the test. Only
`.zig` files are filtered. A `test` with no closing brace gets a warning, and the
filter keeps the lines from that test keyword to the end of the file. Code that
a test calls but that is declared outside a `test` block, such as a top-level
helper, is still counted. Use `--exclude` for whole files of test code. The
sources are read when the report is made, so they must be present and unchanged
since the tests were built. A source modified after the test binary was built
gets a warning, since moved `test` blocks would leave out the wrong lines.

## Block coverage

Alongside the line figures, `zig-cov` reports:

```
Blocks (counters)                       62.5% (5/8)
```

This counts instrumented block addresses per test binary and shows how many
recorded a hit. Repeated captures of the same binary combine hits for each
address. When two binaries each compile a copy of the same source function,
each copy contributes its own blocks. Counting those shared blocks once across
binaries remains open in [#70](https://github.com/ericsssan/zcov/issues/70).

Blocks are attributed to files by their own address, so the same
`--include`/`--exclude` filtering applies. The counters have a few limitations:

- The counters are 8 bits wide and wrap at 256, so a block that ran a multiple
  of 256 times reads as not executed.
- Zig puts no counter on switch prongs, safety checks or panic paths, so an
  untested prong does not lower this figure.
- A few blocks are filed under a std file (Zig's debug info for inline calls)
  and are filtered out with it.

It answers a stricter question than line coverage, closer to branch coverage: an
error path that never runs is an unexecuted block even when every *line* of the
function ran. Zig emits a branch after every `try`, so this figure reads low for
ordinary code — a function whose every line executes but which never fails
reports 2/9 blocks. That is not a bug; those branches genuinely never ran. Use
line coverage to ask "did I execute this code", and block coverage to ask "did I
exercise its paths".

`--fail-under` uses line coverage. A positive threshold also requires the
run to satisfy the [completeness rules](#incomplete-runs).

## JSON format

`--format=json` emits a stable document. Files are sorted by path and lines by
number, so output is deterministic and diffable. A line with `"hits": 0` is a
miss; lines with no generated code are absent.

```json
{
  "version": 5,
  "tool": "zig-cov",
  "summary": {
    "lines_found": 3, "lines_hit": 2, "line_percent": 66.67,
    "lines_unsettled": 0,
    "functions_found": 2, "functions_hit": 1, "function_percent": 50.00,
    "blocks_found": 3, "blocks_hit": 2, "block_percent": 66.67
  },
  "files": [
    {
      "path": "clap/parsers.zig",
      "lines_found": 3, "lines_hit": 2, "line_percent": 66.67,
      "lines": [ {"line": 12, "hits": 3}, {"line": 13, "hits": 0}, {"line": 15, "hits": 3} ],
      "functions": [
        {"name": "parseInt", "line": 12, "hits": 3},
        {"name": "parseFloat", "line": 13, "hits": 0},
        {"name": "skipSpace", "line": 15, "hits": null}
      ]
    }
  ]
}
```

`version` is the schema version, bumped on any incompatible change. `path` is
relative to the project directory, as in LCOV `SF:` and Cobertura `filename`;
a file outside it keeps its absolute path. The project directory is `--project`
(default: the current directory) resolved to a real absolute path. Matching is
by plain prefix, so a file reached through a symlink or a `..` path that does not
resolve under that prefix also stays absolute. (Version 4 made paths relative;
version 3 printed them absolute.) The summary table uses the same relative
paths, and shortens a long one in the middle so the file name stays visible.
Function entries with `"hits": null` are unmeasured (schema version 5).
The function totals omit them, and `function_percent` is `null` when no
function could be measured. `lines_unsettled` counts lines left out of
`lines_found` because the counters could not settle whether they ran.

## Function coverage

In supported Debug test binaries, zig-cov matches a concrete DWARF function
range and its linked symbol to an entry counter. Coverage uses the observed
8-bit entry count, which wraps at 256. When reports combine runs of the same
function, they keep the largest observed count. Linkage names distinguish
functions with the same source name and separately emitted generic instances,
less the compiler's numbers (`__func_123`); a repeated name gets `#2`.

Generic instances, and methods of generic types, cannot be matched across test
binaries: each binary numbers them differently, and the debug information does
not record their comptime arguments. For the instances of one declaration, a
report counts as many hit as the one binary that hit the most, and every miss
of every binary. So for these the function figure errs low: an instance run by one test binary and only compiled into another is listed as
both hit and missed, and instances hit by different binaries can be counted once.

Some different functions get the same name with no number, such as a method of
a helper type declared inside a generic type function, or of a type declared in
a loop. zig-cov finds these in the source: a function in a local type that
refers to a local name of a generic function, or of a loop or `inline` switch
prong around it, or to a parameter, capture or `var` of any other function
around it, or a constant computed from one. They are counted like generic
instances, and so is every function of a source file that cannot be read or
parsed when the report is made.

Functions without an identifiable entry counter and inline instances are
unmeasured. Inline instances are listed at their DWARF call sites. LCOV
includes only measured function records. HTML lists uncovered and unmeasured
functions with their source locations. `--fail-under` uses line coverage.

## Cobertura XML

`--format=cobertura` emits a `coverage-04.dtd` document for Jenkins, GitLab CI
and Codecov. Files are grouped into `<package>` elements by directory, and
`filename` attributes are made **relative to the project directory** (emitted as
`<source>`) because CI platforms resolve coverage against the repository root.

```xml
<coverage line-rate="0.3675" lines-covered="301" lines-valid="819" ...>
  <sources><source>/path/to/project</source></sources>
  <packages>
    <package name="clap" line-rate="0.3652" ...>
      <classes>
        <class name="parsers" filename="clap/parsers.zig" line-rate="0.2807" ...>
          <methods/>
          <lines><line number="12" hits="3"/></lines>
        </class>
      </classes>
    </package>
  </packages>
</coverage>
```

zig-cov has no branch data, so `branch-rate` and the branch counters are
reported as zero rather than fabricated.

## GitHub Actions annotations

`--format=github` writes workflow commands to stdout, which the runner turns
into inline annotations on the pull request diff:

```yaml
- name: Coverage
  run: zig-cov test --format=github --fail-under=80
```

```
::warning file=src/parser.zig,line=164,endLine=170::6 lines not covered
::notice::Coverage 36.8% (301/819 lines); 152 more uncovered regions not annotated (limit 10)
```

- Runs of uncovered lines are merged into one ranged annotation instead of one
  per line. Covered lines split a run, as do test blocks excluded by
  `--exclude-tests`. Comments and blank lines can fall within a run. The
  message counts the uncovered lines in the range.
- Output is capped at `--max-annotations` (default 10) because GitHub only
  surfaces a limited number per step. Anything dropped is reported in the
  summary rather than silently discarded; pass `--max-annotations=0` for all.
- With `--fail-under`, falling short emits an `::error::` annotation and exits 1.

## GitHub Action

The repository is also an action that downloads zig-cov, runs `zig-cov test`,
writes the line coverage per file to the job summary and, on pull requests,
annotates missed lines:

```yaml
on:
  push:
    branches: [main]
  pull_request:

permissions:
  contents: read

jobs:
  coverage:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - uses: mlugg/setup-zig@v2
        with:
          version: 0.17.1
      - uses: ericsssan/zcov@<commit> # a full commit SHA from main
        with:
          fail-under: 80
```

At the v0.4.1 tag the action still runs zig-cov v0.4.0, so pin the full SHA of
a commit on `main` whose [`action/run.sh`](action/run.sh) names v0.4.1.

Do not use it under `pull_request_target` with the pull request head checked
out: the action builds and runs that code, which then has the base repository's
token and secrets within reach.

It needs Zig on `PATH`, 0.17.1 or 0.18.0-dev.1708+99ab0934a, and `jq` (present
on GitHub-hosted runners), and no write token. It runs on Linux x86_64 and
aarch64. On macOS runners it uses the cross-compiled macOS archives, which are
**untested**: neither they nor the action are run on macOS in CI.

| Input | Default | Description |
|-------|---------|-------------|
| `working-directory` | `.` | Directory containing `build.zig` |
| `fail-under` | none | Fail if line coverage is below this percentage |
| `include` | none | As `--include`, one per line. Without it, `zig-pkg/` in `working-directory` is left out |
| `exclude` | none | As `--exclude`, one per line |
| `exclude-tests` | `false` | As `--exclude-tests` |
| `format` | none | Also write a report: `lcov`, `cobertura`, `json`, `html` or `html-pages` |
| `output` | `coverage.lcov`, `.xml`, `.json`, `.html` or `coverage/` | Report path, relative to `working-directory` |
| `build-args` | none | Extra arguments for `zig build`, one per line |
| `annotate` | `auto` | `auto` annotates on pull request events; `true` or `false` |
| `max-annotations` | `10` | Cap on annotations (`0` = no cap) |

Outputs: `line-percent` (rounded down, but at least 0.1 when any line ran), `lines-hit`, `lines-found` and
`report`, the report file's path. None is set if the tests did not all build and
pass; the job summary then says the run was partial and gives no figures.

`complete` is `false` when zig-cov does not know the run to be complete (see
[Incomplete runs](#incomplete-runs)). It is set only when the pinned release
writes a status file, which v0.4.1 does not, so for now it is empty.

The job summary lists up to 100 files, those with the most missed lines first.
GitHub shows at most 10 warning annotations per step, whatever
`max-annotations` says. A file at the `output` path is deleted before the run;
`html-pages` needs a directory that does not exist yet.

The tests run once for the summary, the annotations and `fail-under`. A
`format` other than `json` runs them a second time, so that report comes from a
separate run and can differ if your tests are not deterministic.

The step fails if the tests fail, coverage is below `fail-under`, no line was
measured, zig-cov says a capture was lost, or the download
does not match the checksum committed in
[`action/SHA256SUMS`](action/SHA256SUMS). Tests built for a target other than
the runner's are not measured: that fails the step if `fail-under` is set, and
is a warning otherwise. The step treats zig-cov saying that it could not check
for them the same way. With the manual setup on Zig 0.18, that happens for a
build.zig that calls `b.lazyImport`, so such a project cannot use `fail-under`;
without it the step still reports a percentage, with a warning.
The pinned release, v0.4.1, has no status file, so the step relies on its
messages, and v0.4.1 does not always say when it could not check: for example
when it runs `build.zig` directly because it cannot write to the project
directory. With the manual `coverage-rt` setup, v0.4.1 can also omit a
fuzz-enabled test built for another target without warning, so the Action can
pass `fail-under` based on the tests it measured. The new CLI lists these
tests, records a `foreign_target` gap in the status file, and exits 1 when
`--fail-under` is above 0. The Action will pick up this behavior when its
release pin advances.

With a release that writes a status file, the step also requires the file
after each run, and fails when it is missing or unreadable or lists lost
coverage other than tests for another target, and, with `fail-under`, when the
run is not complete.
That is not every way coverage can go wrong (see
[What is not detected](#what-is-not-detected)).

The pinned release, v0.4.1, counts fetched dependencies, so the action passes
it an `--exclude` for `zig-pkg/` when `include` is empty.

The action downloads the zig-cov release named in
[`action/run.sh`](action/run.sh) at the commit you pin; it does not build that
commit's sources.

## Uploading to Codecov

zig-cov writes the tracefile; the official uploader ships it. Coverage services
match files by path **relative to the repository root**, which is what zig-cov
emits (`SF:src/main.zig`, not an absolute build path), so files line up without
any `fixes`/path-mapping configuration.

```yaml
- name: Coverage
  run: zig-cov test --format=lcov --output=coverage.lcov

- uses: codecov/codecov-action@v5
  with:
    files: coverage.lcov
    token: ${{ secrets.CODECOV_TOKEN }}
```

The same tracefile works with Coveralls and anything else that reads LCOV;
`--format=cobertura` is also accepted by Codecov if you prefer XML. Run
`zig-cov` from the repository root (or pass `--project=<dir>`) so the paths are
relative to the root the service expects.

## .zcov file format

`.zcov` is a simple binary format written by the runtime on process exit:

```
Magic:      [4]u8  = "ZCOV"
Version:    u32    = 3  (little-endian throughout)
Slide:      i64    = ASLR slide (subtract from PCs to get virtual addresses)
NumPCs:     u32    = number of instrumented blocks
BinPathLen: u16    = byte length of binary path
BinPath:    [BinPathLen]u8
PCs:        [NumPCs]u64 = address of every instrumented block
Counts:     [NumPCs]u8  = execution count per block, modulo 256 (the
                          counters wrap: 256 runs read as 0)
Known:      u32    = 1 when the calls that had not returned are known
NumStops:   u32
Stops:      [NumStops]u64 = addresses where those calls would have gone on
```

`report` also reads version 2, which ends after `Counts`. It does not say which
calls returned, so lines that only follow a call are left out, with a warning.

Multiple `.zcov` files (one per test binary invocation) are merged by the CLI before generating the report.

The runtime writes the file at normal exit, and also when the process receives
SIGABRT (a panic or crash) or SIGTERM, so a crashed test keeps its coverage. A
process killed with SIGKILL, which is what `zig build --test-timeout` uses,
writes nothing.

If a file already exists at the final path, the runtime prints an error and
leaves it alone. When two fatal signals overlap, only the first writes and
the second waits up to 5 s for that write to finish. If a SIGTERM or SIGABRT
arrives on one thread while another thread's write is blocked (for example
on a hung NFS mount), the process can take up to 5 s to die and lose that
run's `.zcov`.

Each writer opens a unique temporary file with `O_EXCL`
(`coverage-<pid>.zcov.<unique>.tmp`). Once complete, it publishes
`coverage-<pid>.zcov` with a hard link or an atomic rename that refuses to
replace the destination. If the filesystem supports neither operation, the
runtime reports a write error and removes its temporary file. A partial file
is never visible under the final name. If two writers share a PID and output
directory, the first to publish wins. Leftover `*.zcov.*.tmp`
files from writers that were killed mid-write are harmless (zig-cov reads only
`*.zcov` and never reuses them) and can be removed at any time
(`rm coverage-*.zcov.*.tmp`).

Before the link, every instrumented process fsyncs its `.zcov`, so a
write-back error (EIO, ENOSPC, EDQUOT, often reported only at fsync on NFS)
loses that process's coverage instead of publishing a truncated file. That
costs one fsync per process exit, which on a slow or network filesystem and a
suite that starts many processes can add noticeable time. Set
`ZCOV_NO_FSYNC=1` to skip it; the file is then closed before the link and a
close error fails the write instead. If fsync reports EINVAL,
ENOTSUP/EOPNOTSUPP or EROFS (fsync not supported on that filesystem), the
runtime does the same and carries on. `ZCOV_NO_FSYNC` is read once at
startup, like the other `ZIG_COV_*` variables.

## Performance

Measured on Apple Silicon (M-series, `ReleaseSafe`):

| Metric | Result | Target |
|--------|--------|--------|
| `recordHit` (100 K calls) | 20 ns/call | — |
| LCOV write (10 K files) | < 1 ms | ≤ 5 000 ms |
| summary write (10 K files) | 3 ms | ≤ 1 000 ms |

Run the benchmarks yourself:

```sh
zig build bench
```

## Limitations

- **Requires the LLVM backend.** Coverage instrumentation is only emitted by the LLVM backend. Zig increasingly defaults to the self-hosted backend (already the case for Debug on x86_64), which silently produces no instrumentation, so zig-cov forces LLVM with `use_llvm = true` on every test step it instruments (and the optional snippet does the same). This also means `Debug` or `ReleaseSafe` only — `ReleaseFast`/`ReleaseSmall` are not supported. Coverage is inherently a debug-time activity, so this is not expected to be a practical constraint. Tracked upstream: [#23242](https://github.com/ziglang/zig/issues/23242).
- **32-bit Linux is tested under emulation only.** 32-bit Linux (x86, arm) is cross-compiled in CI and its runtime tests (including the fstatat64 fallback) run under qemu-user, which translates syscalls to a 64-bit host kernel, so the struct stat64 layout is checked against qemu's emulation of the 32-bit ABI, not against a 32-bit kernel.
- **Line-level accuracy.** The fast mode reports line coverage, not branch/expression coverage. A line is marked hit if any control-flow edge on that line executed.
- **Calls that do not return.** A line after a call is only known to have run if the call returned. A panic, `exit` in a helper or a signal leaves functions half way, so when the process ends, the runtime reads the stack of the thread that ends it, and lines after an unfinished call are not reported as run. A word left on the stack by an earlier call can look like an unfinished one, which leaves out more lines.

  Only that one stack is read, so in some processes the calls are not known, for example:

  - another thread is still alive as the process ends, such as a thread pool that is never shut down;
  - the process ends on a stack outside the main thread's, such as another thread's, a signal stack or a coroutine's own stack;
  - it is a child made by `fork()` while there were other threads. A `fork` or `clone` system call made directly is not noticed, and such a child is taken to be complete;
  - it runs under emulation, such as qemu or an x86-64 container on an Arm machine: the emulator has threads of its own, so no capture knows.

  Then every line that only follows a call is left out as not settled, and `zig-cov` warns. For such a run of zig-cov's own tests or zbc's, that would be 27 to 42% of the run lines. To tell a thread that has just ended from one that stays, the runtime waits up to 10 ms as a process ends, and 1 ms at each `fork()`. A child forked before a thread that has ended is gone, which under heavy load can take longer than that, does not know its calls.

  Where the calls are known, the line that crashed can itself be left out. In a loop that ends the process on a later turn, lines after that call are left out although they ran in the earlier turns.

  `longjmp` and `pthread_exit` also leave calls unfinished, and leave no trace of them. Lines after such a call can still be reported as run.
- **Line coverage is inferred.** Coverage points are chosen by the Zig compiler, and it places them where *fuzzing* benefits rather than at every branch — `Sema.zig` marks error-handling branches as points of interest and explicitly declines others ("code coverage is not valuable on either branch", "not wanted for panic branches"). Most code therefore has no counter of its own, and whether it ran has to be worked out.

  zig-cov does that from the program's control flow. It decodes each instrumented function's machine code into basic blocks (AArch64, and the x86-64 instructions LLVM emits) and propagates what the counters prove: code that every path to a block that ran passes through, or that every path from it reaches, ran too; code reachable only through a block that never ran did not; a panic or trap path is presumed not taken, unless a call had stopped in it. Each line then takes the status of the code it starts in. This is what makes the lines after a successful `try` read as covered: Zig lays the `try`'s error stub, which has a counter, in front of the success path, which has none, so going by address order alone reports them missed.

  When a function is inlined, the calling line can be left without any code of its own that runs, as `defer list.deinit(gpa);` is in a `ReleaseSafe` build. zig-cov also counts a line as run when the debug info says it made an inlined call and a call inside the inlined code ran. Only a call counts, because the optimiser readily moves a comparison or a load out of a branch that was not taken, and does so far less with a call. Inlined code that makes no call, or reaches none, leaves the line as it was. This can add lines that reports used to leave out, which raises the percentage.

  The compiler's table also names the block each counter belongs to, but in an optimised build the increment need not be there: the optimiser can merge the increments of several paths into one that picks its counter at run time, or the table can name other code than the code that increments the counter, such as the success path for the error exits. zig-cov therefore reads the counters a second time, from each increment. A line it would have called missed is left out as not settled when that reading finds that it ran. It is not reported as run, because the second reading is not proof: the code does not always tell which counter an increment adds to. So some lines that ran are not settled in an optimised build. The other way round, code that ran by the table alone does not show that its line ran: another path can have added to the counter.

  Where the counters cannot settle a line, zig-cov leaves it out of the report rather than guess:

  - In optimised builds, lines that only one of the two readings finds to have run.
  - Switch prongs. Zig gives them no counters, so with several prongs nothing says which ran.
  - Code after a `try` whose error path ran: the counters show the error path was taken, not whether the success path also was on some other call.
  - Lines that start with the closing brace of a body that never ran, such as `} else return x;`, when the counters do not show whether what follows the brace ran.
  - Lines of a body, such as a `switch` prong, whose only counters are in the right side of an `and` or `or` in its first statement, when that side was never evaluated.
  - Lines of a `switch` prong, of the right side of `and`, `or`, `orelse` or `catch`, and of an `if`, `while` or `for` body without braces, when some of the code carrying the line's number is not shown to have run. The compiler can give the code after the `switch`, operand or branch those numbers too. A line that did run can be left out this way. A line that also holds the condition or the left side is not affected.
  - The last line of a body with braces, the line of its first `defer`, and the `else` value of a loop or `if`, such as `} else x;`, when some of the code carrying the line's number is not shown to have run. The code after the body carries that number too. In short branches the last line can therefore be left out although it ran, and it then counts neither as run nor as missed. In optimised builds the whole body of a loop can be left out as well, although it ran.
  - Lines of an `if` or `else` body, when none of the code of the line that ran is code that only that body leads to. Optimised builds move code out of a body, so a line can have code that ran when the body did not. This applies to optimised builds, and to Debug builds for an AArch64 CPU without atomic add instructions. Some lines that did run are left out: about 1% of the run lines of zig-cov's own tests in `ReleaseSafe`. Code made mostly of short branches can lose far more: about a third in generated test programs. It is also more with a condition that is known at compile time or is more than plain `and` and `or`, such as one with `try`, `catch`, `orelse`, `switch` or `!(a or b)`. A few lines that did not run move from missed to not settled. A body on the same line as its condition is not checked.
  - Lines of a source that does not parse, where the last two points depend on it: one edited since the tests, or one that only another Zig version accepts, such as `a and b or c` with zig-cov built with 0.18. Any line can then be such a line, so where `if` bodies are judged (see above), no line of the file is reported as run. Missed lines are still reported. zig-cov names each such file in a warning and records it as `unchecked_source`, so a `--fail-under` above 0 [fails](#incomplete-runs).
  - Lines of a source that cannot be read, because it is gone, zig-cov has no permission, it is larger than 64 MB or it is not a regular file. In Debug and optimised builds no line of it is reported as run, except that in Debug builds a line counts as run when the debug info says it made an inlined call and a call inside the inlined code ran (see above). Missed lines are still reported, and so is which functions ran, as their counters show that. If that leaves out a line, or such a call is reported, zig-cov names the file and the reason in a warning and records it as `unchecked_source`. With `--exclude-tests` there is no report instead, as zig-cov cannot tell which lines are in tests. A source outside a Zig cache that changed or is gone since the test binary was built leaves its [captures out](#generate-a-report-from-existing-zcov-files) of `report`. To count its lines again, make the file readable and run `report` again; for a generated file that was deleted from a cache, delete that cache and the old `.zcov` files, and run the tests again. Where neither is possible, such as a file over 64 MB, `--exclude=<path>` leaves the file out of the report, and it is no longer a gap.

  Such lines count in neither the hit nor the total figure. The summary says how many there are (`Not settled  N lines`), as does `lines_unsettled` in the JSON output. Only the summary and JSON output report that count. `--fail-under` judges only the other lines, so a high percentage can pass while many lines are not settled. With several test binaries, a line that one of them cannot settle is left out unless another shows that it ran, even if the others report no hit. This can raise the percentage.

  Known errors that remain:

  - Counters are 8 bits and wrap, so a body that ran a multiple of 256 times reads as missed (see Block coverage).
  - In optimised builds, line figures are approximate. A line the optimiser removed, merged or moved can read as missed although it ran, or as run although it did not. `zig-cov test` prints a note when a module of a test is built that way, but not when it cannot use its wrapper: a `build.zig` that calls `b.lazyImport`, or a project directory it cannot write to.
  - In `ReleaseSafe`, `ReleaseFast` and `ReleaseSmall`, a line that never ran can read as run when it shares code with a path that did, such as one error return. This has been seen for `break :blk` in a `catch` or `switch` value prong, a plain `try`, and `return e` in a `catch` prong.
  - Zig's debug info for inline calls sometimes files a line under the wrong source file. Rows that point past the end of a file are dropped; the rest cannot be detected.
  - Functions that are never referenced are not compiled, so their files or lines are absent rather than 0%.
  - A function zig-cov cannot decode (an architecture other than AArch64 or x86-64, or an instruction its decoder does not know) falls back to address order, where a line is hit if the last counter before it ran. That method has the old errors: lines after a successful `try` read as missed, and lines after code that left early can read as hit.

  `test/accuracy` has 571 lines labelled as run or never run. The integration test fails if one is reported as the opposite of its label. Some labels also allow the line to be left out as not settled; in optimised builds any line may be. `shared.zig` is checked in Debug only. `scripts/test-generated-lines.py` does this for generated programs, with labels that come from running them. Three of the programs are measured in Debug, where it fails if a line that ran is reported missed, and three in `ReleaseSafe`, where the number of those may not exceed the one recorded in the script. In both it fails if the number of never-run lines reported run differs from the recorded one.
- **Function coverage is supported for Debug test builds.** Optimized function
  coverage has not been validated. A function with neither emitted debug
  information nor a recorded inline site is absent from function reports.
- **C and C++ sources are not measured.** With `fuzz` on, C code fails to link (`undefined symbol: __sanitizer_cov_trace_const_cmp4`). Supplying those callbacks does not help: clang gives C code counters but no table of the addresses they belong to, and Zig's fuzzer runtime stops the test at start ("pc counters length and pcs length do not match"). zig-cov therefore moves the C sources of each module in a test to a module of their own, with the same C settings and `fuzz = false`, which the original module imports. The test builds and runs, and all of its Zig code is measured; only the C code is not. With the optional setup you do this yourself: put C sources in a module of their own with `fuzz = false` and import it. Setting `fuzz = false` on a module that also has Zig code is not enough: the modules it imports inherit it and drop out of the report.
- **No Windows support yet.** Three concrete gaps need fixing before Windows works:
  1. `std.debug.Info.load` only handles `.elf` and `.macho` — `.coff` (Windows PE) hits an `UnsupportedDebugInfo` error at runtime (`src/dwarf/resolver.zig`)
  2. The per-run temp directory is created with POSIX permissions (0700) under `$TMPDIR` or `/tmp` (`src/build_orchestrator.zig:585`)
  3. Finding the Zig executable uses `which zig` — Windows uses `where` instead (`src/build_orchestrator.zig:613`)

  Planned for v1.0.
- **Lazy compilation.** Zig only compiles functions that are referenced. Unreferenced functions produce no object code and are invisible to all coverage tools, not just zig-cov.

## Project structure

```
src/
├── main.zig                  CLI entry point
├── build_orchestrator.zig    Invokes zig build test with coverage flags
├── coverage.zig              Unified coverage data model
├── gaps.zig                  What a run is missing, and the status file
├── cfg/
│   ├── binary.zig            Finds each function's machine code (ELF + Mach-O)
│   ├── aarch64.zig           AArch64 branch decoder
│   ├── x86_64.zig            x86-64 instruction-length and branch decoder
│   ├── counters.zig          Which counter each increment adds to
│   └── flow.zig              Basic blocks, and which of them ran
├── dwarf/
│   ├── resolver.zig          PC → file:line resolver, line attribution and
│   │                         coverable-line enumeration (ELF + Mach-O)
│   └── std/                  DWARF reader for 0.17, from Zig's std (MIT)
├── report/
│   ├── paths.zig             Repo-relative path helper (shared)
│   ├── lcov.zig              LCOV tracefile writer
│   ├── summary.zig           Terminal table writer
│   ├── html.zig              HTML report (source view + highlighting)
│   ├── json.zig              JSON writer
│   ├── cobertura.zig         Cobertura XML writer
│   └── github.zig            GitHub Actions annotations
├── runtime/
│   ├── sancov.zig            reads the counter + PC-table sections at exit
│   └── zcov_format.zig       .zcov binary format read/write
└── bench.zig                 Synthetic performance benchmarks
```

## Roadmap

- [x] HTML report with Zig syntax highlighting
- [ ] Windows support (PE/COFF)
- [ ] Branch/expression coverage via LLVM profraw (`--precise` mode)
- [x] JSON output
- [x] Cobertura XML output
- [x] GitHub Actions annotations
- [x] Codecov upload integration
- [ ] Comptime/unreachable line detection

## Contributing

```sh
zig build test   # run unit tests
zig build bench  # run performance benchmarks
```

See [Installation](#installation) for the supported Zig versions. On 0.17 the
DWARF reader is `src/dwarf/std`, copied from the standard library of
`0.18.0-dev.1708+99ab0934a`, because 0.17's does not record inline call sites
or each unit's functions.
