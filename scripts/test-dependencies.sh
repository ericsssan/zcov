#!/bin/sh
# Checks which files of a project with dependencies are reported.
set -eu

# Pass the absolute path to the already-built zig-cov.
cov=$1
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A package, once to be fetched from a file URL and once used by path, and a
# project with a source directory of its own that is also named zig-pkg.
mkdir -p "$tmp/fetched/src" "$tmp/app/local/src" "$tmp/app/src/zig-pkg"
for dir in fetched app/local; do
    cat >"$tmp/$dir/build.zig" <<'EOT'
const std = @import("std");
pub fn build(b: *std.Build) void {
    _ = b.addModule("lib", .{ .root_source_file = b.path("src/root.zig") });
}
EOT
    printf 'pub fn one() u32 {\n    return 1;\n}\n' >"$tmp/$dir/src/root.zig"
done
cat >"$tmp/app/build.zig" <<'EOT'
const std = @import("std");
pub fn build(b: *std.Build) void {
    const m = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = b.graph.host });
    m.addImport("fetched", b.dependency("fetched", .{}).module("lib"));
    m.addImport("local", b.dependency("local", .{}).module("lib"));
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = m })).step);
}
EOT
printf 'pub fn one() u32 {\n    return 1;\n}\n' >"$tmp/app/src/zig-pkg/own.zig"
cat >"$tmp/app/src/root.zig" <<'EOT'
test {
    _ = @import("fetched").one();
    _ = @import("local").one();
    _ = @import("zig-pkg/own.zig").one();
}
EOT

# A manifest needs a fingerprint, which only zig can suggest.
manifest() {
    dir=$1 name=$2 dependencies=$3
    fingerprint=0x0
    for _ in 1 2; do
        printf '.{ .name = .%s, .version = "0.0.0", .fingerprint = %s, .paths = .{""}, .dependencies = .{%s} }\n' \
            "$name" "$fingerprint" "$dependencies" >"$dir/build.zig.zon"
        suggested=$( (cd "$dir" && zig build --fetch 2>&1) | grep -oE '0x[0-9a-f]{8,}' | tail -n 1) || true
        [ -n "$suggested" ] || return 0
        fingerprint=$suggested
    done
}
manifest "$tmp/fetched" fetched ''
manifest "$tmp/app/local" local ''
# The package must hold only its own files, or its hash is not stable.
rm -rf "$tmp/fetched/.zig-cache"
(cd "$tmp" && COPYFILE_DISABLE=1 tar --no-xattrs -czf fetched.tar.gz fetched)
# In a cache of its own: what `zig fetch` caches outside a project does not
# hash the same when a build reads it back.
hash=$(cd "$tmp" && ZIG_GLOBAL_CACHE_DIR="$tmp/zig-global" zig fetch "file://$tmp/fetched.tar.gz")
manifest "$tmp/app" app "
    .local = .{ .path = \"local\" },
    .fetched = .{ .url = \"file://$tmp/fetched.tar.gz\", .hash = \"$hash\" },
"

# check <expected files> <zig-cov options...>
cd "$tmp/app"
check() {
    expected=$1
    shift
    "$cov" test --format=lcov "$@" >"$tmp/report" 2>"$tmp/log" || {
        cat "$tmp/log" >&2
        exit 1
    }
    files=$(sed -n 's/^SF://p' "$tmp/report" | sed 's|^zig-pkg/[^/]*/|zig-pkg/*/|' | LC_ALL=C sort | tr '\n' ' ')
    [ "$files" = "$expected " ] || {
        printf 'With options "%s": expected %s, got %s\n' "$*" "$expected" "$files" >&2
        exit 1
    }
}
own='local/src/root.zig src/root.zig src/zig-pkg/own.zig'
check "$own"
[ -d zig-pkg ] || { echo "Zig did not fetch into zig-pkg/" >&2; exit 1; }
check "$own zig-pkg/*/src/root.zig" --include="$(pwd -P)/"
echo "dependency filtering: ok"
