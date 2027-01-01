#!/bin/sh
# Checks that action/run.sh gives no figure when zig-cov says coverage was lost.
# zig, curl and the downloaded zig-cov are stand-ins, so this needs only jq.
set -eu

repo=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/action" "$tmp/bin" "$tmp/project"
cp "$repo/action/run.sh" "$tmp/action/run.sh"

name=zig-cov-x86_64-linux-zig-0.17.1
mkdir "$tmp/$name"
cat >"$tmp/$name/zig-cov" <<'EOF'
#!/bin/sh
printf '%s\n' "$@" >"$RUNNER_TEMP/args"
said=$STUB_STATUS
for a; do
    case $a in
    --output=*) out=${a#--output=} ;;
    --status-file=*) status_file=${a#--status-file=} ;;
    --format=lcov) said=$STUB_STATUS_SECOND ;;
    esac
done
[ -z "$said" ] || printf '%s\n' "$said" >"$status_file"
echo '{"summary":{"lines_hit":1,"lines_found":2,"lines_unsettled":0},"files":[]}' >"$out"
[ -z "$STUB_MESSAGE" ] || printf '%s\n' "$STUB_MESSAGE" >&2
EOF
chmod +x "$tmp/$name/zig-cov"
tar -C "$tmp" -czf "$tmp/$name.tar.gz" "$name"
(
    cd "$tmp"
    if command -v sha256sum >/dev/null; then
        sha256sum "$name.tar.gz"
    else
        shasum -a 256 "$name.tar.gz"
    fi
) >"$tmp/action/SHA256SUMS"

cat >"$tmp/bin/zig" <<'EOF'
#!/bin/sh
echo 0.17.1
EOF
cat >"$tmp/bin/curl" <<EOF
#!/bin/sh
while [ \$# -gt 1 ]; do
    [ "\$1" != --output ] || cp "$tmp/$name.tar.gz" "\$2"
    shift
done
EOF
chmod +x "$tmp/bin/zig" "$tmp/bin/curl"

# run_action <message zig-cov prints> [include] [fail-under] [format]: sets
# `status`. STUB_STATUS and STUB_STATUS_SECOND are the status files the stub
# writes, on the first run and the second; empty writes none.
STUB_STATUS=
STUB_STATUS_SECOND=
run_action() {
    : >"$tmp/outputs"
    : >"$tmp/summary"
    status=0
    env PATH="$tmp/bin:$PATH" STUB_MESSAGE="$1" STUB_STATUS="$STUB_STATUS" \
        STUB_STATUS_SECOND="$STUB_STATUS_SECOND" RUNNER_OS=Linux RUNNER_ARCH=X64 \
        RUNNER_TEMP="$tmp" GITHUB_OUTPUT="$tmp/outputs" GITHUB_STEP_SUMMARY="$tmp/summary" \
        INPUT_WORKING_DIRECTORY="$tmp/project" INPUT_FORMAT="${4-}" INPUT_OUTPUT= \
        INPUT_EXCLUDE_TESTS=false INPUT_INCLUDE="${2-}" INPUT_EXCLUDE= INPUT_BUILD_ARGS= \
        INPUT_FAIL_UNDER="${3-}" INPUT_ANNOTATE=false INPUT_MAX_ANNOTATIONS=10 \
        bash "$tmp/action/run.sh" >"$tmp/log" 2>&1 || status=$?
}

fail() {
    printf '%s\n' "$1" >&2
    cat "$tmp/log" >&2
    exit 1
}

# Fetched dependencies are left out, unless `include` chooses the files.
dependencies="--exclude=$(cd "$tmp/project" && pwd -P)/zig-pkg/"
run_action ''
grep -qxF -- "$dependencies" "$tmp/args" || fail "no $dependencies among the arguments"
run_action '' src/
grep -qxF -- --include=src/ "$tmp/args" || fail "include was not passed on"
! grep -qxF -- "$dependencies" "$tmp/args" || fail "$dependencies passed despite include"

# Neither a quiet run nor a test that prints part of a message loses coverage.
for message in '' 'two workers could not write their coverage'; do
    run_action "$message"
    [ "$status" -eq 0 ] && grep -q '^line-percent=50.0$' "$tmp/outputs" ||
        fail "exit $status, but a figure is due after: '$message'"
done

while IFS= read -r message; do
    run_action "$message"
    [ "$status" -ne 0 ] && [ ! -s "$tmp/outputs" ] ||
        fail "exit $status and outputs '$(cat "$tmp/outputs")' after: $message"
done <<'EOF'
zig-cov: warning: failed to process a.zcov: error.InvalidFormat
zig-cov: failed to write coverage
zig-cov: warning: a test process wrote coverage outside zig-cov's directory, to a.zcov in the
zig-cov: warning: 1 test process(es) could not write their coverage; it is not in the report
EOF

# Tests for another target, listed or not looked for, are a warning without
# `fail-under` and no figure with it.
while IFS='|' read -r message said; do
    run_action "$message"
    [ "$status" -eq 0 ] && grep -q '^line-percent=50.0$' "$tmp/outputs" &&
        grep -q "^::warning::.*$said" "$tmp/log" && grep -q "Warning.*$said" "$tmp/summary" ||
        fail "exit $status, but a figure and a warning are due after: $message"
    run_action "$message" '' 10
    [ "$status" -ne 0 ] && [ ! -s "$tmp/outputs" ] && grep -q "^::error::.*$said" "$tmp/log" ||
        fail "exit $status and outputs '$(cat "$tmp/outputs")' with fail-under after: $message"
done <<'EOF'
zig-cov: not measuring 1 test compile(s) built for a target other than this machine's (x86_64-linux-gnu):|were not
zig-cov: could not check build.zig for tests built for another target|check
EOF

# A test that prints part of that message does not fail the run.
for message in 'could not check build.zig for tests built for another target' \
    'zig-cov: could not check build.zig'; do
    run_action "$message" '' 10
    [ "$status" -eq 0 ] && grep -q '^line-percent=50.0$' "$tmp/outputs" ||
        fail "exit $status, but a figure is due after: '$message'"
done
# The pinned release has no --status-file, so it must not be passed one. A newer
# pin has to require the file instead of matching messages (see run.sh).
run_action ''
! grep -q -- --status-file "$tmp/args" || fail "--status-file passed to the pinned release"
grep -q '^version=v0\.4\.1$' "$repo/action/run.sh" || grep -q '^writes_status=true$' "$repo/action/run.sh" ||
    fail "run.sh pins a new release: set writes_status=true and remove the message matching"

# The same script with a release that writes the status file.
sed 's/^writes_status=false$/writes_status=true/' "$repo/action/run.sh" >"$tmp/action/run.sh"
grep -q '^writes_status=true$' "$tmp/action/run.sh" || fail "cannot turn writes_status on"

# status_of <complete> <tests exit code> [<gap kind> <gap class>]
status_of() {
    gaps=
    [ $# -lt 4 ] || gaps="{\"kind\":\"$3\",\"class\":\"$4\",\"detail\":\"d\"}"
    printf '{"version":1,"complete":%s,"tests_exit_code":%s,"gaps":[%s]}' "$1" "$2" "$gaps"
}
complete=$(status_of true 0)

STUB_STATUS=$complete
run_action '' '' 10
[ "$status" -eq 0 ] && grep -q '^line-percent=50.0$' "$tmp/outputs" && grep -q '^complete=true$' "$tmp/outputs" ||
    fail "exit $status, but a figure and complete=true are due for a complete run"
grep -q -- --status-file= "$tmp/args" || fail "no --status-file among the arguments"

# No file, an empty one, one that cannot be read, a version this does not know,
# and lost coverage: no figure, with or without fail-under.
for said in '' ' ' 'not json' '{}' '{"version":2,"complete":true,"tests_exit_code":0,"gaps":[]}' \
    "$(status_of false 0 unreadable_line_table lost)"; do
    STUB_STATUS=$said
    run_action ''
    [ "$status" -ne 0 ] && [ ! -s "$tmp/outputs" ] ||
        fail "exit $status and outputs '$(cat "$tmp/outputs")' with status file: '$said'"
done

# Another target unmeasured or unchecked, or a source: complete=false, or a failure with
# fail-under, whether or not any message says so.
for gap in 'foreign_target lost' 'targets_unchecked unchecked' 'unchecked_source unchecked'; do
    # shellcheck disable=SC2086
    STUB_STATUS=$(status_of false 0 $gap)
    run_action ''
    [ "$status" -eq 0 ] && grep -q '^complete=false$' "$tmp/outputs" ||
        fail "exit $status, but complete=false is due for: $gap"
    run_action '' '' 10
    [ "$status" -ne 0 ] && [ ! -s "$tmp/outputs" ] ||
        fail "exit $status and outputs '$(cat "$tmp/outputs")' with fail-under for: $gap"
done

# Failed tests by the status file alone give no figure.
STUB_STATUS=$(status_of false 1)
run_action '' '' 10
! grep -q '^line-percent=' "$tmp/outputs" && grep -q '^complete=false$' "$tmp/outputs" ||
    fail "a figure despite failed tests in the status file"

# The second run is checked too.
STUB_STATUS=$complete
STUB_STATUS_SECOND=$complete
run_action '' '' 10 lcov
[ "$status" -eq 0 ] && grep -q '^report=' "$tmp/outputs" || fail "exit $status, but a report is due"
STUB_STATUS_SECOND=
run_action '' '' 10 lcov
[ "$status" -ne 0 ] && ! grep -q '^report=' "$tmp/outputs" ||
    fail "a report although the second run wrote no status file"
echo "action/run.sh: ok"
