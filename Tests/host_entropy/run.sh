#!/usr/bin/env bash
set -euo pipefail
test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
project_dir=$(CDPATH= cd -- "$test_dir/../.." && pwd)
entropy_test_temp=$(mktemp -d "${TMPDIR:-/tmp}/kamome-entropy.XXXXXX")
trap 'rm -rf -- "$entropy_test_temp"' EXIT
cp "$project_dir/Sources/Entropy.swift" "$entropy_test_temp/Entropy.swift"
cp "$test_dir/Shim.swift" "$entropy_test_temp/Shim.swift"
cp "$test_dir/main.swift" "$entropy_test_temp/main.swift"
"${SWIFTC:-swiftc}" -O "$entropy_test_temp/Entropy.swift" \
    "$entropy_test_temp/Shim.swift" "$entropy_test_temp/main.swift" -o "$entropy_test_temp/entropy-tests"
"$entropy_test_temp/entropy-tests"
