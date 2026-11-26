#!/usr/bin/env python3
"""Run actual KF6 caches, Qt/ICU timezone lookup and an unconnected libpulse client.

The AArch64 guest loads the actual upstream Qt/KCoreAddons/ICU/libpulse libraries. Each
mode must perform its real operations, exit successfully, and release its pages,
files, mappings and process state. No host library or replacement service runs.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path
import re
import shutil
import sys

from test_desktop import DesktopGuest, unexpected_kernel_events
from test_dynamic import used_pages
from test_qemu import TestFailure, free_bytes, normalized, require

ROOT = Path(__file__).resolve().parent.parent
MARKERS = {
    'file': 'PASS CACHE real upstream file-backed cache shares insert/find data and survives final mapping close',
    'anonymous': 'PASS CACHE real upstream anonymous fallback exceeds 16 MiB and retains independent insert/find data',
    'timezone': 'PASS ICU real upstream timezone resource data provides Tokyo and Japan Standard Time in English',
    'pulse': 'PASS PULSE real upstream unconnected client survives private memory and unsupported priority inheritance fallbacks with dispatch and cleanup',
}
BEGIN_MARKERS = {
    mode: f'KAMOME_CACHE_PROBE_BEGIN mode={mode} Qt=6.8.3 payload=16777216'
    for mode in ('file', 'anonymous')
} | {'timezone': 'KAMOME_CACHE_PROBE_BEGIN mode=timezone Qt=6.8.3 ICU=76.1',
     'pulse': 'KAMOME_CACHE_PROBE_BEGIN mode=pulse Qt=6.8.3 PulseAudio=17.0.0'}
TIMEZONE_NAMES = 'KAMOME_ICU_TIMEZONE_NAMES locale=en zone=Asia/Tokyo city=Tokyo standard=Japan Standard Time'
QT_SYSTEM_TIMEZONE_RESULT = (
    'KAMOME_QT_SYSTEM_TIMEZONE tz_env=unset id=Etc/UTC zone_id=Etc/UTC zone_valid=1 '
    'current_valid=1 current_offset=0 converted_valid=1 converted_offset=0 '
    'epoch_valid=1 epoch_offset=0 epoch_seconds=0 '
    'local_epoch_valid=1 local_epoch_offset=0 local_epoch_seconds=0'
)
QT_SYSTEM_TIMEZONE_PASS = 'PASS QT real default system timezone is Etc/UTC with valid current and epoch dates and zero UTC offsets'
PULSE_FALLBACK_MESSAGES = (
    'ftruncate() failed: File too large',
    'Failed to allocate shared memory pool. Falling back to a normal private one.',
    'Using private memory pool with 1024 slots of size',
)


def system_timezone_evidence(output: str) -> dict:
    results = re.findall(r'^KAMOME_QT_SYSTEM_TIMEZONE[^\n]*$', output, re.M)
    require(results == [QT_SYSTEM_TIMEZONE_RESULT],
            'actual Qt system zone or current/epoch date conversion is missing, duplicated or invalid')
    require(output.splitlines().count(QT_SYSTEM_TIMEZONE_PASS) == 1,
            'actual Qt default timezone checks did not complete exactly once')
    return {'id': 'Etc/UTC', 'zone_id': 'Etc/UTC', 'tz_environment': 'unset', 'zone_valid': True,
            'current_valid': True, 'current_offset_seconds': 0,
            'converted_valid': True, 'converted_offset_seconds': 0,
            'epoch_valid': True, 'epoch_offset_seconds': 0, 'epoch_seconds': 0,
            'local_epoch_valid': True, 'local_epoch_offset_seconds': 0, 'local_epoch_seconds': 0}


def pulse_client_evidence(output: str) -> dict:
    require(all(message in output for message in PULSE_FALLBACK_MESSAGES),
            'actual libpulse did not report its shared-pool failure and private-pool fallback')
    clients = re.findall(r'^KAMOME_PULSE_CLIENT state=(\d+) tile_bytes=(\d+) dispatched=(\d+)\s*$',
                         output, re.M)
    require(len(clients) == 1, 'missing or duplicate actual libpulse client results')
    state, tile, dispatched = map(int, clients[0])
    require(state == 0 and 4 <= tile < 65536 and tile % 4 == 0 and dispatched == 1,
            'actual libpulse state, memory tile or mainloop dispatch is invalid')
    return {'state': 'unconnected', 'tile_bytes': tile, 'dispatched_events': dispatched,
            'shared_pool_failure': 'EFBIG', 'private_pool_bytes': 67108864}


def recovery_summary(mode: str, cycle: int) -> str:
    operation = {'timezone': 'actual Qt default UTC and ICU timezone resource lookup',
                 'pulse': 'actual libpulse client fallback and dispatch'}.get(mode, 'actual insert/find')
    return f'PASS CACHE mode={mode} {operation} and exact pages/heap/process recovery, cycle={cycle}'


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kernel', nargs='?', type=Path, default=ROOT / 'build/kernel.elf')
    parser.add_argument('--archive', type=Path, default=ROOT / 'build/desktop/runtime.kar')
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--timeout', type=float, default=90)
    parser.add_argument('--cycles', type=int, default=2)
    parser.add_argument('--log', type=Path, default=ROOT / 'build/cache-uart.log')
    args = parser.parse_args()
    require(args.timeout > 0 and args.cycles > 0, 'timeout and cycles must be positive')
    require(args.kernel.is_file() and args.archive.is_file(), 'kernel or desktop runtime archive is missing')
    require(',' not in str(args.archive.resolve()), 'QEMU loader archive path cannot contain a comma')
    qemu = shutil.which(args.qemu)
    require(qemu is not None, 'QEMU executable is missing')
    args.log.parent.mkdir(parents=True, exist_ok=True)
    args.log.write_text('', encoding='utf-8')
    guest = DesktopGuest([
        qemu, '-machine', 'virt,secure=off,virtualization=off,gic-version=2',
        '-cpu', 'cortex-a53', '-m', '3072M', '-smp', '1', '-display', 'none',
        '-monitor', 'none', '-serial', 'stdio', '-nic', 'none',
        '-global', 'virtio-mmio.force-legacy=false', '-device', 'virtio-rng-device',
        '-append', 'kamome.rescue=1 kamome.desktop=1', '-kernel', str(args.kernel.resolve()),
        '-device', f'loader,file={args.archive.resolve()},addr=0xc0000000,force-raw=on',
    ], b'kamome> ', args.timeout)
    guest.live_log = args.log
    try:
        boot = guest.expect()
        require('Kamome 0.5' in boot and 'SELFTEST PASS' in boot,
                'real kernel/rescue boot selftests did not complete')
        # Retain actual node usage for the complete desktop/MIME archive budget.
        guest.command('vfs')
        baseline_pages = used_pages(guest.command('vm'))
        baseline_heap = free_bytes(guest.command('mem'))
        for cycle in range(args.cycles):
            for mode, marker in MARKERS.items():
                output = guest.command('run /usr/bin/kamome-cache-probe --' + mode)
                require('KAMOME_CACHE_PROBE_FAIL' not in output,
                        f'upstream cache mode={mode} failed: {output[-6000:]}')
                require(not unexpected_kernel_events(output),
                        f'upstream cache mode={mode} triggered a kernel fault/OOM: {output[-6000:]}')
                require(BEGIN_MARKERS[mode] in output.splitlines(),
                        'the pinned real upstream probe did not begin the requested mode')
                require(marker in output.splitlines(),
                        f'missing actual upstream operations for mode={mode}: {output[-5000:]}')
                if mode == 'timezone':
                    system_timezone_evidence(output)
                    require(TIMEZONE_NAMES in output.splitlines(),
                            'the real ICU timezone resource query did not return its expected names')
                elif mode == 'pulse':
                    pulse_client_evidence(output)
                require(f'KAMOME_CACHE_PROBE_EXIT mode={mode} status=0' in output.splitlines()
                        and re.search(r'(?m)^process \d+ exited status=0\s*$', output) is not None,
                        'real upstream cache process did not return status zero')
                guest.command('sleep 20')
                pages = used_pages(guest.command('vm'))
                heap = free_bytes(guest.command('mem'))
                require(pages == baseline_pages,
                        f'cache mode={mode} leaked mapped/physical pages: {pages} != {baseline_pages}')
                require(heap == baseline_heap,
                        f'cache mode={mode} leaked kernel memory or filesystem state: {heap} != {baseline_heap}')
                processes = guest.command('processes')
                require(re.search(r'(?m)^\d+ \d+ (?:live|stopped|zombie) ', processes) is None,
                        f'cache mode={mode} left a live task or unreaped process')
                print(recovery_summary(mode, cycle + 1), flush=True)
        guest.send(b'shutdown\n')
        require(guest.wait_exit() == 0, 'real QEMU guest did not power off with status zero')
    finally:
        guest.close()
        uart = normalized(bytes(guest.transcript))
        args.log.write_text(uart, encoding='utf-8')
        events = unexpected_kernel_events(uart)
        require(not events, f'unexpected kernel diagnostics in the complete final UART: {events!r}')
    print('ALL KDE CACHE TESTS PASSED', flush=True)
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (TestFailure, OSError, ValueError) as error:
        print(f'FAIL: {error}', file=sys.stderr)
        sys.exit(1)
