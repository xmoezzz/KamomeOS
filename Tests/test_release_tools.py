#!/usr/bin/env python3
"""Test release rejection paths without running QEMU or creating release evidence."""
from __future__ import annotations

import copy
import hashlib
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / 'scripts'))
import verify_release as release
import package_release as package


# Actual native summary formats; these are parsing fixtures, never guest evidence.
NATIVE_SUMMARIES = {
    'vfs-host': (10580, 'PASS memory layout profile=normal pool_pages=262144 permanent_pages=1027\n'
                 'PASS VFS/TTY/IPC native: 5289 assertions; shared OFDs, namespace lifetime, '
                 'pipes, terminal discipline, UNIX streams, SCM_RIGHTS cycles, eventfd, epoll, ABI layout, '
                 'bounds, allocation rollback; 4809024 persistent metadata bytes\n'
                 'PASS memory layout profile=desktop pool_pages=262144 permanent_pages=1027\n'
                 'PASS VFS/TTY/IPC native: 5291 assertions; shared OFDs, namespace lifetime, '
                 'pipes, terminal discipline, UNIX streams, SCM_RIGHTS cycles, eventfd, epoll, ABI layout, '
                 'bounds, allocation rollback; 4809024 persistent metadata bytes'),
    'heap-host': (14, 'PASS production heap regression: 14 assertions'),
    'entropy-host': (37, 'PASS entropy native: 37 checks; exact exec tuples, fragmented DMA, EAGAIN, '
                     'interleaved readers and used-ring wrap'),
    'cgroups-host': (551, 'cgroup devices regression: 551 assertions passed'),
    'namespaces-host': (1154, 'PASS 1154 PID/UTS/network/IPC hierarchy, identities, transactional creation, '
                         'joined domains and reclamation checks'),
    'procfiles-host': (85, 'PASS 85 dynamic proc/sysinfo format, bounds, maps, clocks, mounts and membership checks'),
}


def docker_record() -> dict:
    # An in-memory schema fixture, never saved as an actual guest result.
    return {
        'kernel_sha256': 'unit-test-kernel', 'requested_phase': 'container',
        'container_passed': True, 'result': 'bounded_container_smoke_passed',
        'unexpected_kernel_events': [],
        'phases': {name: {'status': 'passed'} for name in release.DOCKER_PHASES},
        'scope': {'storage': 'vfs', 'network': 'none', 'cgroups': 'v1 devices'},
    }


def release_record() -> dict:
    commands = release.gate_commands('qemu-for-schema-test', 'python-for-schema-test')
    return {
        'schema': release.REPORT_SCHEMA, 'version': release.VERSION,
        'passed': True, 'inputs_unchanged': True, 'build_inputs_unchanged': True,
        'configuration': {'qemu': 'qemu-for-schema-test', 'python': 'python-for-schema-test',
                          'environment': {name: None for name in release.TOOL_ENVIRONMENT}},
        'results': {name: {'returncode': 0, 'command': command,
                           'result': f'build/{name}-results.txt'} for name, command in commands.items()},
        'evidence_sha256': {name: 'unit-test-only' for name in release.evidence_paths()},
    }


def small_elf(path: Path, payload: bytes) -> None:
    """A nonexecuted ELF fixture with real section/symbol-delimited payload bytes."""
    base = 0x40210000
    payload_offset = 64
    symbol_offset = (payload_offset + len(payload) + 7) & ~7
    strings = b'\0unit_start\0unit_end\0'
    string_offset = symbol_offset + 72
    section_offset = (string_offset + len(strings) + 7) & ~7
    data = bytearray(section_offset + 4 * 64)
    ident = b'\x7fELF\x02\x01\x01' + bytes(9)
    struct.pack_into('<16sHHIQQQIHHHHHH', data, 0,
                     ident, 2, 183, 1, 0, 0, section_offset, 0, 64, 0, 0, 64, 4, 0)
    data[payload_offset:payload_offset + len(payload)] = payload
    data[string_offset:string_offset + len(strings)] = strings
    struct.pack_into('<IBBHQQ', data, symbol_offset + 24, 1, 16, 0, 1, base, 0)
    struct.pack_into('<IBBHQQ', data, symbol_offset + 48, 12, 16, 0, 1, base + len(payload), 0)
    struct.pack_into('<IIQQQQIIQQ', data, section_offset + 64,
                     0, 1, 2, base, payload_offset, len(payload), 0, 0, 1, 0)
    struct.pack_into('<IIQQQQIIQQ', data, section_offset + 128,
                     0, 2, 0, 0, symbol_offset, 72, 3, 1, 8, 24)
    struct.pack_into('<IIQQQQIIQQ', data, section_offset + 192,
                     0, 3, 0, 0, string_offset, len(strings), 0, 0, 1, 0)
    path.write_bytes(data)


def dbus_record() -> dict:
    return {'schema': 1, 'kernel_sha256': 'test-kernel', 'archive_sha256': 'test-archive',
            'upstream_dbus_version': '1.16.2', 'cycles': 2, 'session_passed': True,
            'result': 'upstream_session_bus_passed', 'unexpected_kernel_events': [],
            'phases': {name: {'status': 'passed'} for name in (
                'normal-init', 'upstream-version', *(f'cycle-{cycle}:{phase}' for cycle in (1, 2)
                for phase in ('start', 'authentication', 'client-credentials', 'shutdown')), 'init-poweroff')}}


def cache_fixture(pool_pages: int = 262144) -> tuple[str, str]:
    """Nonexecuted parser text, never written to actual cache acceptance files."""
    resources = (f'mmu: page_size=4096 pool_pages={pool_pages} used_pages=514 free_pages={pool_pages - 514}\n'
                 'heap: used=209014960 free=59420496 total=268435456 blocks=463 requested=208986716\n')
    text, summaries = resources, []
    modes = ('file', 'anonymous', 'timezone', 'pulse')
    for index, mode in enumerate(modes * 2, 1):
        names = (release.CACHE_SYSTEM_TIMEZONE_RESULT + '\n' + release.CACHE_SYSTEM_TIMEZONE_PASS + '\n'
                 + release.CACHE_TIMEZONE_NAMES + '\n') if mode == 'timezone' else ''
        if mode == 'pulse':
            names = ('ftruncate() failed: File too large\n'
                     'Failed to allocate shared memory pool. Falling back to a normal private one.\n'
                     'Using private memory pool with 1024 slots of size 64.0 KiB each, total size is 64.0 MiB\n'
                     'KAMOME_PULSE_CLIENT state=0 tile_bytes=65472 dispatched=1\n')
        text += (f'kamome> run /usr/bin/kamome-cache-probe --{mode}\n'
                 f'{release.CACHE_BEGIN_MARKERS[mode]}\n'
                 f'{names}{release.CACHE_MARKERS[mode]}\n'
                 f'KAMOME_CACHE_PROBE_EXIT mode={mode} status=0\n'
                 f'process {index} exited status=0\n'
                 f'{resources}kamome> processes\nPID PPID STATE ROOT\n')
        summaries.append(release.cache_recovery_summary(mode, (index - 1) // len(modes) + 1))
    return (text + 'kamome> shutdown\nshutting down\n',
            '\n'.join((*summaries, 'ALL KDE CACHE TESTS PASSED')) + '\n')


def mmap_archive_fixture() -> tuple[str, str]:
    """Nonexecuted expected-fault parser input, not a real hardware test result."""
    text = 'Desktop archive: installed 4 entries, 4096 bytes of immutable guest data\n'
    summaries = []
    for cycle in (1, 2):
        text += 'kamome> run /bin/mmap-test --archive-boundary\n'
        for offset, address in enumerate((0xc0000000, 0xfffff000)):
            pid = cycle * 10 + offset
            text += (f'MMAP ARCHIVE EXPECT_FAULT pid={pid} address=0x{address:016x}\n'
                     f'USER FAULT pid={pid} ESR=0x000000009200000d FAR=0x{address:016x}\n')
        text += '\n'.join(release.MMAP_ARCHIVE_MARKERS) + f'\nprocess {cycle} exited status=0\n'
        text += 'kamome> sleep 20\n'
        summaries += [f'PASS shared mappings, seals, faults, OOM rollback and exact resource recovery, cycle {cycle}',
                      f'PASS archive endpoints, exact permission faults and resource recovery, cycle {cycle}']
    return text, '\n'.join((*summaries, 'ALL MMAP TESTS PASSED')) + '\n'


def session_fixture(mode: str) -> tuple[str, str]:
    """Nonexecuted parser text, never saved as real guest evidence."""
    pids = {'wrapper': 4, 'compositor': 8, 'client': 17}
    if mode == 'kwin':
        pids.update(kwin=11, dbus=9)
    text = f'KAMOME_DESKTOP_SESSION_START mode={mode} pid=4 state=/tmp/kamome-kde-4\n'
    text += ''.join(f'DESKTOP_SAVED_PID:{role}:{pid}\n' for role, pid in pids.items())
    for role in ('kwin', 'compositor', 'dbus') if mode == 'kwin' else ('client', 'compositor'):
        text += f'\x1b[?25h\x00KAMOME_DESKTOP_REAP role={role} pid={pids[role]} status=0\n'
    if mode == 'kwin':
        text += 'KAMOME_KWIN_READY pid=11 version=6.3.6\n'
    text += (f'KAMOME_DESKTOP_SESSION_EXIT mode={mode} status=0\n'
             'KAMOME_QT_EXIT:0\nQT_SHELL_STATUS:0\nDESKTOP_EXIT_STATUS:0\n'
             'DESKTOP_CHECK_STATUS:0\nDESKTOP_CHECK_STATUS:0\n')
    output = (f'PASS {mode} wrapper reaps its actual session processes and records exit status zero\n'
              f'ALL QT DESKTOP PREREQUISITE TESTS PASSED session={mode}\n')
    return text, output


def plasma_record() -> dict:
    """In-memory acceptance schema fixture, never a claimed Plasma run."""
    return {
        'schema': 1, 'kernel_sha256': 'test-kernel', 'archive_sha256': 'test-archive',
        'result': 'passed', 'session_passed': True, 'unexpected_kernel_events': [], 'unexpected_desktop_errors': [],
        'expected_kwin_version': '6.3.6', 'expected_plasma_version': '6.3.6',
        'phases': {phase: 'passed' for phase in release.PLASMA_PHASES},
        'processes': {'wrapper': 4, 'compositor': 8, 'dbus': 9, 'kwin': 11, 'client': 17},
        'process_inventory': {'baseline': [1, 2], 'final': [1, 2], 'remaining': [], 'missing': []},
        'activitymanager_cleanup': {'state': 'normal-quit-and-absent', 'owner': ':1.24', 'pid': 23,
                                    'executable': '/usr/lib/libexec/kactivitymanagerd', 'request_status': 0,
                                    'process_absent': True, 'activated_for_cleanup': False},
        'kded_cleanup': {'state': 'normal-quit-and-absent', 'owner': ':1.26', 'pid': 24,
                         'executable': '/usr/bin/kded6', 'request_status': 0,
                         'process_absent': True, 'activated_for_cleanup': False},
        'kwin_support_information': 'KWin version: 6.3.6\\nOperation Mode: Wayland\\n',
        'plasma_state': {'version': '6.3.6', 'screens': [[0, 0, 1024, 768]],
                         'desktops': [{'id': 1, 'type': 'org.kde.desktopcontainment'}],
                         'panels': [{'id': 2, 'widgets': [{'id': 3, 'type': 'org.kde.plasma.kickoff'}]}]},
        'comparison_region': [0, 0, 1024, 720], 'desktop_colors': 32,
        'desktop_render': {'ready': True, 'region': [0, 0, 1024, 720], 'pixels': 737280,
                           'colors': 32, 'dominant_pixels': 23040, 'near_black_pixels': 0},
        'launcher': {'panel_id': 2, 'applet_id': 3, 'applet_type': 'org.kde.plasma.kickoff',
                     'required_open_pixels': 14745, 'maximum_open_pixels': 722534,
                     'open_changed_pixels': 20000, 'closed_changed_pixels': 0},
        'screenshots': {name: {'path': path, 'sha256': 'a' * 64} for name, path in
                        zip(('desktop', 'launcher', 'closed'), release.DESKTOP_SCREENSHOT_GROUPS['plasma'])},
    }


def plasma_inventory(label: str, pids: list[int]) -> str:
    return (f'PLASMA_PROCESS_SET_BEGIN:{label}\n'
            + ''.join(f'PLASMA_PROCESS_SET:{label}:{pid}\n' for pid in pids)
            + f'PLASMA_PROCESS_SET_END:{label}\n')


def plasma_uart(record: dict) -> str:
    """Synthetic parser input kept in memory, never actual Plasma evidence."""
    pids = record['processes']
    services = [('activitymanager', record['activitymanager_cleanup']), ('kded', record['kded_cleanup'])]
    text = plasma_inventory('before', record['process_inventory']['baseline'])
    text += (f'KAMOME_DESKTOP_SESSION_START mode=plasma pid={pids["wrapper"]} '
             f'state=/tmp/kamome-kde-{pids["wrapper"]}\n')
    text += ''.join(f'PLASMA_ROLE:{role}:{pid}\n' for role, pid in pids.items())
    text += f'KAMOME_DESKTOP_REAP role=kwin pid={pids["kwin"]} status=143\n'
    for role, service in services:
        if service['state'] == 'no-owner-and-no-process':
            text += f'KAMOME_DESKTOP_SERVICE_ABSENT role={role} reason=no-owner-and-no-process\n'
        else:
            identity = f'role={role} owner={service["owner"]} pid={service["pid"]}'
            text += (f'KAMOME_DESKTOP_SERVICE {identity}\n'
                     f'KAMOME_DESKTOP_SERVICE_QUIT {identity} request_status=0\n'
                     f'KAMOME_DESKTOP_SERVICE_GONE {identity}\n')
    text += ''.join(f'KAMOME_DESKTOP_REAP role={role} pid={pids[role]} status=143\n'
                    for role in ('compositor', 'dbus'))
    for role, service in services:
        if service['state'] != 'no-owner-and-no-process':
            text += f'lrwxrwxrwx 1 0 0 34 Nov 25 00:00 /proc/{service["pid"]}/exe -> {service["executable"]}\n'
    text += 'PLASMA_WRAPPER_STATUS:0\nKAMOME_DESKTOP_SESSION_EXIT mode=plasma status=0\n'
    return text + plasma_inventory('after', record['process_inventory']['final'])


def small_archive(path: Path, entries: list[tuple]) -> dict:
    """Nonexecuted binary-format fixtures; never written to real build evidence."""
    body = bytearray()
    records = []
    for name, kind, mode, payload, source in entries:
        encoded = name.encode()
        data_at = (32 + len(encoded) + 15) & ~15
        span = (data_at + len(payload) + 15) & ~15
        body.extend(struct.pack('<IIIIQQ', kind, mode, len(encoded), 0, len(payload), span))
        body.extend(encoded)
        body.extend(bytes(data_at - 32 - len(encoded)))
        body.extend(payload)
        body.extend(bytes(span - data_at - len(payload)))
        records.append({'path': name, 'kind': kind, 'mode': mode, 'bytes': len(payload),
                        'sha256': hashlib.sha256(payload).hexdigest(), **({'source': source} if source else {})})
    data = struct.pack('<8sIIQII', b'KAMOMEAR', 1, 32, 32 + len(body), len(entries), 0) + body
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return {'schema': 1, 'profile': 'qt', 'path': release.RUNTIME_ARCHIVE, 'bytes': len(data),
            'sha256': hashlib.sha256(data).hexdigest(), 'files': records,
            'physical_address': '0xc0000000', 'guest_ram_mib': 3072, 'read_only': True}


def runtime_fixture(root: Path) -> tuple[list[tuple], str]:
    payload = b'fixture executable\0'
    relative = 'build/fixture/manifest.json'
    source = root / 'build/fixture/probe'
    source.parent.mkdir(parents=True)
    source.write_bytes(payload)
    (root / relative).write_text(json.dumps({'schema': 1, 'files': {
        '/bin/probe': {'path': 'build/fixture/probe', 'mode': 0o755,
                       'bytes': len(payload), 'sha256': hashlib.sha256(payload).hexdigest()},
        '/bin/alias': {'symlink': 'probe'},
    }}))
    entries = [('/bin', 2, 0o755, b'', None), ('/lib', 2, 0o755, b'', None),
               ('/bin/probe', 1, 0o755, payload, 'build/fixture/probe'),
               ('/lib/runtime.so', 1, 0o755, b'actual upstream bytes', 'build/desktop/sysroot/lib/runtime.so'),
               ('/bin/alias', 3, 0o777, b'probe', None)]
    manifest = small_archive(root / release.RUNTIME_ARCHIVE, entries)
    (root / release.RUNTIME_MANIFEST).write_text(json.dumps(manifest))
    return entries, relative


class ReleaseSafetyTests(unittest.TestCase):
    def test_native_counts_accept_all_actual_suite_summary_formats(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(package, 'ROOT', Path(temporary)):
            directory = Path(temporary) / 'build'
            directory.mkdir()
            self.assertEqual(set(NATIVE_SUMMARIES), {name for name, _ in release.NATIVE_GATES})
            for name, (_, summary) in NATIVE_SUMMARIES.items():
                # Earlier diagnostic counts must not replace the success count.
                (directory / f'{name}-results.txt').write_text(
                    'Diagnostic: 999999 assertions considered\n' + summary + '\n')
            self.assertEqual(package.assertion_counts(),
                             {name: count for name, (count, _) in NATIVE_SUMMARIES.items()})

    def test_native_counts_reject_missing_invalid_or_ambiguous_summaries(self):
        for name, (count, summary) in NATIVE_SUMMARIES.items():
            other = next(value[1] for key, value in NATIVE_SUMMARIES.items() if key != name)
            individual_count = '5289' if name == 'vfs-host' else str(count)
            for text in ('', f'FAIL expected {count} assertions', 'diagnostic: ' + summary,
                         summary.replace(individual_count, '0', 1),
                         summary.replace(individual_count, '-' + individual_count, 1),
                         summary + '\n' + summary, other):
                with self.subTest(suite=name, output=text), self.assertRaises(ValueError):
                    package.native_assertion_count(name, text)
        with self.assertRaisesRegex(ValueError, 'unrecognized'):
            package.native_assertion_count('unknown-host', NATIVE_SUMMARIES['entropy-host'][1])

    def test_vfs_native_count_requires_both_distinct_memory_profiles(self):
        count, summary = NATIVE_SUMMARIES['vfs-host']
        self.assertEqual(package.native_assertion_count('vfs-host', summary), count)
        lines = summary.splitlines()
        invalid = (
            '\n'.join(lines[:2]), '\n'.join(lines[2:]),
            '\n'.join(lines[2:] + lines[:2]), '\n'.join((lines[1], lines[3])),
            summary.replace('profile=desktop', 'profile=normal'),
            summary.replace('pool_pages=262144', 'pool_pages=131072', 1),
            summary.replace('permanent_pages=1027', 'permanent_pages=514', 1),
            summary + '\n' + lines[3],
        )
        for output in invalid:
            with self.subTest(output=output), self.assertRaises(ValueError):
                package.native_assertion_count('vfs-host', output)

    def test_catalog_requires_actual_complete_profiles(self):
        commands = release.gate_commands('qemu')
        self.assertEqual(len(commands), len(set(release.GATE_NAMES)))
        self.assertEqual((len(release.GUEST_GATES), len(release.NATIVE_GATES), len(release.TOOL_GATES)), (37, 6, 1))
        self.assertEqual(len(commands), 44)
        for name in ('linux-memory', 'process-control', 'netlink', 'namespaces', 'filesystem',
                     'devices', 'nsfs', 'proc-tasks', 'mqueue', 'exec', 'seqpacket', 'devpts', 'go', 'docker', 'docker-init'):
            self.assertIn(name, commands)
        docker = commands['docker']
        self.assertEqual(docker[docker.index('--phase') + 1], 'container')
        self.assertNotIn('--allow-blocked', docker)
        self.assertEqual(commands['go'][commands['go'].index('--mode') + 1], 'all')
        self.assertEqual(commands['mmap'][commands['mmap'].index('--archive') + 1], release.RUNTIME_ARCHIVE)
        self.assertEqual(commands['mmap'][commands['mmap'].index('--cycles') + 1], '2')
        self.assertNotIn('mmap', release.DESKTOP_GATES)
        self.assertEqual(commands['filesystem'][1:], [
            'Tests/test_filesystem.py', 'build/kernel.elf', '--qemu', 'qemu',
            '--timeout', '120', '--log', 'build/filesystem-uart.log',
            '--archive', release.RUNTIME_ARCHIVE, '--cycles', '2'])
        self.assertNotIn('filesystem', release.DESKTOP_GATES)
        self.assertIn('container-lifecycle', release.DOCKER_PHASES)
        self.assertEqual(commands['entropy-host'], ['bash', 'Tests/host_entropy/run.sh'])
        self.assertEqual(commands['docker-init'][1:], [
            'Tests/test_docker_init.py', 'build/kernel.elf', '--qemu', 'qemu',
            '--timeout', '180', '--log', 'build/docker-init-uart.log'])
        for name in release.DESKTOP_GATES:
            command = commands[name]
            self.assertEqual(command[command.index('--archive') + 1], release.RUNTIME_ARCHIVE)
            if name in ('dynamic', 'graphics', 'dbus', 'cache'):
                self.assertEqual(command[command.index('--cycles') + 1], '2')
        self.assertEqual(commands['cache'][1:], [
            'Tests/test_cache.py', 'build/kernel.elf', '--qemu', 'qemu',
            '--timeout', '90', '--log', 'build/cache-uart.log',
            '--archive', release.RUNTIME_ARCHIVE, '--cycles', '2'])
        self.assertNotIn('cache', release.DESKTOP_SCREENSHOT_GROUPS)
        for path in ('build/cache-results.txt', 'build/cache-uart.log'):
            self.assertIn(path, release.evidence_paths())
        self.assertEqual(commands['desktop'][commands['desktop'].index('--session') + 1], 'qt')
        self.assertEqual(commands['compositor'][commands['compositor'].index('--session') + 1], 'wayland')
        self.assertEqual(commands['kwin'][commands['kwin'].index('--session') + 1], 'kwin')
        for name in ('desktop', 'compositor', 'kwin'):
            self.assertEqual(commands[name][commands[name].index('--screenshot') + 1], release.DESKTOP_SCREENSHOT_GROUPS[name][0])
            self.assertEqual(commands[name][commands[name].index('--input-screenshot') + 1], release.DESKTOP_SCREENSHOT_GROUPS[name][1])
            self.assertEqual(commands[name][commands[name].index('--log') + 1], f'build/{name}-uart.log')
            self.assertEqual(commands[name][commands[name].index('--timeout') + 1], '180')
        self.assertIn('plasma', release.DESKTOP_GATES)
        self.assertEqual(commands['plasma'][1:], [
            'Tests/test_plasma.py', 'build/kernel.elf', '--qemu', 'qemu',
            '--timeout', '180', '--log', 'build/plasma-uart.log',
            '--archive', release.RUNTIME_ARCHIVE, '--report', release.PLASMA_REPORT,
            '--screenshot', release.DESKTOP_SCREENSHOT_GROUPS['plasma'][0]])
        for path in ('build/plasma-results.txt', 'build/plasma-uart.log', release.PLASMA_REPORT,
                     *release.DESKTOP_SCREENSHOT_GROUPS['plasma']):
            self.assertIn(path, release.evidence_paths())
        self.assertEqual(commands['dbus'][commands['dbus'].index('--report') + 1], release.DBUS_REPORT)
        self.assertEqual(commands['boot-archive'][commands['boot-archive'].index('--timeout') + 1], '10')
        self.assertIn('build/boot-archive-uart.log', release.evidence_paths())
        for path in (*release.DESKTOP_SCREENSHOTS, release.DBUS_REPORT):
            self.assertIn(path, release.evidence_paths())

    def test_partial_docker_results_and_wrong_kernel_are_rejected(self):
        release.validate_docker_report(docker_record(), 'unit-test-kernel')
        for key, value in (('container_passed', False), ('requested_phase', 'daemon'),
                           ('result', 'requested_version_checks_passed'), ('kernel_sha256', 'old-kernel')):
            record = docker_record()
            record[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.validate_docker_report(record, 'unit-test-kernel')
        for phase in release.DOCKER_PHASES:
            record = docker_record()
            del record['phases'][phase]
            with self.subTest(missing=phase), self.assertRaises(ValueError):
                release.validate_docker_report(record, 'unit-test-kernel')
        record = docker_record()
        record['phases']['container-lifecycle']['status'] = 'blocked'
        with self.assertRaises(ValueError):
            release.validate_docker_report(record, 'unit-test-kernel')

    def test_successful_lifecycle_with_unchecked_or_faulted_helpers_is_rejected(self):
        # The original bring-up run completed all CLI phases despite a runc
        # cleanup helper fault. Phase success alone must never publish it.
        missing = docker_record()
        del missing['unexpected_kernel_events']
        with self.assertRaisesRegex(ValueError, 'unexpected kernel events'):
            release.validate_docker_report(missing, 'unit-test-kernel')
        for events in (None, False, 0, '', {}, '[]',
                       ['USER FAULT pid=366 FAR=0x0000000000000000'],
                       ['OOM: terminating pid=28 resident_pages=33371'],
                       ['PANIC: invalid physical page']):
            record = docker_record()
            record['unexpected_kernel_events'] = events
            with self.subTest(events=events), self.assertRaisesRegex(ValueError, 'unexpected kernel events'):
                release.validate_docker_report(record, 'unit-test-kernel')
        release.validate_docker_report(docker_record(), 'unit-test-kernel')

    def test_final_uart_faults_override_a_clean_pre_shutdown_report(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'build').mkdir()
            (root / release.DOCKER_REPORT).write_text(json.dumps(docker_record()))
            uart = root / release.DOCKER_UART
            clean = 'SELFTEST PASS\nservice log mentions USER FAULT as text\nPASS lifecycle\n'
            uart.write_text(clean)
            release.validate_docker_evidence('unit-test-kernel')
            for event in ('USER FAULT pid=366 FAR=0x0000000000000000',
                          'OOM: terminating pid=28 resident_pages=33371',
                          'PANIC: invalid physical page', 'KERNEL PANIC: allocation error',
                          'KERNEL EXCEPTION: unexpected fault'):
                uart.write_text(clean + 'stopping daemon\n' + event + '\n')
                with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'UART contains'):
                    release.validate_docker_evidence('unit-test-kernel')
            uart.unlink()
            with self.assertRaises(FileNotFoundError):
                release.validate_docker_evidence('unit-test-kernel')

    def test_interleaved_kernel_events_reject_all_fault_free_profiles_without_rewriting_uart(self):
        # The first real Plasma fault was appended to an echoed command before
        # its newline. Anchored-only checks miss this exact UART behavior.
        faults = (
            'cat /tmp/kamome-kde-4/probe-script.USER FAULT pid=66 ESR=0x0000000092000006 FAR=0x0000000000000000 PC=0x0000000110f123c0\n',
            '/ # echo statusOOM: terminating pid=33 resident_pages=87888 allocator=pages request_bytes=4096\n',
            'echo cleanup\x1b[?25h\x00KERNEL PANIC: allocation error\n',
            '/ # cat logKERNEL EXCEPTION: unexpected fault\n',
        )
        for name in ('docker', 'dbus', 'desktop'):
            with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
                root = Path(temporary)
                (root / 'build').mkdir()
                if name == 'docker':
                    (root / release.DOCKER_REPORT).write_text(json.dumps(docker_record()))
                    validate = lambda: release.validate_docker_evidence('unit-test-kernel')
                else:
                    summary = 'ALL UPSTREAM DBUS SESSION TESTS PASSED' if name == 'dbus' \
                        else 'ALL QT DESKTOP PREREQUISITE TESTS PASSED session=qt'
                    (root / f'build/{name}-results.txt').write_text(summary + '\n')
                    if name == 'dbus':
                        (root / release.DBUS_REPORT).write_text(json.dumps(dbus_record()))
                    for screenshot in release.DESKTOP_SCREENSHOT_GROUPS.get(name, ()):
                        (root / screenshot).write_bytes(b'P6\n1024 768\n255\n' + bytes(1024 * 768 * 3))
                    validate = lambda: release.validate_desktop_evidence(name, 'test-kernel', 'test-archive')
                uart = root / f'build/{name}-uart.log'
                clean = b'service log mentions USER FAULT as ordinary text\nclean shutdown\n'
                uart.write_bytes(clean)
                validate()
                for fault in faults:
                    raw = clean + fault.encode()
                    uart.write_bytes(raw)
                    with self.subTest(profile=name, fault=fault), self.assertRaisesRegex(ValueError, 'UART contains'):
                        validate()
                    self.assertEqual(uart.read_bytes(), raw)

    def test_old_reports_missing_gates_and_changed_inputs_are_rejected(self):
        release.validate_report_structure(release_record())
        for key, value in (('schema', 1), ('passed', False), ('inputs_unchanged', False),
                           ('build_inputs_unchanged', False)):
            record = release_record()
            record[key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                release.validate_report_structure(record)
        for name in release.GATE_NAMES:
            record = release_record()
            del record['results'][name]
            with self.subTest(missing=name), self.assertRaises(ValueError):
                release.validate_report_structure(record)

    def test_blocked_exit_and_weaker_commands_cannot_publish(self):
        for value in (1, 77, 124):
            record = release_record()
            record['results']['docker']['returncode'] = value
            with self.subTest(returncode=value), self.assertRaises(ValueError):
                release.validate_report_structure(record)
        for weaker in ('--allow-blocked', '--core-only'):
            record = release_record()
            record['results']['docker']['command'].append(weaker)
            with self.assertRaises(ValueError):
                release.validate_report_structure(record)
        for omission in ('desktop-profile', 'second-cycle'):
            record = release_record()
            command = record['results']['filesystem']['command']
            if omission == 'desktop-profile':
                position = command.index('--archive')
                del command[position:position + 2]
            else:
                command[command.index('--cycles') + 1] = '1'
            with self.subTest(filesystem=omission), self.assertRaisesRegex(ValueError, 'filesystem'):
                release.validate_report_structure(record)
        for path in (release.DOCKER_REPORT, release.PLASMA_REPORT, *release.DESKTOP_SCREENSHOT_GROUPS['plasma']):
            record = release_record()
            del record['evidence_sha256'][path]
            with self.subTest(missing=path), self.assertRaises(ValueError):
                release.validate_report_structure(record)
        for status in (1, 77, 124):
            record = release_record()
            record['results']['plasma']['returncode'] = status
            with self.subTest(plasma_status=status), self.assertRaises(ValueError):
                release.validate_report_structure(record)

    def test_embedding_verifies_actual_kernel_bytes(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'User').mkdir()
            payload = b'actual embedded payload\x00\xff'
            source = root / 'User/payload.bin'
            source.write_bytes(payload)
            kernel = root / 'kernel.elf'
            small_elf(kernel, payload)
            records = release.embedded_images(kernel, {'unit': 'User/payload.bin'})
            self.assertEqual(records['unit']['sha256'], hashlib.sha256(payload).hexdigest())
            self.assertEqual(records['unit']['bytes'], len(payload))
            source.write_bytes(b'stale source changed after linking')
            with self.assertRaisesRegex(ValueError, 'stale'):
                release.embedded_images(kernel, {'unit': 'User/payload.bin'})
            with self.assertRaisesRegex(ValueError, 'lacks'):
                release.embedded_images(kernel, {'missing': 'User/payload.bin'})

    def test_receipt_must_match_compiled_sources_and_kernel(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)), \
                patch.object(release, 'swift_sources', return_value={'Sources/A.swift': 'compiled'}), \
                patch.object(release, 'compilation_inputs', return_value={'Arch/boot.S': 'boot'}):
            directory = Path(temporary) / 'build'
            directory.mkdir()
            path = directory / 'build-receipt.json'
            with self.assertRaisesRegex(ValueError, 'missing build receipt'):
                release.validate_build_receipt('kernel')
            receipt = {'schema': 1, 'method': 'frozen-source-snapshot', 'kernel_sha256': 'kernel',
                       'compiled_sources_sha256': {'Sources/A.swift': 'compiled'},
                       'compilation_inputs_sha256': {'Arch/boot.S': 'boot'}}
            path.write_text(json.dumps(receipt))
            release.validate_build_receipt('kernel')
            for key, value in (('kernel_sha256', 'earlier-kernel'),
                               ('compiled_sources_sha256', {'Sources/A.swift': 'uncompiled-edit'}),
                               ('compilation_inputs_sha256', {'Arch/boot.S': 'changed-bootstrap'})):
                changed = copy.deepcopy(receipt)
                changed[key] = value
                path.write_text(json.dumps(changed))
                with self.subTest(key=key), self.assertRaises(ValueError):
                    release.validate_build_receipt('kernel')

    def test_evidence_paths_cannot_escape_project(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            for path in ('../outside', '/tmp/outside', 'build/../../outside'):
                with self.subTest(path=path), self.assertRaises(ValueError):
                    release.project_path(path)
            self.assertEqual(release.project_path('build/log.txt'), Path(temporary) / 'build/log.txt')

    def test_archive_index_must_describe_the_actual_record_bytes(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            entries, _ = runtime_fixture(root)
            path = root / release.RUNTIME_ARCHIVE
            manifest = json.loads((root / release.RUNTIME_MANIFEST).read_text())
            records = release.archive_records(path, manifest)
            self.assertEqual(records[-1]['target'], 'probe')
            self.assertEqual(records[2]['sha256'], hashlib.sha256(entries[2][3]).hexdigest())
            for key, value in (('path', '/bin/stale'), ('kind', 2), ('mode', 0o644),
                               ('bytes', 1), ('sha256', '0' * 64)):
                changed = copy.deepcopy(manifest)
                changed['files'][2][key] = value
                with self.subTest(field=key), self.assertRaisesRegex(ValueError, 'record differs'):
                    release.archive_records(path, changed)
            data = bytearray(path.read_bytes())
            data[data.index(entries[2][3])] ^= 1
            path.write_bytes(data)
            # An updated archive-level hash does not excuse a stale per-file index.
            manifest['sha256'] = hashlib.sha256(data).hexdigest()
            with self.assertRaisesRegex(ValueError, 'record differs'):
                release.archive_records(path, manifest)

    def test_archive_boundaries_paths_duplicates_and_links_are_validated(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'runtime.kar'
            directory = ('/bin', 2, 0o755, b'', None)
            regular = ('/bin/probe', 1, 0o755, b'probe', 'build/probe')
            cases = {
                'duplicate': [directory, directory],
                'unordered': [regular, directory],
                'parent traversal': [directory, ('/bin/../escape', 1, 0o644, b'x', None)],
                'noncanonical root': [('//bin', 2, 0o755, b'', None)],
                'directory payload': [('/bin', 2, 0o755, b'not empty', None)],
                'unknown kind': [('/bin', 4, 0o755, b'', None)],
                'invalid permissions': [('/bin', 2, 0o4755, b'', None)],
                'empty symlink': [directory, ('/bin/alias', 3, 0o777, b'', None)],
                'host-only target': [directory, ('/bin/alias', 3, 0o777, b'/etc/passwd', None)],
                'symlink cycle': [directory, ('/bin/a', 3, 0o777, b'b', None),
                                  ('/bin/b', 3, 0o777, b'a', None)],
            }
            for reason, entries in cases.items():
                manifest = small_archive(path, entries)
                with self.subTest(reason=reason), self.assertRaises(ValueError):
                    release.archive_records(path, manifest)
            # The full real MIME database needs more than the old 7168-record
            # budget, while the 8192-node kernel still reserves at least 512.
            for count in (7679, 7680):
                entries = [(f'/entry-{index}', 1, 0o644, b'', None) for index in range(count)]
                manifest = small_archive(path, entries)
                if count == 7679:
                    self.assertEqual(len(release.archive_records(path, manifest)), count)
                else:
                    with self.assertRaisesRegex(ValueError, 'record count'):
                        release.archive_records(path, manifest)
            for reason in ('span', 'header count', 'header reserved', 'truncated', 'trailing'):
                manifest = small_archive(path, [directory, regular])
                data = bytearray(path.read_bytes())
                if reason == 'span':
                    struct.pack_into('<Q', data, 32 + 24, 16)
                elif reason == 'header count':
                    struct.pack_into('<I', data, 24, 3)
                elif reason == 'header reserved':
                    struct.pack_into('<I', data, 28, 1)
                elif reason == 'truncated':
                    del data[-1:]
                else:
                    data.append(0)
                    struct.pack_into('<Q', data, 16, len(data))
                path.write_bytes(data)
                manifest.update(bytes=len(data), sha256=hashlib.sha256(data).hexdigest())
                with self.subTest(reason=reason), self.assertRaises(ValueError):
                    release.archive_records(path, manifest)

    def test_runtime_matches_named_component_artifacts_without_packaging_sysroots(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            entries, relative = runtime_fixture(root)
            with patch.object(release, 'DESKTOP_MANIFESTS', (relative,)), \
                    patch.object(release, 'DESKTOP_REQUIRED_FILES', ('/bin/probe', '/bin/alias', '/lib/runtime.so')), \
                    patch.object(release, 'IMAGE_ASSEMBLIES', ()), \
                    patch.object(release, 'BUILD_METADATA', (release.RUNTIME_ARCHIVE, release.RUNTIME_MANIFEST)):
                runtime = release.desktop_runtime()
                self.assertEqual(runtime['profile'], 'qt')
                self.assertEqual(runtime['guest_ram_mib'], 3072)
                self.assertEqual(runtime['physical_address'], '0xc0000000')
                pinned = release.build_inputs({})
                self.assertEqual(set(pinned), {relative, release.RUNTIME_ARCHIVE, release.RUNTIME_MANIFEST,
                                               'build/fixture/probe'})
                self.assertFalse(any('/sysroot/' in path for path in pinned))
                # A changed artifact must not be accepted merely because the
                # old archive and its old index still agree with each other.
                source = root / 'build/fixture/probe'
                source.write_bytes(b'rebuilt but not rearchived')
                with self.assertRaisesRegex(ValueError, 'named artifact'):
                    release.desktop_runtime()
                source.write_bytes(entries[2][3])
                # Conversely, changing both archive and index cannot substitute
                # a different executable for the separately pinned component.
                changed = list(entries)
                changed[2] = (*entries[2][:3], b'wrong executable', entries[2][4])
                manifest = small_archive(root / release.RUNTIME_ARCHIVE, changed)
                (root / release.RUNTIME_MANIFEST).write_text(json.dumps(manifest))
                with self.assertRaisesRegex(ValueError, 'component artifact'):
                    release.desktop_runtime()

    def test_kde_runtime_requires_exact_default_timezone_symlink_and_upstream_target(self):
        self.assertEqual(release.DESKTOP_REQUIRED_SYMLINKS['kde'],
                         {'/etc/localtime': '/usr/share/zoneinfo/Etc/UTC'})
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            entries, relative = runtime_fixture(root)
            directories = [(name, 2, 0o755, b'', None) for name in
                           ('/etc', '/usr', '/usr/share', '/usr/share/zoneinfo', '/usr/share/zoneinfo/Etc')]
            zone = ('/usr/share/zoneinfo/Etc/UTC', 1, 0o644, b'upstream timezone parser fixture',
                    'build/desktop/sysroot/usr/share/zoneinfo/Etc/UTC')
            link = ('/etc/localtime', 3, 0o777, b'/usr/share/zoneinfo/Etc/UTC', None)
            original = entries + directories + [zone, link]

            def write(values):
                manifest = small_archive(root / release.RUNTIME_ARCHIVE, values)
                manifest['profile'] = 'kde'
                (root / release.RUNTIME_MANIFEST).write_text(json.dumps(manifest))

            with patch.object(release, 'DESKTOP_MANIFESTS', (relative,)), \
                    patch.object(release, 'DESKTOP_PROFILE_MANIFESTS', {'qt': (), 'kde': ()}), \
                    patch.object(release, 'DESKTOP_REQUIRED_FILES', ('/bin/probe', '/lib/runtime.so')):
                write(original)
                result = release.desktop_runtime()
                actual = next(item for item in result['files'] if item['path'] == '/etc/localtime')
                self.assertEqual((actual['kind'], actual['target']), (3, '/usr/share/zoneinfo/Etc/UTC'))
                changed = {
                    'no system zone': original[:-1],
                    'regular localtime bypasses symlink config': original[:-1] + [
                        ('/etc/localtime', 1, 0o644, zone[3], 'build/desktop/sysroot/etc/localtime')],
                    'different existing target': original[:-1] + [
                        ('/etc/localtime', 3, 0o777, b'/lib/runtime.so', None)],
                    'dangling timezone target': entries + directories + [link],
                    'unattributed timezone data': entries + directories + [(*zone[:4], None), link],
                }
                for reason, values in changed.items():
                    with self.subTest(reason=reason), self.assertRaises(ValueError):
                        write(values)
                        release.desktop_runtime()

    def test_runtime_rejects_missing_files_wrong_profile_and_unattributed_payloads(self):
        required_desktop = ('/usr/share/applications/org.kde.plasmashell.desktop',
                            '/usr/lib/libexec/kf6/kioworker',
                            '/usr/lib/qt6/plugins/kf6/kio/desktop.so',
                            '/usr/lib/qt6/plugins/kf6/kio/kio_file.so',
                            '/usr/lib/qt6/plugins/kf6/kded/desktopnotifier.so',
                            '/usr/share/kio_desktop/directory.desktop',
                            '/usr/share/kio_desktop/directory.trash',
                            )
        for path in required_desktop:
            self.assertIn(path, release.DESKTOP_REQUIRED_FILES)
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            entries, relative = runtime_fixture(root)
            with patch.object(release, 'DESKTOP_MANIFESTS', (relative,)), \
                    patch.object(release, 'DESKTOP_REQUIRED_FILES', ('/bin/probe', '/lib/runtime.so')):
                manifest_path = root / release.RUNTIME_MANIFEST
                original = json.loads(manifest_path.read_text())
                for key, value in (('profile', 'dynamic'), ('guest_ram_mib', 1024),
                                   ('guest_ram_mib', 2048), ('read_only', False),
                                   ('physical_address', '0x40000000'), ('physical_address', '0x80000000')):
                    changed = copy.deepcopy(original)
                    changed[key] = value
                    manifest_path.write_text(json.dumps(changed))
                    with self.subTest(field=key), self.assertRaises(ValueError):
                        release.desktop_runtime()
                manifest_path.write_text(json.dumps(original))
                for required in ('/bin/not-present', *required_desktop):
                    with self.subTest(missing=required), \
                            patch.object(release, 'DESKTOP_REQUIRED_FILES', (required,)), \
                            self.assertRaisesRegex(ValueError, 'required regular file'):
                        release.desktop_runtime()
                missing = small_archive(root / release.RUNTIME_ARCHIVE, entries[:-1])
                manifest_path.write_text(json.dumps(missing))
                with self.assertRaisesRegex(ValueError, 'component artifact'):
                    release.desktop_runtime()
                wrong = copy.deepcopy(original)
                small_archive(root / release.RUNTIME_ARCHIVE, entries)
                wrong['files'][3]['source'] = 'build/desktop/sysroot/etc/another-file'
                manifest_path.write_text(json.dumps(wrong))
                with self.assertRaisesRegex(ValueError, 'upstream source identity'):
                    release.desktop_runtime()

    def test_mime_component_requires_complete_types_original_xml_and_recipe(self):
        # These small parser fixtures are never written to guest evidence or
        # mistaken for the real upstream generator's executable output.
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            namespace = 'http://www.freedesktop.org/standards/shared-mime-info'
            original = (f'<mime-info xmlns="{namespace}">'
                        '<mime-type type="text/html"/><mime-type type="audio/AMR"/></mime-info>').encode()
            def identity(relative, data):
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                return {'path': relative, 'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()}
            lock = {'executed_files': {'usr/bin/update-mime-database': {'sha256': 'pinned-tool'}},
                    'input_xml': {'path': 'build/desktop/sysroot/usr/share/mime/packages/freedesktop.org.xml',
                                  'bytes': len(original), 'sha256': hashlib.sha256(original).hexdigest()}}
            for name in release.MIME_BUILD_INPUTS:
                identity(name, json.dumps(lock).encode() if name.endswith('TOOLS.json') else b'parser input\n')
            files = {}
            for name in release.MIME_INDEX_FILES:
                data = {'types': b'text/html\naudio/AMR\n', 'version': b'2.4\n'}.get(name, b'parser fixture\n')
                files['/usr/share/mime/' + name] = dict(identity('build/mime/runtime/usr/share/mime/' + name, data), mode=0o644)
            for name in ('text/html', 'audio/AMR'):
                relative = 'usr/share/mime/' + name.lower() + '.xml'
                files['/' + relative] = dict(identity('build/mime/runtime/' + relative,
                    f'<mime-type xmlns="{namespace}" type="{name}"/>'.encode()), mode=0o644)
            files['/usr/share/mime/packages/freedesktop.org.xml'] = dict(identity(
                'build/mime/runtime/usr/share/mime/packages/freedesktop.org.xml', original), mode=0o644)
            license_path = 'usr/share/licenses/shared-mime-info/COPYING'
            files['/' + license_path] = dict(identity('build/mime/runtime/' + license_path, b'parser input\n'), mode=0o644)
            manifest = {'schema': 1, 'files': files, 'complete_type_count': 2,
                        'generator': {'name': 'update-mime-database', 'version': '2.4',
                                      'package': 'shared-mime-info-2.4-r6', 'elf_sha256': 'pinned-tool'},
                        'input_xml': lock['input_xml'], 'build_inputs': [
                            {'path': name, 'bytes': (root / name).stat().st_size,
                             'sha256': release.digest(root / name)} for name in release.MIME_BUILD_INPUTS]}
            release.validate_mime_component(manifest)
            for field, value in (('version', '2.3'), ('elf_sha256', 'ambient-host-tool')):
                changed = copy.deepcopy(manifest)
                changed['generator'][field] = value
                with self.subTest(generator=field), self.assertRaisesRegex(ValueError, 'pinned original tool'):
                    release.validate_mime_component(changed)
            for missing in ('/usr/share/mime/text/html.xml', '/usr/share/mime/audio/amr.xml',
                            '/usr/share/mime/mime.cache', '/usr/share/licenses/shared-mime-info/COPYING'):
                changed = copy.deepcopy(manifest)
                del changed['files'][missing]
                with self.subTest(missing=missing), self.assertRaises(ValueError):
                    release.validate_mime_component(changed)
            changed = copy.deepcopy(manifest)
            changed['files']['/usr/share/mime/packages/freedesktop.org.xml']['sha256'] = 'different XML'
            with self.assertRaisesRegex(ValueError, 'original locked package XML'):
                release.validate_mime_component(changed)
            changed = copy.deepcopy(manifest)
            changed['complete_type_count'] = 1
            with self.assertRaisesRegex(ValueError, 'generated types'):
                release.validate_mime_component(changed)
            changed = copy.deepcopy(manifest)
            del changed['build_inputs'][1]
            with self.assertRaisesRegex(ValueError, 'complete source'):
                release.validate_mime_component(changed)
            (root / 'scripts/build_mime.py').write_text('changed recipe')
            with self.assertRaisesRegex(ValueError, 'recipe changed'):
                release.validate_mime_component(manifest)

    def test_dbus_requires_exact_kernel_archive_and_complete_second_cycle(self):
        release.validate_dbus_report(dbus_record(), 'test-kernel', 'test-archive')
        for key, value in (('kernel_sha256', 'old-kernel'), ('archive_sha256', 'minimal-archive'),
                           ('cycles', 1), ('session_passed', False), ('unexpected_kernel_events', None),
                           ('unexpected_kernel_events', ['USER FAULT pid=9']), ('result', 'versions_passed')):
            record = dbus_record()
            record[key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                release.validate_dbus_report(record, 'test-kernel', 'test-archive')
        for phase in dbus_record()['phases']:
            record = dbus_record()
            del record['phases'][phase]
            with self.subTest(missing=phase), self.assertRaises(ValueError):
                release.validate_dbus_report(record, 'test-kernel', 'test-archive')

    def test_cache_requires_both_real_paths_each_cycle_and_exact_recovery(self):
        # Recovery follows the observed pool size, without rewriting historical
        # 512 MiB-pool evidence to pretend it ran on the new 1 GiB-pool kernel.
        for pool_pages in (131072, 262144):
            transcript, output = cache_fixture(pool_pages)
            record = release.validate_cache_evidence(transcript, output)
            self.assertEqual(record['cycles'], 2)
            self.assertEqual(record['modes'], ['file', 'anonymous', 'timezone', 'pulse'])
            self.assertEqual(record['processes'], [1, 2, 3, 4, 5, 6, 7, 8])
            self.assertEqual(record['timezone'], {'icu_version': '76.1', 'locale': 'en', 'zone': 'Asia/Tokyo',
                'city': 'Tokyo', 'standard': 'Japan Standard Time',
                'system_zones': [{'id': 'Etc/UTC', 'zone_id': 'Etc/UTC', 'tz_environment': 'unset',
                    'zone_valid': True, 'current_valid': True, 'current_offset_seconds': 0,
                    'converted_valid': True, 'converted_offset_seconds': 0,
                    'epoch_valid': True, 'epoch_offset_seconds': 0, 'epoch_seconds': 0,
                    'local_epoch_valid': True, 'local_epoch_offset_seconds': 0, 'local_epoch_seconds': 0}] * 2})
            self.assertEqual(record['pulse'], {'version': '17.0.0', 'service_connected': False,
                'contexts': [{'state': 'unconnected', 'tile_bytes': 65472, 'dispatched_events': 1,
                              'shared_pool_failure': 'EFBIG', 'private_pool_bytes': 67108864}] * 2})
            self.assertEqual(record['baseline']['free_pages'], pool_pages - 514)
            self.assertIs(record['exact_resource_recovery'], True)
        transcript, output = cache_fixture()
        mutations = {
            'missing anonymous operations': transcript.replace(release.CACHE_MARKERS['anonymous'] + '\n', '', 1),
            'missing timezone operations': transcript.replace(release.CACHE_MARKERS['timezone'] + '\n', '', 1),
            'missing pulse operations': transcript.replace(release.CACHE_MARKERS['pulse'] + '\n', '', 1),
            'missing real timezone answer': transcript.replace(release.CACHE_TIMEZONE_NAMES + '\n', '', 1),
            'wrong ICU version': transcript.replace('ICU=76.1', 'ICU=75.1', 1),
            'UTC fallback instead of real names': transcript.replace('city=Tokyo standard=Japan Standard Time',
                                                                    'city=UTC standard=Coordinated Universal Time', 1),
            'wrong payload size': transcript.replace('payload=16777216', 'payload=16773120', 1),
            'wrong Qt version': transcript.replace('Qt=6.8.3', 'Qt=6.8.2', 1),
            'repeated mode': transcript.replace('BEGIN mode=file', 'BEGIN mode=anonymous', 1),
            'failed probe exit': transcript.replace('EXIT mode=file status=0', 'EXIT mode=file status=1', 1),
            'failed child exit': transcript.replace('process 8 exited status=0', 'process 8 exited status=139'),
            'duplicate child identity': transcript.replace('process 8 exited', 'process 1 exited'),
            'changed page count': transcript.replace('used_pages=514 free_pages=261630',
                                                      'used_pages=515 free_pages=261629', 1),
            'missing page sample': transcript.replace('mmu: page_size=4096 pool_pages=262144 '
                                                       'used_pages=514 free_pages=261630\n', '', 1),
            'changed heap count': transcript.replace('used=209014960 free=59420496',
                                                      'used=209014968 free=59420488', 1),
            'missing process check': transcript.replace('kamome> processes\n', '', 1),
            'missing process listing': transcript.replace('PID PPID STATE ROOT\n', '', 1),
            'leftover process': transcript.replace('PID PPID STATE ROOT\n',
                                                    'PID PPID STATE ROOT\n5 0 live 0x123000\n', 1),
        }
        for reason, changed in mutations.items():
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                release.validate_cache_evidence(changed, output)
        for line in output.splitlines():
            with self.subTest(missing=line), self.assertRaises(ValueError):
                release.validate_cache_evidence(transcript, output.replace(line + '\n', '', 1))

    def test_cache_requires_actual_default_timezone_and_date_conversion_in_each_run(self):
        transcript, output = cache_fixture()
        record = release.CACHE_SYSTEM_TIMEZONE_RESULT + '\n'
        second = transcript.rfind(record)
        borrowed = transcript[:second].replace(record, '', 1) + record + transcript[second:]
        mutations = {
            'missing default zone result': transcript.replace(record, '', 1),
            'duplicate default zone result': transcript.replace(record, record * 2, 1),
            'environment masks system configuration': transcript.replace('tz_env=unset', 'tz_env=set', 1),
            'empty system zone ID': transcript.replace(' id=Etc/UTC ', ' id= ', 1),
            'different system zone ID': transcript.replace(' id=Etc/UTC ', ' id=Asia/Tokyo ', 1),
            'different zone object ID': transcript.replace('zone_id=Etc/UTC', 'zone_id=UTC', 1),
            'invalid zone object': transcript.replace('zone_valid=1', 'zone_valid=0', 1),
            'invalid current date': transcript.replace('current_valid=1', 'current_valid=0', 1),
            'nonzero current offset': transcript.replace('current_offset=0', 'current_offset=3600', 1),
            'invalid converted date': transcript.replace('converted_valid=1', 'converted_valid=0', 1),
            'nonzero converted offset': transcript.replace('converted_offset=0', 'converted_offset=-3600', 1),
            'invalid epoch date': transcript.replace('epoch_valid=1', 'epoch_valid=0', 1),
            'nonzero epoch offset': transcript.replace('epoch_offset=0', 'epoch_offset=3600', 1),
            'wrong epoch roundtrip': transcript.replace('epoch_seconds=0', 'epoch_seconds=1', 1),
            'invalid local epoch': transcript.replace('local_epoch_valid=1', 'local_epoch_valid=0', 1),
            'nonzero local epoch offset': transcript.replace('local_epoch_offset=0', 'local_epoch_offset=3600', 1),
            'wrong local epoch roundtrip': transcript.replace('local_epoch_seconds=0', 'local_epoch_seconds=1', 1),
            'missing checked Qt operations': transcript.replace(release.CACHE_SYSTEM_TIMEZONE_PASS + '\n', '', 1),
            'borrowed result from another cycle': borrowed,
            'extra result outside probe': transcript + record,
        }
        for reason, changed in mutations.items():
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                release.validate_cache_evidence(changed, output)

    def test_cache_requires_pulse_fallback_and_dispatch_within_each_run(self):
        transcript, output = cache_fixture()
        client = 'KAMOME_PULSE_CLIENT state=0 tile_bytes=65472 dispatched=1\n'
        private = 'Failed to allocate shared memory pool. Falling back to a normal private one.\n'
        second = transcript.rfind(private)
        borrowed = transcript[:second].replace(private, '', 1) + private + transcript[second:]
        mutations = {
            'wrong PulseAudio version': transcript.replace('PulseAudio=17.0.0', 'PulseAudio=16.1.0', 1),
            'no EFBIG failure': transcript.replace('ftruncate() failed: File too large\n', '', 1),
            'no real private fallback': transcript.replace(private, '', 1),
            'borrowed fallback from other cycle': borrowed,
            'no actual private pool': transcript.replace('Using private memory pool with 1024 slots of size',
                                                       'Using shared memory pool with 1024 slots of size', 1),
            'missing client': transcript.replace(client, '', 1),
            'duplicate client': transcript.replace(client, client * 2, 1),
            'connected state': transcript.replace('state=0 tile_bytes=', 'state=4 tile_bytes=', 1),
            'invalid zero tile': transcript.replace('tile_bytes=65472', 'tile_bytes=0', 1),
            'invalid unaligned tile': transcript.replace('tile_bytes=65472', 'tile_bytes=7', 1),
            'invalid oversized tile': transcript.replace('tile_bytes=65472', 'tile_bytes=65536', 1),
            'no dispatch': transcript.replace('dispatched=1', 'dispatched=0', 1),
            'extra client outside probe': transcript + client,
            'early pulse exit': transcript.replace(release.CACHE_BEGIN_MARKERS['pulse'],
                release.CACHE_BEGIN_MARKERS['pulse'] + '\nKAMOME_CACHE_PROBE_EXIT mode=pulse status=0', 1)
                .replace('KAMOME_CACHE_PROBE_EXIT mode=pulse status=0\nprocess 4', 'process 4', 1),
        }
        for reason, changed in mutations.items():
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                release.validate_cache_evidence(changed, output)

    def test_mmap_archive_requires_actual_endpoint_faults_and_both_cycles(self):
        transcript, output = mmap_archive_fixture()
        release.validate_mmap_archive_evidence(transcript, output)
        changes = {
            'no loaded archive': transcript.replace('Desktop archive: installed', 'Not installed:'),
            'missing success marker': transcript.replace(release.MMAP_ARCHIVE_MARKERS[0] + '\n', '', 1),
            'missing invocation': transcript.replace('kamome> run /bin/mmap-test --archive-boundary\n', '', 1),
            'wrong child identity': transcript.replace('USER FAULT pid=10 ', 'USER FAULT pid=99 ', 1),
            'wrong real address': transcript.replace('FAR=0x00000000c0000000', 'FAR=0x0000000080000000', 1),
            'translation instead of permission': transcript.replace('ESR=0x000000009200000d',
                                                                     'ESR=0x0000000092000007', 1),
            'write instead of read': transcript.replace('ESR=0x000000009200000d', 'ESR=0x000000009200004d', 1),
            'failed fixture exit': transcript.replace('process 1 exited status=0', 'process 1 exited status=1'),
            'extra fault inside boundary fixture': transcript.replace('kamome> sleep 20',
                'USER FAULT pid=99 ESR=0x9200000d FAR=0xc0000000\nkamome> sleep 20', 1),
            'OOM during cleanup': transcript + 'echo cleanupOOM: terminating pid=1 resident_pages=99\n',
            'kernel panic after completion': transcript + 'echo cleanupKERNEL PANIC: failed\n',
        }
        for reason, changed in changes.items():
            with self.subTest(reason=reason), self.assertRaises(ValueError):
                release.validate_mmap_archive_evidence(changed, output)
        for line in output.splitlines():
            with self.subTest(missing=line), self.assertRaises(ValueError):
                release.validate_mmap_archive_evidence(transcript, output.replace(line + '\n', '', 1))

    def test_mmap_expected_faults_do_not_relax_dynamic_zero_fault_acceptance(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'build').mkdir()
            transcript, output = mmap_archive_fixture()
            (root / 'build/mmap-results.txt').write_text(output)
            (root / 'build/mmap-uart.log').write_text(transcript)
            release.validate_mmap_evidence()
            (root / 'build/dynamic-results.txt').write_text('ALL DYNAMIC TESTS PASSED\n')
            (root / 'build/dynamic-uart.log').write_text(transcript)
            with self.assertRaisesRegex(ValueError, 'final UART'):
                release.validate_desktop_evidence('dynamic', 'test-kernel', 'test-archive')

    def test_cache_final_uart_rejects_faults_without_requiring_gpu_screenshots(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'build').mkdir()
            transcript, output = cache_fixture()
            (root / 'build/cache-results.txt').write_text(output)
            uart = root / 'build/cache-uart.log'
            uart.write_text(transcript)
            release.validate_desktop_evidence('cache', 'test-kernel', 'test-archive')
            for event in ('echo lastUSER FAULT pid=4 ESR=0x92000006 FAR=0x0',
                          'echo lastOOM: terminating pid=4 resident_pages=4121',
                          'echo last\x1b[?25h\x00KERNEL PANIC: cleanup failed'):
                raw = (transcript + event + '\n').encode()
                uart.write_bytes(raw)
                with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'final UART'):
                    release.validate_desktop_evidence('cache', 'test-kernel', 'test-archive')
                self.assertEqual(uart.read_bytes(), raw)

    def test_desktop_evidence_needs_final_uart_and_complete_real_screenshots(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'build').mkdir()
            output = root / 'build/desktop-results.txt'
            output.write_text('ALL QT DESKTOP PREREQUISITE TESTS PASSED session=qt\n')
            uart = root / 'build/desktop-uart.log'
            uart.write_text('fixture output mentions USER FAULT as text\ninit shutdown\n')
            pixels = b'P6\n1024 768\n255\n' + bytes(1024 * 768 * 3)
            for name in release.DESKTOP_SCREENSHOT_GROUPS['desktop']:
                (root / name).write_bytes(pixels)
            release.validate_desktop_evidence('desktop', 'test-kernel', 'test-archive')
            for event in ('USER FAULT pid=9', 'OOM: no pages', 'PANIC: broken', 'KERNEL EXCEPTION: abort'):
                uart.write_text('successful GUI\nshutdown\n' + event + '\n')
                with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'final UART'):
                    release.validate_desktop_evidence('desktop', 'test-kernel', 'test-archive')
            uart.write_text('clean\n')
            (root / release.DESKTOP_SCREENSHOT_GROUPS['desktop'][-1]).write_bytes(pixels[:-1])
            with self.assertRaisesRegex(ValueError, 'screenshot'):
                release.validate_desktop_evidence('desktop', 'test-kernel', 'test-archive')
            output.write_text('FAIL: actual Qt never started\n')
            with self.assertRaisesRegex(ValueError, 'acceptance summary'):
                release.validate_desktop_evidence('desktop', 'test-kernel', 'test-archive')

    def test_tool_environment_and_bounded_graphics_scope_are_explicit(self):
        record = release_record()
        record['configuration']['environment'] = {
            'QEMU_MODULE_DIR': '/relocated/qemu/modules', 'LD_LIBRARY_PATH': '/relocated/qemu/lib'}
        release.validate_report_structure(record)
        for environment in (None, {}, {'QEMU_MODULE_DIR': '/modules'},
                            {'QEMU_MODULE_DIR': True, 'LD_LIBRARY_PATH': None}):
            record['configuration']['environment'] = environment
            with self.subTest(environment=environment), self.assertRaisesRegex(ValueError, 'environment'):
                release.validate_report_structure(record)
        for key in ('dynamic_linker', 'virtio_gpu_and_evdev', 'graphics_qt', 'dbus_session',
                    'qt_wayland_compositor_bridge', 'kde_shared_data_cache', 'kwin_nested_wayland', 'kwin_plasma'):
            self.assertIs(package.RELEASE_SCOPE[key], True)
        for key in ('complete_posix', 'systemd_compatible', 'wayland_desktop', 'docker_default_profile'):
            self.assertIs(package.RELEASE_SCOPE[key], False)

    def test_compositor_and_kwin_require_saved_pids_real_waits_and_final_absence(self):
        for name, mode in (('compositor', 'wayland'), ('kwin', 'kwin')):
            transcript, output = session_fixture(mode)
            record = release.validate_session_teardown(name, transcript, output)
            self.assertEqual(record['processes']['wrapper'], 4)
            self.assertIs(record['owned_processes_reaped'], True)
            mutations = (
                transcript.replace('state=/tmp/kamome-kde-4', 'state=/tmp/kamome-kde-5'),
                transcript.replace('DESKTOP_SAVED_PID:client:17', 'DESKTOP_SAVED_PID:client:8'),
                transcript.replace('role=compositor pid=8 status=0', 'role=compositor pid=8 status=143'),
                transcript.replace('KAMOME_QT_EXIT:0', 'KAMOME_QT_EXIT:139'),
                transcript.replace('DESKTOP_EXIT_STATUS:0', 'DESKTOP_EXIT_STATUS:1'),
                transcript.replace('DESKTOP_CHECK_STATUS:0\n', '', 1),
                transcript + 'DESKTOP_SAVED_PID:wrapper:4\n',
            )
            if mode == 'kwin':
                mutations += (
                    transcript.replace('KAMOME_KWIN_READY pid=11', 'KAMOME_KWIN_READY pid=12'),
                    transcript.replace('role=kwin pid=11 status=0', 'role=kwin pid=11 status=1'),
                    transcript.replace('KAMOME_DESKTOP_REAP role=dbus pid=9 status=0\n', ''),
                )
            for changed in mutations:
                with self.subTest(profile=name, transcript=changed), self.assertRaises(ValueError):
                    release.validate_session_teardown(name, changed, output)
            with self.assertRaises(ValueError):
                release.validate_session_teardown(name, transcript, output.splitlines()[-1])
        for name, mode in (('compositor', 'wayland'), ('kwin', 'kwin')):
            with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
                root = Path(temporary)
                (root / 'build').mkdir()
                transcript, output = session_fixture(mode)
                (root / f'build/{name}-results.txt').write_text(output)
                uart = root / f'build/{name}-uart.log'
                uart.write_text(transcript)
                pixels = b'P6\n1024 768\n255\n' + bytes(1024 * 768 * 3)
                for path in release.DESKTOP_SCREENSHOT_GROUPS[name]:
                    (root / path).write_bytes(pixels)
                release.validate_desktop_evidence(name, 'test-kernel', 'test-archive')
                uart.write_text(transcript + '\x1b[?25h\x00USER FAULT pid=8 after cleanup\n')
                with self.assertRaisesRegex(ValueError, 'final UART'):
                    release.validate_desktop_evidence(name, 'test-kernel', 'test-archive')
                uart.write_text(transcript)
                (root / release.DESKTOP_SCREENSHOT_GROUPS[name][1]).write_bytes(pixels[:-3])
                with self.assertRaisesRegex(ValueError, 'screenshot'):
                    release.validate_desktop_evidence(name, 'test-kernel', 'test-archive')

    def test_plasma_render_sync_rejects_pending_wallpaper_and_full_scene_changes(self):
        # Synthetic host-only pixels exercise the observed ordering failure;
        # these are never written as actual guest screenshots or evidence.
        import test_plasma as plasma
        from unittest.mock import Mock
        width, height = 1024, 768
        region = (8, 8, 1016, 704)
        palette = b''.join(bytes((48 + i, 80 + i, 112 + i)) for i in range(64))
        wallpaper = palette * (width * height // 64)
        pending = bytearray(width * height * 3)
        pending[width * 728 * 3:] = wallpaper[width * 728 * 3:]
        pending = bytes(pending)
        self.assertGreaterEqual(len(set(zip(pending[0::3], pending[1::3], pending[2::3]))), 32)
        self.assertFalse(plasma.desktop_render_state(pending, width, region)['ready'])
        self.assertTrue(plasma.desktop_render_state(wallpaper, width, region)['ready'])
        self.assertFalse(plasma.desktop_render_state(bytes((80, 90, 100)) * (width * height), width, region)['ready'])
        popup = bytearray(wallpaper)
        for y in range(400, 600):
            popup[(y * width + 20) * 3:(y * width + 220) * 3] = bytes((230, 230, 230)) * 200
        popup = bytes(popup)
        flood = bytes(width * height * 3)
        area = (region[2] - region[0]) * (region[3] - region[1])
        minimum, maximum = max(10000, area // 50), area * 98 // 100
        self.assertGreater(plasma.changed_pixels(wallpaper, flood, width, region), maximum)
        self.assertGreaterEqual(plasma.changed_pixels(wallpaper, popup, width, region), minimum)
        self.assertLessEqual(plasma.changed_pixels(wallpaper, popup, width, region), maximum)
        guest = Mock(timeout=180)
        qmp = Mock()
        with tempfile.TemporaryDirectory() as temporary, patch.object(plasma, 'pump'):
            path = Path(temporary) / 'synthetic-host-pixels.ppm'
            frames = [pending] * 3 + [wallpaper] * 3
            with patch.object(plasma, 'pixels', side_effect=[(width, height, rgb) for rgb in frames]) as read:
                actual = plasma.capture_stable(guest, qmp, path, region, require_drawn_desktop=True)
                self.assertEqual(actual, wallpaper)
                self.assertEqual(read.call_count, 6)
            frames = [flood] * 3 + [popup] * 3
            with patch.object(plasma, 'pixels', side_effect=[(width, height, rgb) for rgb in frames]) as read:
                actual = plasma.capture_stable(guest, qmp, path, region, wallpaper,
                                              minimum_change=minimum, maximum_change=maximum)
                self.assertEqual(actual, popup)
                self.assertEqual(read.call_count, 6)
            frames = [popup] * 3 + [wallpaper] * 3
            with patch.object(plasma, 'pixels', side_effect=[(width, height, rgb) for rgb in frames]) as read:
                actual = plasma.capture_stable(guest, qmp, path, region, wallpaper,
                                              maximum_change=max(512, area // 500))
                self.assertEqual(actual, wallpaper)
                self.assertEqual(read.call_count, 6)

    def test_prepared_plasma_report_rejects_partial_or_unrelated_runtime_claims(self):
        release.validate_plasma_report(plasma_record(), 'test-kernel', 'test-archive')
        for key, value in (('kernel_sha256', 'another-kernel'), ('archive_sha256', 'another-archive'),
                           ('result', 'versions_passed'), ('session_passed', False),
                           ('unexpected_kernel_events', None), ('unexpected_kernel_events', ['OOM: pages']),
                           ('unexpected_desktop_errors', None), ('unexpected_desktop_errors', ["Unknown protocol 'desktop'"]),
                           ('expected_kwin_version', 'another-version'), ('desktop_colors', 1)):
            record = plasma_record()
            record[key] = value
            with self.subTest(field=key), self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')
        for phase in release.PLASMA_PHASES:
            record = plasma_record()
            del record['phases'][phase]
            with self.subTest(phase=phase), self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')
        mutations = (
            lambda value: value['processes'].update(client=value['processes']['kwin']),
            lambda value: value['plasma_state'].update(version='6.0', desktops=[]),
            lambda value: value['plasma_state'].update(panels=[]),
            lambda value: value['launcher'].update(applet_id=999),
            lambda value: value['launcher'].update(open_changed_pixels=1),
            lambda value: value['launcher'].update(open_changed_pixels=737280),
            lambda value: value['launcher'].pop('maximum_open_pixels'),
            lambda value: value['launcher'].update(maximum_open_pixels=737280),
            lambda value: value.pop('desktop_render'),
            lambda value: value['desktop_render'].update(ready=False),
            lambda value: value['desktop_render'].update(region=[0, 0, 1024, 768]),
            lambda value: value['desktop_render'].update(pixels=786432),
            lambda value: value['desktop_render'].update(dominant_pixels=737280),
            lambda value: value['desktop_render'].update(near_black_pixels=737280),
            lambda value: value['desktop_render'].update(colors=64),
            lambda value: value['launcher'].update(closed_changed_pixels=999999),
            lambda value: value.update(comparison_region=[0, 0, 2048, 768]),
            lambda value: value['screenshots'].pop('closed'),
        )
        for mutate in mutations:
            record = plasma_record()
            mutate(record)
            with self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')

    def test_prepared_plasma_evidence_ties_screenshots_and_teardown_to_real_processes(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            (root / 'build').mkdir()
            record = plasma_record()
            pixels = b'P6\n1024 768\n255\n' + bytes(1024 * 768 * 3)
            for item in record['screenshots'].values():
                (root / item['path']).write_bytes(pixels)
                item['sha256'] = hashlib.sha256(pixels).hexdigest()
            transcript = plasma_uart(record)
            release.validate_plasma_evidence(record, transcript)
            report_path = root / release.PLASMA_REPORT
            report_path.write_text(json.dumps(record))
            output = root / 'build/plasma-results.txt'
            output.write_text('ALL PLASMA SESSION ACCEPTANCE TESTS PASSED\n')
            uart = root / 'build/plasma-uart.log'
            uart.write_text(transcript)
            release.validate_desktop_evidence('plasma', 'test-kernel', 'test-archive')
            for event in ('echo lastUSER FAULT pid=17 ESR=0x92000006 FAR=0x0',
                          'echo lastOOM: terminating pid=17 resident_pages=4121',
                          'echo last\x1b[?25h\x00KERNEL PANIC: cleanup failed'):
                raw = (transcript + event + '\n').encode()
                uart.write_bytes(raw)
                with self.subTest(event=event), self.assertRaisesRegex(ValueError, 'final UART'):
                    release.validate_desktop_evidence('plasma', 'test-kernel', 'test-archive')
                self.assertEqual(uart.read_bytes(), raw)
            uart.write_text(transcript)
            report_path.unlink()
            with self.assertRaises(FileNotFoundError):
                release.validate_desktop_evidence('plasma', 'test-kernel', 'test-archive')
            report_path.write_text(json.dumps(record))
            output.write_text('ALL QT DESKTOP PREREQUISITE TESTS PASSED session=kwin\n')
            with self.assertRaisesRegex(ValueError, 'acceptance summary'):
                release.validate_desktop_evidence('plasma', 'test-kernel', 'test-archive')
            optional = 'kpipewire_logging: Failed to connect to PipeWire\norg.freedesktop.DBus.Error.Disconnected\n'
            release.validate_plasma_evidence(record, transcript + optional)
            for error in ("kf.kio.core: couldn't create worker: failure", "Unknown protocol 'desktop'.",
                          "shell echo\x1b[?25h\0kf.kio.core: couldn't create worker: failure"):
                with self.subTest(desktop_error=error), self.assertRaisesRegex(ValueError, 'KIO'):
                    release.validate_plasma_evidence(record, transcript + error + '\n')
            with self.assertRaisesRegex(ValueError, 'wait status'):
                release.validate_plasma_evidence(record, transcript.replace('pid=11 status=143', 'pid=11 status=137'))
            with self.assertRaisesRegex(ValueError, 'process identities'):
                release.validate_plasma_evidence(record, transcript.replace('PLASMA_ROLE:client:17', 'PLASMA_ROLE:client:18'))
            with self.assertRaisesRegex(ValueError, 'process identities'):
                release.validate_plasma_evidence(record, transcript + 'PLASMA_ROLE:client:18\n')
            (root / release.DESKTOP_SCREENSHOT_GROUPS['plasma'][1]).write_bytes(pixels[:-1])
            with self.assertRaisesRegex(ValueError, 'screenshot differs'):
                release.validate_plasma_evidence(record, transcript)

    def test_prepared_plasma_report_requires_complete_process_inventory_recovery(self):
        record = plasma_record()
        record['process_inventory']['final'] = [2, 1]
        release.validate_plasma_report(record, 'test-kernel', 'test-archive')
        mutations = (
            lambda value: value.pop('process_inventory'),
            lambda value: value.update(process_inventory=None),
            lambda value: value['process_inventory'].pop('remaining'),
            lambda value: value['process_inventory'].update(baseline=[]),
            lambda value: value['process_inventory'].update(final=[]),
            lambda value: value['process_inventory'].update(baseline=[2], final=[2]),
            lambda value: value['process_inventory'].update(baseline=[1, 2, 2]),
            lambda value: value['process_inventory'].update(final=[1, 2, 2]),
            lambda value: value['process_inventory'].update(baseline=[True, 2]),
            lambda value: value['process_inventory'].update(final=[1, '2']),
            lambda value: value['process_inventory'].update(final=[1, 0]),
            lambda value: value['process_inventory'].update(final=[1, 2, 23]),
            lambda value: value['process_inventory'].update(final=[1]),
            lambda value: value['process_inventory'].update(remaining=[23]),
            lambda value: value['process_inventory'].update(missing=[2]),
            lambda value: value['process_inventory'].update(baseline=[1, 2, 4], final=[1, 2, 4]),
        )
        for index, mutate in enumerate(mutations):
            record = plasma_record()
            mutate(record)
            with self.subTest(case=index), self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')

    def test_prepared_plasma_report_requires_real_quit_or_verified_prior_absence(self):
        for key in ('activitymanager_cleanup', 'kded_cleanup'):
            record = plasma_record()
            release.validate_plasma_report(record, 'test-kernel', 'test-archive')
            record[key] = {'state': 'no-owner-and-no-process', 'activated_for_cleanup': False}
            release.validate_plasma_report(record, 'test-kernel', 'test-archive')
            for field, value in (
                ('state', 'killed'), ('owner', 'org.kde.Service'), ('owner', ':1.24\n:1.25'),
                ('pid', True), ('pid', 1), ('pid', 2), ('pid', 17), ('pid', '23'),
                ('executable', '/usr/bin/unrelated'), ('request_status', 1), ('request_status', False),
                ('process_absent', False), ('process_absent', 1), ('activated_for_cleanup', True),
                ('wait_status', 0), ('exit_status', 0), ('reaped', True),
            ):
                record = plasma_record()
                record[key][field] = value
                with self.subTest(service=key, field=field, value=value), self.assertRaises(ValueError):
                    release.validate_plasma_report(record, 'test-kernel', 'test-archive')
            for field in plasma_record()[key]:
                record = plasma_record()
                del record[key][field]
                with self.subTest(service=key, missing=field), self.assertRaises(ValueError):
                    release.validate_plasma_report(record, 'test-kernel', 'test-archive')
            for extra in ({'pid': 23}, {'owner': ':1.24'}, {'request_status': 0}, {'wait_status': 0}, {'exit_status': 0}):
                record = plasma_record()
                record[key] = {'state': 'no-owner-and-no-process', 'activated_for_cleanup': False, **extra}
                with self.subTest(service=key, absent_extra=extra), self.assertRaises(ValueError):
                    release.validate_plasma_report(record, 'test-kernel', 'test-archive')
            record = plasma_record()
            del record[key]
            with self.subTest(service=key, missing=True), self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')
        for field in ('pid', 'owner'):
            record = plasma_record()
            record['kded_cleanup'][field] = record['activitymanager_cleanup'][field]
            with self.subTest(alias=field), self.assertRaises(ValueError):
                release.validate_plasma_report(record, 'test-kernel', 'test-archive')

    def test_prepared_plasma_cleanup_evidence_rejects_orphans_and_fabricated_waits(self):
        record = plasma_record()
        transcript = plasma_uart(record)
        release.validate_plasma_cleanup_evidence(record, transcript)
        # Real bounded reaping may require more than one final inventory, but
        # only a final full-set match can support the successful report.
        pending = plasma_inventory('after', [1, 2, 23])
        final = plasma_inventory('after', [1, 2])
        release.validate_plasma_cleanup_evidence(record, transcript.replace(final, pending + final))
        corruptions = (
            transcript.replace(final, pending),
            transcript.replace('PLASMA_PROCESS_SET:before:2\n', ''),
            transcript.replace('PLASMA_PROCESS_SET:after:2\n', ''),
            transcript.replace('PLASMA_PROCESS_SET_END:after\n', ''),
            transcript.replace('PLASMA_PROCESS_SET:after:2\n', 'PLASMA_PROCESS_SET:after:2\n' * 2),
            transcript + 'PLASMA_PROCESS_SET:after:23\n',
            final + transcript.replace(final, ''),
            transcript.replace('KAMOME_DESKTOP_SERVICE_QUIT role=activitymanager owner=:1.24 pid=23 request_status=0\n', ''),
            transcript.replace('request_status=0', 'request_status=1'),
            transcript.replace('KAMOME_DESKTOP_SERVICE_GONE role=activitymanager owner=:1.24 pid=23\n', ''),
            transcript.replace('SERVICE_GONE role=activitymanager owner=:1.24 pid=23',
                               'SERVICE_GONE role=activitymanager owner=:1.24 pid=24'),
            transcript.replace('/usr/lib/libexec/kactivitymanagerd', '/usr/bin/unrelated'),
            transcript + 'KAMOME_DESKTOP_REAP role=activitymanager pid=23 status=0\n',
            transcript + 'KAMOME_DESKTOP_SERVICE_ERROR role=activitymanager reason=process-not-reaped pid=23\n',
            transcript.replace('KAMOME_DESKTOP_SERVICE_QUIT role=kded owner=:1.26 pid=24 request_status=0\n', ''),
            transcript.replace('KAMOME_DESKTOP_SERVICE_GONE role=kded owner=:1.26 pid=24\n', ''),
            transcript.replace('/usr/bin/kded6', '/usr/bin/unrelated'),
            transcript + 'KAMOME_DESKTOP_REAP role=kded pid=24 status=0\n',
            transcript + 'KAMOME_DESKTOP_REAP role=kded6 pid=24 status=0\n',
            transcript + 'KAMOME_DESKTOP_SERVICE_ERROR role=kded reason=process-not-reaped pid=24\n',
            transcript + 'KAMOME_DESKTOP_SERVICE_QUIT role=kded owner=:1.26 pid=24 request_status=1\n',
            transcript + 'KAMOME_DESKTOP_SERVICE_GONE role=kded owner=:1.26 pid=24\n',
            transcript.replace('owner=:1.26', 'owner=:1.24'),
        )
        for index, corrupted in enumerate(corruptions):
            with self.subTest(case=index), self.assertRaises(ValueError):
                release.validate_plasma_cleanup_evidence(record, corrupted)
        changed_report = plasma_record()
        changed_report['activitymanager_cleanup']['owner'] = ':1.25'
        with self.assertRaisesRegex(ValueError, 'differs'):
            release.validate_plasma_cleanup_evidence(changed_report, transcript)
        absent = plasma_record()
        absent['activitymanager_cleanup'] = {'state': 'no-owner-and-no-process', 'activated_for_cleanup': False}
        release.validate_plasma_cleanup_evidence(absent, plasma_uart(absent))
        with self.assertRaises(ValueError):
            release.validate_plasma_cleanup_evidence(absent, transcript)
        with self.assertRaises(ValueError):
            release.validate_plasma_cleanup_evidence(record, plasma_uart(absent))
        absent['kded_cleanup'] = {'state': 'no-owner-and-no-process', 'activated_for_cleanup': False}
        release.validate_plasma_cleanup_evidence(absent, plasma_uart(absent))
        with self.assertRaises(ValueError):
            release.validate_plasma_cleanup_evidence(absent, transcript)
        for role in ('activitymanager', 'kded'):
            line = f'KAMOME_DESKTOP_SERVICE_ABSENT role={role} reason=no-owner-and-no-process\n'
            actual = plasma_uart(absent)
            with self.subTest(service=role, order='before-kwin'), self.assertRaises(ValueError):
                release.validate_plasma_cleanup_evidence(absent, line + actual.replace(line, ''))

    def test_source_boundary_excludes_only_desktop_apk_download_cache(self):
        with tempfile.TemporaryDirectory() as temporary, patch.object(release, 'ROOT', Path(temporary)):
            root = Path(temporary)
            included = ('Makefile', 'README.md', 'ThirdParty/desktop/PACKAGES.json',
                        'ThirdParty/desktop/README.md', 'ThirdParty/desktop/LICENSE',
                        'ThirdParty/desktop/distfiles/README.md', 'ThirdParty/musl.tar.gz',
                        'User/desktop/qt_window.cpp', 'scripts/build_desktop.sh')
            excluded = ('ThirdParty/desktop/distfiles/large-compiler.apk',
                        'ThirdParty/desktop/distfiles/runtime.apk')
            for relative in (*included, *excluded):
                path = root / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(b'unit-test-only')
            actual = {path.relative_to(root).as_posix() for path in release.source_paths()}
            self.assertEqual(actual, set(included))


if __name__ == '__main__':
    unittest.main(verbosity=2)
