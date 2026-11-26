#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
archive=build/desktop/runtime.kar
manifest=build/desktop/archive-manifest.json
source_file=User/desktop/start-kde.sh
expected=128799f78cba6aac303287e6c70dce2b09a15f9906c904d51e9d7c169230cc79
if [[ ! -f "$archive" ]]; then
  echo "Missing $archive; use the full SMP preview package instead." >&2
  exit 1
fi
current="$(shasum -a 256 "$archive" | awk '{print $1}')"
if [[ "$current" == "$expected" ]]; then
  echo "Desktop runtime is already updated ($current)."
  exit 0
fi
printf 'Updating desktop runtime from %s...\n' "$current" >&2
python3 scripts/patch_desktop_archive.py "$archive" /share/kamome/start-kde.sh "$source_file" --manifest "$manifest"
after="$(shasum -a 256 "$archive" | awk '{print $1}')"
if [[ "$after" != "$expected" ]]; then
  echo "Unexpected runtime hash after update: $after" >&2
  exit 1
fi
printf 'Desktop runtime updated: %s\n' "$after"
echo 'Start with: KAMOME_CPUS=4 KAMOME_ACCEL=auto bash scripts/run_desktop.sh'
