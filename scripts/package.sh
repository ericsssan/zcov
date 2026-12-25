#!/bin/sh
# Build one release archive: zig-cov and zig-cov-rt.o, built by the `zig` on PATH.
# Usage: scripts/package.sh <arch>-<linux|macos> <output-dir> [zig build args]
set -eu

platform=$1
out=$2
shift 2
arch=${platform%-*}
os=${platform#*-}

# The CLI and the runtime need different targets on Linux. The CLI is static
# (musl), so it starts on any distribution. The runtime object is linked into
# the user's test binaries, which are built against the host's libc: glibc.
case $os in
linux) cli_target=$arch-linux-musl rt_target=$arch-linux-gnu ;;
macos) cli_target=$arch-macos rt_target=$arch-macos ;;
*) echo "package.sh: unknown platform: $platform" >&2 && exit 1 ;;
esac

# zig-cov and the project it measures must use the same Zig version, so the
# version is part of the name. The names carry no zig-cov version, which keeps
# the releases/latest/download/ URLs stable.
zig_version=$(zig version)
name=zig-cov-$platform-zig-${zig_version%+*}

root=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$root"

zig build -Doptimize=ReleaseSafe -Dtarget="$cli_target" --prefix "$work/cli" "$@"
zig build -Doptimize=ReleaseSafe -Dtarget="$rt_target" --prefix "$work/rt" "$@"

mkdir "$work/$name"
cp "$work/cli/bin/zig-cov" "$work/rt/lib/zig-cov-rt.o" LICENSE "$work/$name/"
if [ "$os" = macos ]; then
    # macOS archives are cross-built on Linux and never run before release.
    name_untested=$name-untested
    mv "$work/$name" "$work/$name_untested"
    name=$name_untested
    echo "Cross-compiled on Linux. This macOS build has not been run or tested." >"$work/$name/UNTESTED.txt"
fi
tar -C "$work" -czf "$out/$name.tar.gz" "$name"
echo "$out/$name.tar.gz"
