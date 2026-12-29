#!/bin/sh
set -eu

# The known LLVM major from the Zig compatibility roadmap (#10).
known_major=23
major=$(LC_ALL=C sed -nE 's/^[[:blank:]]*LLVM version ([1-9][0-9]*)\.[0-9]+\.[0-9]+[[:alnum:].+-]*[[:blank:]]*$/\1/p')

# Require a single version line before emitting an annotation.
case "$major" in
    ''|*[!0-9]*) exit 0 ;;
esac

if [ "$major" != "$known_major" ]; then
    printf '::warning title=Zig master LLVM major changed::Expected LLVM %s, found LLVM %s.\n' "$known_major" "$major"
fi
