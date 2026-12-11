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
disk=../rmxos-install/disk.zig
case "$mode" in
freebsd)
    exec "$zig" build-exe -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep disk_rules -target x86_64-freebsd -Mroot=main.zig -target x86_64-freebsd "-Mdisk_rules=$disk" \
        "-femit-bin=$out/rmxos-installer-freebsd-amd64"
    ;;
macos)
    exec "$zig" build-exe -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep disk_rules -target aarch64-macos -Mroot=main.zig -target aarch64-macos "-Mdisk_rules=$disk" \
        "-femit-bin=$out/rmxos-installer-macos-arm64"
    ;;
test)
    exec "$zig" test -O ReleaseSafe -lc --cache-dir "$out/zig-local" --global-cache-dir "$out/zig-global" \
        --dep disk_rules -Mroot=main.zig "-Mdisk_rules=$disk"
    ;;
*) printf '%s\n' 'Expected freebsd, macos or test.' >&2; exit 2 ;;
esac
