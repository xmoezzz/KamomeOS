#!/usr/bin/env bash
set -euo pipefail
cgroup_test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cgroup_project_dir=$(CDPATH= cd -- "$cgroup_test_dir/../.." && pwd)
cgroup_test_temp=$(mktemp -d "${TMPDIR:-/tmp}/kamome-cgroup.XXXXXX")
trap 'rm -rf -- "$cgroup_test_temp"' EXIT
cgroup_swift_compiler=${SWIFTC:-swiftc}
"$cgroup_swift_compiler" -O \
    "$cgroup_project_dir/Sources/Cgroups.swift" \
    "$cgroup_test_dir/main.swift" \
    -o "$cgroup_test_temp/cgroup-regression"
"$cgroup_test_temp/cgroup-regression"
