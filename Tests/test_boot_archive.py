#!/usr/bin/env python3
"""Require real boot-time rejection of malformed external desktop inputs.

These negative cases intentionally reach the archive-installation panic before
the scheduler starts userland. They never accept a timeout, a CPU exception or
an OOM as successful rejection. Positive runtime execution has separate gates.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import hashlib
import os
from pathlib import Path
import re
import shutil
import struct
import sys
import tempfile
import time

from test_qemu import SerialGuest, TestFailure, normalized, require

ROOT = Path(__file__).resolve().parent.parent
REJECTION = 'KERNEL PANIC: cannot install desktop archive'


@dataclass(frozen=True)
class Case:
    name: str
    archive: bytes | None
    ram_mib: int = 3072
    diagnostic: str | None = None


def header(total: int, *, magic: bytes = b'KAMOMEAR', version: int = 1,
           count: int = 1, reserved: int = 0) -> bytes:
    return struct.pack('<8sIIQII', magic, version, 32, total, count, reserved)


def record(path: bytes, *, size: int = 0, span: int | None = None) -> tuple[bytes, int]:
    # Only the fixed record header and pathname are physically written. A
    # hostile declared size must be rejected before any payload is imported.
    data_at = (32 + len(path) + 15) & ~15
    span = ((data_at + size + 15) & ~15) if span is None else span
    return (struct.pack('<IIIIQQ', 1, 0o644, len(path), 0, size, span)
            + path + bytes(data_at - 32 - len(path))), span


def cases() -> tuple[Case, ...]:
    empty, span = record(b'/archive-probe')
    traversal, traversal_span = record(b'/../archive-escape')
    overflow_span, _ = record(b'/archive-probe', span=0xfffffffffffffff0)
    overflow_size, _ = record(b'/archive-probe', size=0xffffffffffffffff, span=64)
    oversized, oversized_span = record(b'/archive-probe', size=256 * 1024 * 1024 + 1)
    return (
        Case('bad-magic', header(32 + span, magic=b'INVALID!') + empty,
             diagnostic='Desktop archive: invalid header'),
        Case('unsupported-version', header(32 + span, version=2) + empty,
             diagnostic='Desktop archive: invalid header'),
        Case('reserved-header-bits', header(32 + span, reserved=1) + empty,
             diagnostic='Desktop archive: invalid header'),
        Case('truncated-record', header(48) + bytes(16)),
        Case('record-span-overflow', header(96) + overflow_span + bytes(16)),
        Case('payload-length-overflow', header(96) + overflow_size + bytes(16)),
        Case('parent-traversal-path', header(32 + traversal_span) + traversal),
        Case('oversized-immutable-file', header(32 + oversized_span) + oversized),
        # Do not ask QEMU to load anything at an address beyond this machine's
        # RAM. The flag alone must reach the FDT guard, not read that address.
        Case('desktop-flag-with-2048-mib', None, ram_mib=2048,
             diagnostic='Desktop archive: requires the 3072 MiB boot profile'),
    )


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def check_transcript(case: Case, transcript: str) -> None:
    require('Kamome 0.5' in transcript, 'the actual Kamome kernel did not boot')
    panics = [line for line in transcript.splitlines()
              if re.match(r'^(?:KERNEL )?PANIC\b', line, re.I)]
    require(panics == [REJECTION], f'expected only the explicit archive rejection, observed {panics!r}')
    if case.diagnostic is not None:
        require(case.diagnostic in transcript.splitlines(), 'missing rejection diagnostic: ' + case.diagnostic)
    events = [line for line in transcript.splitlines()
              if re.match(r'^(?:USER FAULT\b|OOM:|KERNEL EXCEPTION\b)', line, re.I)]
    require(not events, f'malformed input caused an unexpected memory/CPU event: {events!r}')
    require('Desktop archive: installed ' not in transcript, 'malformed archive was installed')
    require(not any(marker in transcript for marker in
                    ('Kamome init: PID 1', 'SELFTEST PASS', 'kamome> ', '/ # ')),
            'userland or its shell bootstrap started after an invalid boot input')


def run_case(case: Case, kernel: Path, qemu: str, timeout: float,
             temporary: Path, log) -> None:
    archive = temporary / (case.name + '.kar')
    command = [qemu, '-machine', 'virt,secure=off,virtualization=off,gic-version=2',
               '-cpu', 'cortex-a53', '-m', str(case.ram_mib) + 'M', '-smp', '1',
               '-display', 'none', '-monitor', 'none', '-serial', 'stdio', '-nic', 'none',
               '-global', 'virtio-mmio.force-legacy=false', '-device', 'virtio-rng-device',
               '-append', 'kamome.desktop=1', '-kernel', str(kernel)]
    archive_hash = 'none'
    if case.archive is not None:
        require(case.ram_mib == 3072 and len(case.archive) <= 256,
                'negative fixture must remain small and within actual guest RAM')
        archive.write_bytes(case.archive)
        archive_hash = hashlib.sha256(case.archive).hexdigest()
        command += ['-device', 'loader,file=' + str(archive) + ',addr=0xc0000000,force-raw=on']
    log.write(f'\n=== BOOT ARCHIVE CASE {case.name} ram_mib={case.ram_mib} '
              f'input_bytes={0 if case.archive is None else len(case.archive)} sha256={archive_hash} ===\n')
    log.flush()
    guest = SerialGuest(command, b'no-userland-prompt-expected', timeout)
    start = time.monotonic()
    try:
        while True:
            transcript = normalized(bytes(guest.transcript))
            if REJECTION + '\n' in transcript:
                break
            require(guest.process.poll() is None and not guest.eof,
                    f'QEMU exited before explicit archive rejection: {transcript[-2500:]}')
            require(time.monotonic() - start < timeout,
                    f'no bounded archive rejection for {case.name}: {transcript[-2500:]}')
            if re.search(r'^(?:USER FAULT\b|OOM:|KERNEL EXCEPTION\b|(?:KERNEL )?PANIC\b)[^\n]*\n',
                         transcript, re.M):
                raise TestFailure('unexpected failure instead of archive rejection: ' + transcript[-2500:])
            guest.receive(0.05)
        # The expected panic halts the guest. We deliberately terminate only
        # this owned QEMU process afterwards; an emulator exit is not the proof.
    finally:
        guest.close()
        transcript = normalized(bytes(guest.transcript))
        log.write(transcript)
        log.flush()
    check_transcript(case, transcript)
    print(f'PASS boot archive {case.name}: explicit rejection before userland '
          f'({time.monotonic() - start:.2f}s)', flush=True)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel', nargs='?', type=Path, default=ROOT / 'build/kernel.elf')
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--timeout', type=float, default=10.0, help='maximum seconds per malformed boot')
    parser.add_argument('--log', type=Path, default=ROOT / 'build/boot-archive-uart.log')
    args = parser.parse_args()
    require(args.timeout > 0, 'timeout must be positive')
    kernel = args.kernel.resolve()
    require(kernel.is_file(), 'missing kernel')
    qemu = shutil.which(args.qemu)
    require(qemu is not None, 'missing QEMU')
    temporary_parent = ROOT / 'build/testtemp'
    temporary_parent.mkdir(parents=True, exist_ok=True)
    require(',' not in str(temporary_parent.resolve()), 'QEMU loader path must not contain commas')
    args.log.parent.mkdir(parents=True, exist_ok=True)
    kernel_hash = digest(kernel)
    print('BOOT ARCHIVE KERNEL SHA256 ' + kernel_hash, flush=True)
    with args.log.open('w') as log, tempfile.TemporaryDirectory(
            prefix='boot-archive-', dir=temporary_parent) as directory:
        log.write('Kernel SHA256: ' + kernel_hash + '\n')
        for case in cases():
            run_case(case, kernel, qemu, args.timeout, Path(directory).resolve(), log)
    require(digest(kernel) == kernel_hash, 'kernel changed while negative archive cases were running')
    print('ALL BOOT ARCHIVE REJECTION TESTS PASSED', flush=True)
    return 0


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (TestFailure, OSError, ValueError) as error:
        print('FAIL: ' + str(error), file=sys.stderr, flush=True)
        raise SystemExit(1)
