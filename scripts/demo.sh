#!/bin/sh
# Show what zig-cov does out of the box, on the sample project in test/sample.
#
#   scripts/demo.sh [zig build args...]     e.g.  scripts/demo.sh -j4
#
# Builds zig-cov, runs the sample's tests under coverage, and writes each
# report format to zig-out/demo/. Every step is its own `zig-cov test`, which
# rebuilds the sample's instrumented tests (about 20 s each). Nothing outside
# zig-out/ (and zig's own caches) is written, and only zig-out/demo/ is ever
# removed.
#
# The sample (test/sample/src) is set up so the reports have something to show:
#   math.zig  add, multiply   tested
#             subtract        compiled but never called   lines 5-6 missed
#             sumTo(0)        loop body never runs        line 17 missed
#             clamp(5)        x > 100 branch not taken    line 24 missed
#   root.zig  the tests themselves, fully covered
#
# Exits non-zero if any step fails.

set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SAMPLE="$ROOT/test/sample"
ZIG_COV="$ROOT/zig-out/bin/zig-cov"
OUT="$ROOT/zig-out/demo"
LOG="$OUT/zig-cov.log"

step() {
    printf '\n== %s ==\n' "$1"
}

# Run `zig-cov test` on the sample. zig-cov's progress lines go to a log so the
# output stays readable; on failure the log is printed.
cov() {
    if "$ZIG_COV" test --project="$SAMPLE" "$@" 2>"$LOG"; then
        return 0
    else
        status=$?
        cat "$LOG" >&2
        return "$status"
    fi
}

step "Building zig-cov"
(cd "$ROOT" && zig build "$@")
echo "Built zig-out/bin/zig-cov and its runtime, zig-out/lib/zig-cov-rt.o."

rm -rf "$OUT"
mkdir -p "$OUT"

step "1. Summary: zig-cov test --fail-under=90"
echo "Runs 'zig build test' with coverage on, then prints line coverage per file."
echo "Block coverage counts the compiler's counters directly (see README, Block coverage)."
echo "--fail-under=90 is the CI gate: the sample is at 83.3%, so zig-cov exits 1."
echo
# The table goes to a file first: zig-cov writes stdout at file offsets, so
# sent straight into a redirected file it would overwrite the lines above it.
if "$ZIG_COV" test --project="$SAMPLE" --fail-under=90 >"$OUT/summary.txt" 2>"$LOG"; then
    cat "$OUT/summary.txt"
    echo "error: expected --fail-under=90 to fail" >&2
    exit 1
else
    status=$?
    cat "$OUT/summary.txt"
    if [ "$status" -ne 1 ]; then
        cat "$LOG" >&2
        echo "error: expected exit 1 from --fail-under=90, got $status" >&2
        exit 1
    fi
fi
echo "exit status 1"

step "2. JSON: zig-cov test --format=json"
cov --format=json --output="$OUT/coverage.json"
echo "$OUT/coverage.json"
echo "Every coverable line with its hit count, for scripts. Summary block:"
sed -n '/"summary"/,/}/p' "$OUT/coverage.json"

step "3. LCOV: zig-cov test --format=lcov"
cov --format=lcov --output="$OUT/coverage.lcov"
echo "$OUT/coverage.lcov"
echo "Standard tracefile for Codecov, Coveralls or genhtml; paths are relative to the project."
echo "Lines it records as never run (DA:<line>,0):"
awk -F'[:,]' '
    /^SF:/ { file = $2 }
    /^DA:/ && $3 == 0 { missed[file] = missed[file] " " $2 }
    END { for (f in missed) printf "  %s:%s\n", f, missed[f] }
' "$OUT/coverage.lcov"

step "4. HTML: zig-cov test --format=html"
cov --format=html --output="$OUT/coverage.html"
echo "$OUT/coverage.html"
echo "One self-contained page: a file table, then each file's source with hit and missed lines marked."

step "Done"
echo "Reports are in $OUT:"
ls -1 "$OUT" | grep -v '\.log$' | sed 's/^/  /'
echo "Open coverage.html in a browser to see the source view."
