#!/bin/sh
set -eu

# Pass the absolute path to the already-built zig-cov.
cov=$1
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
cd "$fixture"
zig init
cp build.zig original-build.zig

check_status() {
    format=$1 threshold=$2 expected=$3
    shift 3
    status=0
    "$cov" test --format="$format" --fail-under="$threshold" "$@" -- -j4 \
        >report.stdout 2>report.stderr || status=$?
    if [ "$status" -ne "$expected" ]; then
        printf '%s at --fail-under=%s: expected exit %s, got %s\n' \
            "$format" "$threshold" "$expected" "$status" >&2
        tail -n 30 report.stderr >&2
        exit 1
    fi
}

# The generated tests exercise some lines and leave others untouched.
for threshold in 1 100; do
    expected=0
    if [ "$threshold" -eq 100 ]; then
        expected=1
    fi
    check_status summary "$threshold" "$expected" --color=off
    summary=$(sed -nE 's/^Total[[:space:]]+[0-9.]+%[[:space:]]+\(([0-9]+)\/([0-9]+)\).*/\1\/\2/p' report.stdout)
    if ! printf '%s\n' "$summary" | awk -F / 'NF == 2 && $1 > 0 && $1 < $2 { partial = 1 } END { exit !partial }'; then
        printf 'Expected partial line coverage in summary, got "%s"\n' "$summary" >&2
        exit 1
    fi

    check_status json "$threshold" "$expected"
    json=$(jq -er '.summary | "\(.lines_hit)/\(.lines_found)"' report.stdout)

    check_status lcov "$threshold" "$expected" --output="coverage-$threshold.lcov"
    lcov=$(awk -F : '/^LH:/ { hit += $2 } /^LF:/ { found += $2 } END { printf "%d/%d", hit, found }' "coverage-$threshold.lcov")

    # Separate output paths ensure a missing report cannot reuse the passing run.
    check_status html "$threshold" "$expected" --output="coverage-$threshold.html"
    html=$(sed -nE 's/^<div class="overall [^"]+">[^<]*<span>\(([0-9]+)\/([0-9]+) lines\)<\/span>.*/\1\/\2/p' "coverage-$threshold.html")

    if [ "$summary" != "$json" ] || [ "$summary" != "$lcov" ] || [ "$summary" != "$html" ]; then
        printf 'Line totals differ at --fail-under=%s: summary=%s JSON=%s LCOV=%s HTML=%s\n' \
            "$threshold" "$summary" "$json" "$lcov" "$html" >&2
        exit 1
    fi
    printf 'All formats report %s lines and exit %s at --fail-under=%s\n' \
        "$summary" "$expected" "$threshold"
done

# The generated fuzz callback must execute even with an empty corpus.
fuzz_line=$(awk '/while \(!smith\.eos\(\)\)/ { print NR; exit }' src/main.zig)
awk -F '[:,]' -v line="$fuzz_line" '
    $1 == "SF" { main = $2 == "src/main.zig" }
    main && $1 == "DA" && $2 == line && $3 > 0 { hit = 1 }
    END { exit !hit }
' coverage-100.lcov
cmp build.zig original-build.zig
