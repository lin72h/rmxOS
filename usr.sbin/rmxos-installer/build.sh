#!/bin/sh
set -eu
mode=${1:?usage: build.sh freebsd|macos|test ABSOLUTE_OUTPUT_DIRECTORY}
out=${2:?output directory required}
case "$out" in
/*) ;;
*) printf '%s\n' 'Supply an absolute output directory.' >&2; exit 2 ;;
esac
cd "$(dirname "$0")"
zig=${ZIG:-zig}
plan=../rmxos-install/plan.zig
case "$mode" in
freebsd)
    exec "$zig" build-exe -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep plan -target x86_64-freebsd -Mroot=main.zig -target x86_64-freebsd "-Mplan=$plan" \
        "-femit-bin=$out/rmxos-installer-freebsd-amd64"
    ;;
macos)
    exec "$zig" build-exe -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep plan -target aarch64-macos -Mroot=main.zig -target aarch64-macos "-Mplan=$plan" \
        "-femit-bin=$out/rmxos-installer-macos-arm64"
    ;;
test)
    exec "$zig" test -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep plan -Mroot=main.zig "-Mplan=$plan"
    ;;
*) printf '%s\n' 'Expected freebsd, macos or test.' >&2; exit 2 ;;
esac
