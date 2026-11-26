#!/usr/bin/env bash
set -euo pipefail

heap_test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
heap_project_dir=$(CDPATH= cd -- "$heap_test_dir/../.." && pwd)
heap_test_temp=$(mktemp -d "${TMPDIR:-/tmp}/kamome-heap.XXXXXX")
trap 'rm -rf -- "$heap_test_temp"' EXIT
heap_swift_compiler=${SWIFTC:-swiftc}

"$heap_swift_compiler" -O \
    "$heap_project_dir/Sources/Heap.swift" \
    "$heap_project_dir/Sources/MemoryPressure.swift" \
    "$heap_test_dir/main.swift" \
    -o "$heap_test_temp/heap-regression"
"$heap_test_temp/heap-regression"
