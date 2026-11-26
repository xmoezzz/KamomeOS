#!/usr/bin/env python3
"""Record the actual build inputs of a newly linked kernel.

Normal builds call --begin before compilation and --finish after linking.
A deliberately frozen manual build may use --source-snapshot DIR after linking;
the directory must be the immutable Swift sources actually passed to swiftc.
This records build identity, not test success or release approval.
"""
from __future__ import annotations
import argparse
from datetime import datetime, timezone
import json
from pathlib import Path
import time

from verify_release import (
    ROOT, compilation_inputs, digest, embedded_images, image_sources, swift_sources,
)

OBJECTS = (
    'boot.o', 'runtime.o', 'swift.o', 'user-images.o', 'user-blobs.o',
    'upstream-images.o', 'upstream-blobs.o', 'system-images.o', 'system-blobs.o',
    'wayland-images.o', 'wayland-blobs.o', 'go-images.o', 'go-blobs.o',
    'docker-images.o', 'docker-blobs.o',
)


def write_json(path: Path, value: dict) -> None:
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(value, indent=2) + '\n')
    temporary.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--begin', action='store_true')
    mode.add_argument('--finish', action='store_true')
    mode.add_argument('--source-snapshot', type=Path)
    args = parser.parse_args()
    directory = ROOT / 'build'
    directory.mkdir(parents=True, exist_ok=True)
    started_path = directory / 'build-start.json'
    receipt_path = directory / 'build-receipt.json'
    try:
        if args.begin:
            started = {
                'schema': 1, 'started_ns': time.time_ns(),
                'started_utc': datetime.now(timezone.utc).isoformat(),
                'compilation_inputs_sha256': compilation_inputs(),
                'compiled_sources_sha256': swift_sources(),
            }
            receipt_path.unlink(missing_ok=True)
            write_json(started_path, started)
            print('Recorded compilation inputs; any change before link completion invalidates this build receipt.')
            return 0
        kernel = directory / 'kernel.elf'
        expected_sources = swift_sources()
        expected_inputs = compilation_inputs()
        method = 'build-script' if args.finish else 'frozen-source-snapshot'
        snapshot_path = None
        if args.finish:
            started = json.loads(started_path.read_text())
            if started.get('schema') != 1 or started.get('compilation_inputs_sha256') != expected_inputs \
                    or started.get('compiled_sources_sha256') != expected_sources:
                raise ValueError('sources or build recipes changed during compilation; rebuild a stable snapshot')
            if kernel.stat().st_mtime_ns < started['started_ns']:
                raise ValueError('kernel was not relinked after this build began')
            started_utc = started['started_utc']
        else:
            snapshot = args.source_snapshot.resolve()
            if snapshot == (ROOT / 'Sources').resolve() or not snapshot.is_relative_to(directory):
                raise ValueError('manual receipt requires the actual immutable Sources copy under build/')
            if swift_sources(snapshot) != expected_sources:
                raise ValueError('current Sources differ from the compiled immutable snapshot; rebuild before recording')
            snapshot_path = snapshot.relative_to(ROOT).as_posix()
            latest = max(path.stat().st_mtime_ns for path in snapshot.rglob('*.swift'))
            if (directory / 'swift.o').stat().st_mtime_ns < latest:
                raise ValueError('swift.o predates the supplied compilation snapshot')
            started_utc = datetime.fromtimestamp(latest / 1_000_000_000, timezone.utc).isoformat()
        objects = {f'build/{name}': digest(directory / name) for name in OBJECTS}
        if any(kernel.stat().st_mtime_ns < (directory / name).stat().st_mtime_ns for name in OBJECTS):
            raise ValueError('kernel predates a current link input; relink before recording')
        kernel_hash = digest(kernel)
        images = embedded_images(kernel, image_sources(require_full=False))
        if expected_sources != swift_sources() or expected_inputs != compilation_inputs() \
                or kernel_hash != digest(kernel) \
                or any(digest(ROOT / path) != value for path, value in objects.items()):
            raise ValueError('compilation inputs or linked artifacts changed while recording the receipt')
        receipt = {
            'schema': 1, 'method': method, 'source_snapshot': snapshot_path,
            'started_utc': started_utc, 'recorded_utc': datetime.now(timezone.utc).isoformat(),
            'kernel_sha256': kernel_hash, 'kernel_bytes': kernel.stat().st_size,
            'compiled_sources_sha256': expected_sources,
            'compilation_inputs_sha256': expected_inputs,
            'link_inputs_sha256_at_recording': objects,
            'embedded_images': images,
            'release_verified': False,
        }
        write_json(receipt_path, receipt)
        print(f'Recorded {len(expected_sources)} compiled Swift sources and {len(images)} exact embedded payloads.')
        print('This build receipt does not replace actual release tests.')
        return 0
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))


if __name__ == '__main__':
    raise SystemExit(main())
