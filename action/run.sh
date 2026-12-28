#!/usr/bin/env bash
# The GitHub Action (../action.yml): download the pinned zig-cov release, run
# it, and report. Inputs arrive in INPUT_* variables. Must run on bash 3.2
# (macOS). Every path that cannot tell what was covered has to exit non-zero.
set -euo pipefail

# The release this action runs. SHA256SUMS next to this script is that
# release's own file, committed so that replacing a published asset (and the
# SHA256SUMS beside it) fails the check. Change both together.
version=v0.4.1
# Whether that release writes --status-file. v0.4.1 does not, so what it could
# not measure is found by its messages alone. Pinning a release that does:
# set this to true and remove the matching of messages in run_cov.
writes_status=false

die() {
    printf '::error::zig-cov action: %s\n' "$1" >&2
    exit 1
}

here=$(cd "$(dirname "$0")" && pwd)

case $INPUT_FORMAT in
'') default_output= ;;
lcov) default_output=coverage.lcov ;;
cobertura) default_output=coverage.xml ;;
json) default_output=coverage.json ;;
html) default_output=coverage.html ;;
html-pages) default_output=coverage ;;
*) die "format must be lcov, cobertura, json, html or html-pages" ;;
esac
case $INPUT_EXCLUDE_TESTS in true | false) ;; *) die "exclude-tests must be true or false" ;; esac
case $INPUT_ANNOTATE in auto | true | false) ;; *) die "annotate must be auto, true or false" ;; esac
case $INPUT_MAX_ANNOTATIONS in '' | *[!0-9]*) die "max-annotations must be a whole number" ;; esac
case $INPUT_OUTPUT in *$'\n'*) die "output must be a single line" ;; esac

case $RUNNER_OS in
Linux) os=linux suffix= ;;
macOS) os=macos suffix=-untested ;;
*) die "unsupported runner OS: $RUNNER_OS (Linux and macOS only)" ;;
esac
case $RUNNER_ARCH in
X64) arch=x86_64 ;;
ARM64) arch=aarch64 ;;
*) die "unsupported runner architecture: $RUNNER_ARCH (X64 and ARM64 only)" ;;
esac

command -v jq >/dev/null || die "jq is not on PATH"
command -v zig >/dev/null || die "zig is not on PATH; install it in an earlier step"

cd -- "$INPUT_WORKING_DIRECTORY" || die "cannot enter working-directory"
project=$(pwd -P)

# A report left by an earlier run must not pass for this run's. A directory is
# left alone: html-pages refuses one that exists.
output=
if [ -n "$INPUT_FORMAT" ]; then
    output=${INPUT_OUTPUT:-$default_output}
    case $output in /*) ;; *) output=$project/$output ;; esac
    [ -d "$output" ] || rm -f -- "$output"
fi

zig_version=$(zig version)
case $zig_version in
0.17.1) zig_name=0.17.1 ;;
0.18.0-dev.1708+99ab0934a) zig_name=0.18.0-dev.1708 ;;
*) die "zig-cov $version has no build for Zig $zig_version (supported: 0.17.1, 0.18.0-dev.1708+99ab0934a)" ;;
esac

name=zig-cov-$arch-$os-zig-$zig_name$suffix
archive=$name.tar.gz

tmp=$(mktemp -d "${RUNNER_TEMP:-/tmp}/zig-cov-action.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/download"

awk -v f="$archive" '$2 == f' "$here/SHA256SUMS" >"$tmp/download/SHA256SUMS"
[ "$(wc -l <"$tmp/download/SHA256SUMS")" -eq 1 ] || die "no checksum for $archive"
curl --fail --silent --show-error --location --proto '=https' --retry 3 \
    --output "$tmp/download/$archive" \
    "https://github.com/ericsssan/zcov/releases/download/$version/$archive" ||
    die "could not download $archive"
(
    cd "$tmp/download"
    if command -v sha256sum >/dev/null; then
        sha256sum -c SHA256SUMS
    else
        shasum -a 256 -c SHA256SUMS
    fi
) || die "checksum mismatch for $archive"
tar -xzf "$tmp/download/$archive" -C "$tmp/download"
cov=$tmp/download/$name/zig-cov
[ "$os" = linux ] || echo "::notice::The macOS build of zig-cov is cross-compiled and untested."

filters=()
while IFS= read -r line; do
    [ -z "$line" ] || filters+=("--include=$line")
done <<<"$INPUT_INCLUDE"
# Leave fetched dependencies out unless `include` says what to report. The
# pinned release does not do this itself.
[ ${#filters[@]} -ne 0 ] || filters+=("--exclude=$project/zig-pkg/")
while IFS= read -r line; do
    [ -z "$line" ] || filters+=("--exclude=$line")
done <<<"$INPUT_EXCLUDE"
[ "$INPUT_EXCLUDE_TESTS" = false ] || filters+=(--exclude-tests)

build_args=()
while IFS= read -r line; do
    [ -z "$line" ] || build_args+=("$line")
done <<<"$INPUT_BUILD_ARGS"

# run_cov <zig-cov options...>: sets `status`, `status_file`, `partial` (the tests did not all
# build and pass), `foreign` (tests for another target were not measured) and
# `unchecked` (zig-cov could not look for such tests).
# zig-cov only warns when a capture is lost, and its figures then leave that
# binary out. The patterns are not anchored: a test's unterminated output can
# precede a message on its line.
writing=
runs=0
run_complete=true
incomplete() {
    [ -z "$writing" ] || [ -d "$writing" ] || rm -f -- "$writing"
    die "$1, so the figures are incomplete (see the log)"
}
run_cov() {
    status=0
    local status_args=()
    if [ "$writes_status" = true ]; then
        # A new path each run: an earlier run's file must not pass for this one.
        runs=$((runs + 1))
        status_file=$tmp/status-$runs.json
        status_args=("--status-file=$status_file")
    fi
    "$cov" test "$@" ${status_args[@]+"${status_args[@]}"} ${filters[@]+"${filters[@]}"} \
        -- ${build_args[@]+"${build_args[@]}"} 2>"$tmp/log" || status=$?
    cat "$tmp/log" >&2
    if grep -q "zig-cov: warning: failed to process " "$tmp/log"; then
        incomplete "zig-cov could not read some coverage data"
    fi
    if grep -qE "zig-cov: (failed to write coverage|not writing coverage|counter/PC table length mismatch)|zig-cov: warning: a test process wrote coverage outside |test process\(es\) could not write their coverage" "$tmp/log"; then
        incomplete "a test process did not write its coverage"
    fi
    partial=false
    ! grep -q "zig-cov: tests failed (zig build test exit code " "$tmp/log" || partial=true
    foreign=false
    ! grep -q "zig-cov: not measuring " "$tmp/log" || foreign=true
    unchecked=false
    ! grep -q "zig-cov: could not check build.zig for tests built for another target" "$tmp/log" || unchecked=true
    if [ -n "$INPUT_FAIL_UNDER" ]; then
        [ "$foreign" = false ] ||
            incomplete "tests built for another target were not measured"
        [ "$unchecked" = false ] ||
            incomplete "zig-cov could not check for tests built for another target"
    fi
}

# check_status: the second gate, on what zig-cov wrote about the last run, for a
# release that writes it. No file, or one that cannot be understood, fails.
check_status() {
    [ "$writes_status" = true ] || return 0
    local fields='' complete tests_code lost
    if [ -s "$status_file" ]; then
        fields=$(jq -er '
            select(.version == 1 and (.complete | type) == "boolean" and (.gaps | type) == "array")
            | "\(.complete) \(.tests_exit_code) \([.gaps[] | select(.class == "lost" and .kind != "foreign_target")] | length)"
        ' "$status_file") || fields=
    fi
    [ -n "$fields" ] || incomplete "zig-cov left no status file that can be read"
    read -r complete tests_code lost <<<"$fields"
    [ "$lost" = 0 ] || incomplete "zig-cov lost coverage"
    [ "$tests_code" = 0 ] || partial=true
    if [ "$complete" != true ]; then
        run_complete=false
        # A test failure is reported as that, further down.
        [ -z "$INPUT_FAIL_UNDER" ] || [ "$tests_code" != 0 ] ||
            incomplete "zig-cov does not know the run to be complete"
    fi
}

json=$tmp/coverage.json
threshold=()
[ -z "$INPUT_FAIL_UNDER" ] || threshold=("--fail-under=$INPUT_FAIL_UNDER")
run_cov --format=json --output="$json" ${threshold[@]+"${threshold[@]}"}
result=$status
tests_foreign=$foreign
tests_unchecked=$unchecked

if [ ! -s "$json" ]; then
    printf '::error::zig-cov action: zig-cov exited %s without a report; coverage was not measured\n' "$result" >&2
    [ "$result" -ne 0 ] || result=1
    exit "$result"
fi
check_status
tests_partial=$partial

counts=$(jq -er '.summary | "\(.lines_hit) \(.lines_found) \(.lines_unsettled)"' "$json") ||
    die "cannot read the JSON report"
read -r hit found unsettled <<<"$counts"
# zig-cov calls no lines 100%.
[ "$found" -gt 0 ] || die "no lines were measured"
# Rounded down, so that 99.96% does not read as 100.0%, but not to 0.0% when
# some lines ran.
percent=$(awk -v h="$hit" -v f="$found" 'BEGIN { p = int(h * 1000 / f); if (p == 0 && h > 0) p = 1; printf "%d.%d", p / 10, p % 10 }')

foreign_warning=
[ "$tests_foreign" = false ] ||
    foreign_warning='Tests built for a target other than the runner'\''s were not measured; see the log.'
[ "$tests_unchecked" = false ] ||
    foreign_warning='The check for tests built for a target other than the runner'\''s could not be made, so any such tests were not measured; see the log.'
[ -z "$foreign_warning" ] || printf '::warning::zig-cov action: %s\n' "$foreign_warning"

if [ "$tests_partial" = true ]; then
    # No figure, total or per file: what the missing tests would have run, or
    # added to the lines to be measured, is unknown.
    {
        echo "### zig-cov: partial run, no coverage figure"
        echo
        printf '**The tests did not all build and pass (exit code %s), so coverage was only partly measured. See the log.**\n' "$result"
    } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
else
    {
        echo "line-percent=$percent"
        echo "lines-hit=$hit"
        echo "lines-found=$found"
    } >>"$GITHUB_OUTPUT"

    {
        echo "### zig-cov: $percent% of lines ($hit/$found)"
        echo
        [ -z "$foreign_warning" ] || printf '**Warning:** %s\n\n' "$foreign_warning"
        [ "$unsettled" -eq 0 ] ||
            printf '%s more lines could not be settled from the counters and are not counted.\n\n' "$unsettled"
        [ "$result" -eq 0 ] ||
            printf '**The run failed (exit code %s): coverage is below the threshold. See the log.**\n\n' "$result"
        jq -r '
            def cell: gsub("&"; "&amp;") | gsub("<"; "&lt;") | gsub(">"; "&gt;")
                | gsub("\\|"; "&#124;") | gsub("`"; "&#96;") | gsub("\\["; "&#91;")
                | gsub("[\r\n]"; " ");
            def pct: if .lines_found == 0 then "-"
                else "\(([(.lines_hit * 1000 / .lines_found | floor), (if .lines_hit > 0 then 1 else 0 end)] | max) / 10)%" end;
            (.files | sort_by(.lines_hit - .lines_found, .path)) as $files
            | "| File | Lines | Missed | Coverage |",
              "| --- | ---: | ---: | ---: |",
              ($files[:100][] | "| \(.path | cell) | \(.lines_found) | \(.lines_found - .lines_hit) | \(pct) |"),
              (if ($files | length) > 100
               then "", "\(($files | length) - 100) more files, with the fewest missed lines, are not listed."
               else empty end)
        ' "$json"
    } >>"${GITHUB_STEP_SUMMARY:-/dev/null}"
fi

annotate=$INPUT_ANNOTATE
if [ "$annotate" = auto ]; then
    case ${GITHUB_EVENT_NAME:-} in
    pull_request | pull_request_target) annotate=true ;;
    *) annotate=false ;;
    esac
fi
if [ "$annotate" = true ]; then
    # Annotations attach by path from the repository root.
    workspace=$(cd "$GITHUB_WORKSPACE" && pwd -P)
    case $project/ in
    "$workspace"/*) prefix=${project#"$workspace"} prefix=${prefix#/} ;;
    *)
        echo "::notice::zig-cov action: working-directory is outside the workspace, so missed lines are not annotated"
        annotate=false
        ;;
    esac
fi
if [ "$annotate" = true ]; then
    # Runs of missed lines become one annotation each; only a line that ran
    # ends a run. Files outside the project have absolute paths and are skipped.
    jq -r --arg prefix "${prefix:+$prefix/}" --argjson max "$INPUT_MAX_ANNOTATIONS" '
        def property: gsub("%"; "%25") | gsub("\r"; "%0D") | gsub("\n"; "%0A")
            | gsub(":"; "%3A") | gsub(","; "%2C");
        [ .files[] | select(.path | startswith("/") | not) | ($prefix + .path) as $path
          | reduce .lines[] as $l ([[]];
              if $l.hits == 0 then .[-1] += [$l.line] else . + [[]] end)
          | .[] | select(length > 0)
          | {path: $path, first: .[0], last: .[-1], missed: length} ] as $runs
        | (if $max == 0 then $runs else $runs[:$max] end) as $shown
        | ($shown[] | "::warning file=\(.path | property),line=\(.first),endLine=\(.last)::"
             + (if .missed == 1 then "line not covered" else "\(.missed) lines not covered" end)),
          (if ($runs | length) > ($shown | length)
           then "::notice::\(($runs | length) - ($shown | length)) more uncovered regions not annotated (limit \($max))"
           else empty end)
    ' "$json"
fi

# No report file either for a partial run: it would carry the figure on.
if [ -n "$INPUT_FORMAT" ] && [ "$tests_partial" = false ]; then
    written=true
    if [ "$INPUT_FORMAT" = json ]; then
        cp "$json" "$output"
    else
        writing=$output
        run_cov --format="$INPUT_FORMAT" --output="$output"
        if [ "$status" -ne 0 ]; then
            printf '::error::zig-cov action: the second run, for the %s report, exited %s\n' "$INPUT_FORMAT" "$status" >&2
            [ -d "$output" ] || rm -f -- "$output"
            written=false
            [ "$result" -ne 0 ] || result=$status
        else
            check_status
        fi
    fi
    [ "$written" = false ] || echo "report=$output" >>"$GITHUB_OUTPUT"
fi

# Not set when the pinned release cannot say.
[ "$writes_status" = false ] || echo "complete=$run_complete" >>"$GITHUB_OUTPUT"

[ "$result" -eq 0 ] || printf '::error::zig-cov action: zig-cov exited %s\n' "$result" >&2
exit "$result"
