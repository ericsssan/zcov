#!/bin/sh
set -eu

check() {
    actual=$(printf '%s\n' "$2" | sh scripts/check-zig-llvm-major.sh)
    if [ "$actual" != "$3" ]; then
        printf '%s\nExpected: %s\nActual: %s\n' "$1" "$3" "$actual" >&2
        exit 1
    fi
}

check 'same major' 'LLVM (http://llvm.org/):
  LLVM version 23.1.4
  Optimized build.' ''
check 'changed major' 'LLVM (http://llvm.org/):
  LLVM version 24.1.0-rc1
  Optimized build.' \
    '::warning title=Zig master LLVM major changed::Expected LLVM 23, found LLVM 24.'
check 'missing version' '' ''
check 'unrecognized version' 'zig version 0.18.0-dev.2034+ae71867f6
  LLVM version unavailable' ''
check 'ambiguous version' '  LLVM version 24.0.0git
  LLVM version 25.0.0git' ''
