# Changelog

All notable changes to this project are documented here. Versions follow [Semantic Versioning](https://semver.org/) (0.x: minor versions may break).

## [Unreleased]

**Coverage percentages can change for optimised builds, for projects with fetched dependencies, and for GitHub Action users, and `--fail-under` can change its result.**

**Some runs that pass `--fail-under` today will fail.** `zig-cov test` with `--fail-under` above 0 now exits 1, whatever the percentage, when:

- a test compile is built for a target other than this machine's. These were listed but did not fail. Without the optional setup this covers every test compile that any top-level step reaches, including steps `zig build test` does not run;
- zig-cov runs `build.zig` directly and cannot list such tests: a project directory it cannot write to (or a `build.zig` over 16 MiB), a `build.zig` that calls `b.lazyImport` (on Zig 0.17 with `"coverage-rt"` in the file, the listing still works), with the optional setup, arguments after `--` that name a build file (`-- --build-file X`), or a listing that fails. This is so even if the project has no test for another target;
- the project directory cannot be listed, or a line table in a test binary cannot be read.

These apply to the CLI. The GitHub Action runs v0.4.1, so they reach it when it pins a later release.

### Added

- `--status-file=<path>`, for every format: JSON saying whether the run was complete, what it is missing or could not check, and the tests' exit code. See the README for what it does not detect.
- The GitHub Action checks the status file after each run and has a `complete` output, once it pins a release that writes the file. With v0.4.1 it behaves as before. The change that moves the pin also removes the matching of messages.

### Fixed

- Lines that ran could read as missed, in Debug builds too. v0.3.0, v0.4.0 and v0.4.1 have both errors fixed here. The first hit a line that starts with a closing brace and goes on, such as `} else if (x) {` or `} else return y;`, when the body before the brace never ran. The second hit all the lines of a body with no counter of its own, such as a switch prong, whose first statement holds an `and` or `or` whose right side was never evaluated. In your report such brace lines that ran now read as run, or are left out as not settled where the counters do not show it. The lines of such a body are left out as not settled. Some of these lines that did not run also move from missed to not settled. Percentages can rise. In optimised builds lines that ran can still read as missed, and in rare cases a line that never ran, such as `} else return error.X;`, now reads as run. ([#70](https://github.com/ericsssan/zcov/issues/70))
- In Debug builds, a prong of a labeled `switch` with `continue` could read as run, all its lines, when it never ran, and the prong named by the `continue` could read as missed when it ran. Jump table targets are now read from the binary. Such prongs are left not settled unless the counters show otherwise. ([#70](https://github.com/ericsssan/zcov/issues/70))
- In optimised builds, lines that ran could read as missed when the compiler's table placed the counters of several error exits on the success path. Where counters are incremented outside the code the table names, they are now also read from the increments, and a missed line which that finds to have run is left out as not settled. ([#70](https://github.com/ericsssan/zcov/issues/70))
- The manual `coverage-rt` setup lists foreign-target tests even when they enable fuzz counters. They make `--status-file` report a `foreign_target` gap and fail a positive `--fail-under` threshold. ([#70](https://github.com/ericsssan/zcov/issues/70))
- Reports validate capture inputs and explain why a capture could not be loaded. The status file records it as `unreadable_capture`, and a positive `--fail-under` fails even when the remaining coverage meets the threshold.
- `report` merged captures left from an earlier build with current ones, and read an old capture against a binary rebuilt at the same path, which could report lines as run that had not. Such a file is now left out with a warning, fails `--fail-under`, and is listed in the status file as `stale_capture`. It is told apart by modification times and the binary's block count, so a source that was only touched or checked out again also leaves its captures out, and a capture from a build that differs only in options, `build.zig` or dependencies is still merged; see the README. ([#70](https://github.com/ericsssan/zcov/issues/70))
- A figure just short of complete printed as 100%, such as 99.96% as `100.0%`, and a very small one as `0.0%`. The summary, HTML, GitHub, JSON and Cobertura reports and the GitHub Action now print 100 only when everything counted was covered, and 0 only when nothing was. A `--fail-under` threshold such as 99.96 is printed as given, not as `100.0%`, and the summary and GitHub reports show `-` when there is no line to cover. Which runs pass `--fail-under` is unchanged. ([#70](https://github.com/ericsssan/zcov/issues/70))
- `report` crashed when a source file had been edited after the tests into code that does not parse, such as an unfinished `if (a) fn`. It now leaves out the captures of test binaries built from that file with the usual warning that it changed, and reports the rest. v0.4.1 is affected.
- A source file that does not parse could have lines reported as run that had not. This needs an edit that `report` cannot tell by the file's time, an edit during `zig-cov test`, or a project tested with another Zig version than zig-cov was built with. Lines that need a check of the source are now left out as not settled, in optimised builds all lines of the file that would read as run, and a warning names the file. Missed lines stay missed. The status file records the file as `unchecked_source`, and a positive `--fail-under` fails.
- A source over 8 MB was not read. Lines of it that never ran could be reported as run, and the HTML reports did not show it. The limit is now 64 MB.
- A source that could not be read, because it was gone, without permission, over the size limit or not a regular file, could have lines reported as run that had not, in Debug and optimised builds, and nothing said so. Now no line of it is reported as run, except in Debug builds a line that made an inlined call, when a call inside the inlined code ran. **Lines of it that did run are left out too**, as not settled. Missed lines stay missed. A warning names the file and the reason, the status file records it as `unchecked_source`, and a positive `--fail-under` fails. Restore the file, or leave it out with `--exclude`. A source outside a Zig cache that changed or is gone since the test binary was built still leaves the capture out of `report`.
- A report that ran out of memory could go on without what it could not work out, and report lines as run that had not. It now leaves out the capture and says so.
- A report waited forever when a named pipe was at the path of a source. Only regular files are read now.
- A source generated into a cache inside the project, as `zig build` does by default, was reported under a path that does not exist, such as `src/.zig-cache/o/<hash>/gen.zig`, and once for each directory with a test root that used it. Now it is listed once, by where it is: `.zig-cache/o/<hash>/gen.zig`. So its source is read: the HTML reports show it, and `--exclude-tests` no longer fails. For a test binary that was run from outside that cache, such as `zig-out/bin`, this needs debug info that names the build root; see the README. `--include` and `--exclude` match where it is or its path under any test root that used it, and the answer is for the whole file. This concerns `report` with captures of your own test run; `zig-cov test` uses a cache outside the project.
- With several test binaries, functions that share a name with no number, such as a method of a helper type declared inside a generic type function or inside a loop, were counted as one, so one that ran in one binary hid one that never ran in another. They are now counted like generic instances: those of one declaration count as many hit as the binary that hit the most, plus every miss of every binary. So is every function of a source file that cannot be read or parsed when the report is made. Function percentages can fall. ([#70](https://github.com/ericsssan/zcov/issues/70))
- A test for another target could go unmeasured with nothing said: with the optional setup in a step named in the arguments after `--`, in a project directory zig-cov cannot write to, or with `b.lazyImport` when the options are declared in an imported file. The first is now listed, and the others are reported as not checked.
- A line table that cannot be read is reported, where its lines were left out silently.
- `--exclude-tests` warns about a `test` with no closing brace and keeps the lines from that test keyword to the end of the file. The option filters only `.zig` files. ([#66](https://github.com/ericsssan/zcov/issues/66))
- With `--exclude-tests`, GitHub coverage annotations stop at excluded test blocks. ([#66](https://github.com/ericsssan/zcov/issues/66))
- `report` says that it cannot know whether it was given every capture.
- A `--cache-dir` after `--` replaced the cache `zig-cov test` makes for each run, so Zig could skip a test run cached there and its coverage was missing from the report. zig-cov's own now wins.
- In optimised builds such as `ReleaseSafe`, the compiler can merge the counters of several paths into one increment that picks its counter at run time, so that its table of blocks no longer points at the code each counter counts, and lines that ran could be reported missed. zig-cov now also reads from each increment which counter it adds to, and leaves a line it would have called missed out of the report, as not settled, when that finds that it ran. It does not report the line as run, because this reading is not proof. Some lines that ran are therefore not settled. No other line changes. Percentages of optimised builds can rise, so an existing `--fail-under` can change its result. Debug reports do not change. Optimised line figures stay approximate. ([#70](https://github.com/ericsssan/zcov/issues/70))
- In optimised builds such as `ReleaseSafe`, a line in the body of an `if` or `else` could be reported as run although the body never ran, because the compiler had moved its code out of the body or given its line to the path around it. Such a line now counts as run only when code that only the body leads to ran. Code of the line that ran elsewhere no longer counts, and such a line is left out as not settled. **Some lines that did run are left out too:** about 1% of the lines reported as run in zig-cov's own tests are now not settled, and far more in code made mostly of such short bodies. No line changes from run to missed. A few lines that read as missed are now not settled. Percentages of optimised builds can change, so an existing `--fail-under` can change its result. Debug reports do not change, except for AArch64 CPUs without atomic add instructions (`-Dcpu=baseline-lse`). There many such lines read as run, and are now left out the same way. ([#70](https://github.com/ericsssan/zcov/issues/70))
- The last line of a body that never ran could be reported as run, in Debug builds too, because the code after the body carries its number. This happened to `break :blk v;`, `return;`, `… orelse return;`, `… catch v;` and an inlined call at the end of a body, to the last line of `defer if (x) { … }`, and to `} else x;` after a loop left by `break v`. In optimised builds it also happened to the body of a loop that a `switch` prong leaves. In Debug builds for a CPU with atomic add instructions, each of these lines now counts as run only when its own code ran; the line of a `while` condition is not one of them. Optimised builds can still report some of these lines as run. **Some lines that did run are left out too**, as not settled: 0.3 to 0.5% of the lines reported as run in zig-cov's own tests and in zbc in Debug, about 1% in `ReleaseSafe`, and about 2 to 4% in generated programs made mostly of short branches.
- Lines after the point where a process stopped could be reported as run: after a call in which it panicked, called `exit`, such as a forked child in a death test, or was ended by a signal. The runtime now records which calls had not returned, and lines after them are no longer reported as run. **Link the new `zig-cov-rt.o`.** The capture format is now version 3; `report` still reads version 2, with a warning, and leaves the lines that only follow a call out as not settled. It does the same, with a warning, for a process that ends while another thread is alive or on a stack other than the main thread's. `longjmp` and `pthread_exit` are not covered. Percentages can fall, so an existing `--fail-under` can change its result.
- The GitHub Action no longer passes `fail-under` when zig-cov says it could not check for tests built for another target, which left any such tests unmeasured and unlisted. Without `fail-under` it now warns. With the manual setup on Zig 0.18, this happens to a build.zig that calls `b.lazyImport`, so `fail-under` now fails for such a project, whether or not it has tests for another target.

### Changed

- The GitHub Action runs zig-cov v0.4.1 instead of v0.4.0, so the changes to the figures listed under 0.4.1 now reach it. Its percentages can change on unchanged code, and `fail-under` can change its result. The step now also fails when v0.4.1 reports lost coverage, such as for a stripped test binary. It still leaves out fetched dependencies when `include` is empty. ([#61](https://github.com/ericsssan/zcov/issues/61))
- Dependencies that Zig fetches into the project's `zig-pkg/` are no longer reported by default, in any format or in `--fail-under`. Their lines could raise the total enough to pass a threshold that your own code did not meet. `.path` dependencies inside the project and outside that directory are still reported. The GitHub Action also leaves fetched ones out when its `include` input is empty. To count them, name what to report with `--include`, such as `--include=src/ --include=zig-pkg/`. ([#79](https://github.com/ericsssan/zcov/issues/79))

## [0.4.1] - 2026-12-26

**Coverage percentages can differ from v0.4.0 on unchanged code, and `--fail-under` can change its result.** Three things move the figures:

- Lines that the counters cannot settle are now left out, where they could be reported as run or missed before.
- Lines that only an inlined call shows to have run are now counted as run.
- Under the wrapper, test binaries that v0.4.0 missed are now measured: release builds such as `ReleaseSmall`, binaries used by run steps that call `clearEnvironment()`, and binaries another command runs by path. This can move the percentage either way.

`--fail-under` also now fails when coverage was lost. Details are below.

### Added

- A GitHub Action (`uses: ericsssan/zcov@<commit>`) that downloads the v0.4.0 release, checks it against committed checksums, runs `zig-cov test`, writes a job summary and annotates missed lines on pull requests. At the v0.4.1 tag it runs v0.4.0, so the changes to the figures described here do not reach it through that tag. Tested on Linux; on macOS runners it uses the untested macOS archives. (Part of [#61](https://github.com/ericsssan/zcov/issues/61))

### Changed

- `--fail-under` now fails when coverage was lost, however high the remaining figure: a `.zcov` file that cannot be read or resolved, one a test process could not write, or one it wrote into the project directory. (Part of [#70](https://github.com/ericsssan/zcov/issues/70))

### Fixed

- On Zig 0.17, the correction of function start lines reads only the rows a function has.
- A test binary without debug info is reported instead of being left out silently.
- A test binary that another command runs by path (`addFileArg(getEmittedBin())`) now runs and is measured under the wrapper.
- A release test build such as `ReleaseSmall` keeps its debug info under the wrapper, unless the project sets `strip = true`.
- A run step that uses a test binary and calls `clearEnvironment()` no longer loses its coverage under the wrapper. With the optional setup, the `.zcov` it leaves in the project directory is reported.
- With the optional setup, tests built for another target are listed as not measured. This fails the GitHub Action's `fail-under` when it runs a release with this change.
- In Debug builds, never-run lines of a `switch` prong, of the right side of `and`, `or`, `orelse` or `catch`, and of `if`, `while` and `for` bodies without braces are less often reported as run. Where the counters cannot show that such a line ran, it is now left out as not settled, which can also happen to a line that did run. (Part of [#70](https://github.com/ericsssan/zcov/issues/70))
- With several test binaries, a line that one of them cannot settle is no longer reported as missed because another reports no hit. It is left out as not settled unless one shows that it ran. This can raise the percentage, so a `--fail-under` that failed before can pass.
- A line whose inlined call ran is no longer reported as missed, such as `defer list.deinit(gpa);` in a `ReleaseSafe` build. This applies when the inlined code made a call that ran; other inlined lines can still read as missed. Lines that reports used to leave out can now appear as run, which raises the percentage, so a `--fail-under` that failed before can pass. (Part of [#70](https://github.com/ericsssan/zcov/issues/70))
- `zig-cov test` notes that line figures are approximate when a module of a test is built with optimisation. There is no note when it cannot use its wrapper (`b.lazyImport`, or a project directory it cannot write to).

## [0.4.0] - 2026-12-25

### Added

- Function coverage for Debug test builds.
- `--format=html-pages` writes a multi-page HTML report.
- Releases carry prebuilt archives for Linux on x86_64 and aarch64, for each supported Zig version, with SHA-256 checksums. macOS archives are cross-compiled and marked untested. ([#59](https://github.com/ericsssan/zcov/issues/59))
- A Nix flake (`nix run github:ericsssan/zcov -- test`). ([#59](https://github.com/ericsssan/zcov/issues/59))
- `--exclude-tests` leaves lines inside `test` blocks out of every report format and out of `--fail-under`. (Fixes [#60](https://github.com/ericsssan/zcov/issues/60))
- Zig 0.17.1 is supported alongside 0.18.0-dev.1708+99ab0934a, from the same sources and with the same coverage features. CI runs the build, unit tests, integration tests and the `zig init` check on both. The start lines that 0.17.1 records wrongly for some generic functions are corrected from the source. (Fixes [#58](https://github.com/ericsssan/zcov/issues/58))

### Breaking

- **JSON report schema version 5** (v0.3.0 wrote 3). A function's `hits` is `null` when it was not measured. Also, each file's `path` is now relative to the project directory (the resolved `--project` path, default the current directory), matching LCOV `SF:` and Cobertura `filename`. Files outside it, or reached through a symlink or `..`, keep their absolute path. Files are sorted by the path as written. (Fixes [#14](https://github.com/ericsssan/zcov/issues/14))

  Migration: check `version >= 5`, accept `null` for a function's `hits`, then join any `path` that does not start with `/` onto the project directory. For example:

  ```sh
  jq -r --arg root "$PWD" 'if .version < 5 then error("need schema v5") else . end | .files[].path | if startswith("/") then . else "\($root)/\(.)" end' coverage.json
  ```

### Fixed

- Function coverage across several test binaries no longer merges a numbered generic instance that never ran into another that did. Instances that cannot be matched can be listed as both hit and missed. Some distinct functions that share a name with no number are still counted as one (see the README). Function names lose their `__func_123` numbers, and a function at two module depths is listed once.
- With Zig 0.17.1, more of a generic function's wrong line numbers are corrected: those without a column that come back after its first statement, and those of a function with `pub` on a line of its own. A naked function's first line stays on its instruction. ([#64](https://github.com/ericsssan/zcov/issues/64))
- `--exclude-tests` warns about a source modified after the test binary was built. ([#66](https://github.com/ericsssan/zcov/issues/66))
- `zig-cov report` accepts a relative `.zcov` path, and a `.zcov` whose test binary path is relative (resolved against the current directory). An unknown option is named in the error and exits 125. `--color=auto` is accepted.
- `.zcov` publication returns a write error on filesystems that support neither hard links nor no-replace rename. ([#56](https://github.com/ericsssan/zcov/pull/56))
- Ctrl-C, SIGTERM or SIGHUP no longer leave zig-cov's private `zig-cov-<random>` temp dir (with its Zig cache, `.zcov` files and lock) in `$TMPDIR`: the signal handler removes it as well as the wrapper build script, then still ends with the signal. On Linux the handler makes the fork system call itself rather than calling glibc's fork, and `rm` is looked up in `$PATH` when zig-cov starts (NixOS has no `/bin/rm`). The handlers are now armed as soon as the temp dir exists, also when the project's own build.zig runs without the wrapper. (Fixes [#8](https://github.com/ericsssan/zcov/issues/8))
- The summary table shows paths relative to the project directory, and shortens a long path in the middle (`src/very/.../module.zig`) instead of cutting it from the left, so the file name stays visible. Rows are now ordered by the relative path shown, so files outside the project directory (absolute paths) sort first. (Fixes [#14](https://github.com/ericsssan/zcov/issues/14))

- CI installs pinned Zig versions, including 0.18.0-dev.1708+99ab0934a, instead of master, so a change in a new development build cannot break it.
- A report written to redirected stdout (`>>`, or a file earlier commands already wrote to) is appended at the current position instead of overwriting the file from offset 0. (Fixes [#13](https://github.com/ericsssan/zcov/issues/13))
- CI runs the runtime tests on 32-bit x86 and arm under qemu-user (new `zig build test-rt` step), so the fstatat64 fallback now executes; a wrong `struct stat64` inode offset fails the statx-unavailable test. (Fixes [#23](https://github.com/ericsssan/zcov/issues/23))
- 32-bit Linux builds (`x86-linux-musl`, `arm-linux-musleabihf`) compile again, and the runtime widens 32-bit block addresses to u64 when writing `.zcov` instead of reinterpreting the table. (Part of [#23](https://github.com/ericsssan/zcov/issues/23))
- `ZCOV_NO_FSYNC` is read before the startup lock wait; a close error without fsync is now tested; the non-Linux temp-name fallback seed no longer reads a threadlocal thread id. (Part of [#23](https://github.com/ericsssan/zcov/issues/23))
- Integration test: the Ctrl-C and SIGHUP steps wait until `zig build` has started instead of a fixed 500 ms, and each run uses a new temp dir instead of reusing `/tmp/zig-cov-itest-<pid>`. (Part of [#27](https://github.com/ericsssan/zcov/issues/27))
- Integration test: a failed run removes its temp dir, dirs a day old left by killed runs are removed at start, and a zig-cov that exits before its build starts is reported at once with its exit status instead of after 60 s; a unit test pins that `ZCOV_NO_FSYNC` is read before the startup lock wait. (Fixes [#27](https://github.com/ericsssan/zcov/issues/27))

## [0.3.0] - 2026-12-13

### Added

- `zig-cov test` works on projects whose build.zig has no zig-cov setup, via a temporary wrapper build script. ([#6](https://github.com/ericsssan/zcov/pull/6))
- `scripts/demo.sh` shows zig-cov on the sample project. ([#11](https://github.com/ericsssan/zcov/pull/11))
- `--fail-under` applies to every output format. ([#16](https://github.com/ericsssan/zcov/pull/16))
- `codecov.yml`: condensed Codecov PR comments, posted only when coverage changes. ([#24](https://github.com/ericsssan/zcov/pull/24))

- `ZCOV_NO_FSYNC=1` skips the per-process fsync before publishing `.zcov` (a close error still fails the write); fsync returning EINVAL, ENOTSUP/EOPNOTSUPP or EROFS counts as unsupported and falls back to failing on close errors. ([#22](https://github.com/ericsssan/zcov/pull/22))

### Changed

- Lines are attributed through each function's control flow (AArch64 and x86-64) instead of address order. ([#5](https://github.com/ericsssan/zcov/pull/5))
- Exit codes: zig-cov's own failures exit 125, test failures pass through `zig build test`'s code, signal kills exit 128+n. ([#16](https://github.com/ericsssan/zcov/pull/16))
- A report is written when tests fail, crash or are killed; the runtime also writes `.zcov` on SIGABRT and SIGTERM. ([#4](https://github.com/ericsssan/zcov/pull/4))

### Fixed

- Linux path leak from ignoring `DW_AT_comp_dir`; past-end-of-file line rows dropped; temp dir removed after reporting; README claims corrected. ([#4](https://github.com/ericsssan/zcov/pull/4))
- Fatal-signal handler: only the first fatal signal writes; `.zcov` files are created with `O_EXCL`. ([#16](https://github.com/ericsssan/zcov/pull/16))
- Fatal-signal handler waits by a 5 s monotonic deadline instead of a yield count, returns at once on same-thread re-entry, and resets after fork. ([#18](https://github.com/ericsssan/zcov/pull/18))
- `.zcov` is written to a temp file and published atomically, never replacing an existing file. ([#20](https://github.com/ericsssan/zcov/pull/20))
- `.zcov` write fsyncs before publish; 32-bit Linux `fstatat64` fallback; ABI gate for the `newfstatat` fallback: on Linux ABIs outside the checked list (MIPS, SPARC, 32-bit RISC-V/PPC) a kernel without usable statx now makes every `.zcov` write fail. ([#22](https://github.com/ericsssan/zcov/pull/22))

### Security

- `.zcov` files are created with `O_EXCL` and published atomically (temp file with `O_NOFOLLOW`, link without replacing an existing file), so coverage output cannot clobber an existing file or follow a symlink. ([#16](https://github.com/ericsssan/zcov/pull/16), [#20](https://github.com/ericsssan/zcov/pull/20))
- Linux path leak: relative DWARF directory entries were not resolved against `DW_AT_comp_dir`. ([#4](https://github.com/ericsssan/zcov/pull/4))
- Temp-file names use an address-free seed (fallback when the monotonic clock fails). ([#22](https://github.com/ericsssan/zcov/pull/22))

[0.4.1]: https://github.com/ericsssan/zcov/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/ericsssan/zcov/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/ericsssan/zcov/compare/v0.2.0...v0.3.0
