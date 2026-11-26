#!/usr/bin/env python3
"""Package a fully verified, unchanged Kamome release and its exact evidence.

There is no bypass for failed gates. Use package_checkpoint.py for a clearly
labelled development snapshot while container acceptance remains incomplete.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timezone
import hashlib
import json
from pathlib import Path
import re
import zipfile

from verify_release import (
    DBUS_REPORT, DESKTOP_GATES, DESKTOP_SCREENSHOTS, DESKTOP_SCREENSHOT_GROUPS, DOCKER_REPORT, PLASMA_REPORT,
    GUEST_GATES, NATIVE_GATES, TOOL_GATES, ROOT, VERSION,
    digest, project_path, source_paths, validate_cache_evidence, validate_release_report, validate_session_teardown,
)


def metadata(path: Path) -> dict:
    return {'path': path.relative_to(ROOT).as_posix(),
            'bytes': path.stat().st_size, 'sha256': digest(path)}


NATIVE_COUNT_PATTERNS = {
    'vfs-host': r'PASS VFS/TTY/IPC native: ([1-9][0-9]*) assertions(?:; .+)?',
    'heap-host': r'PASS production heap regression: ([1-9][0-9]*) assertions',
    'entropy-host': r'PASS entropy native: ([1-9][0-9]*) checks(?:; .+)?',
    'cgroups-host': r'cgroup devices regression: ([1-9][0-9]*) assertions passed',
    'namespaces-host': r'PASS ([1-9][0-9]*) PID/UTS/network/IPC .+ checks',
    'procfiles-host': r'PASS ([1-9][0-9]*) dynamic proc/sysinfo .+ checks',
}

RELEASE_SCOPE = {
    'complete_posix': False, 'tested_user_pthreads': True, 'real_rust_shell': True,
    'pid1_supervision': True, 'wayland_core_and_shared_buffers': True, 'wayland_desktop': False,
    'systemd_compatible': False, 'docker_bounded_container_profile': True,
    'docker_default_profile': False, 'posix_message_queues': True,
    'devpts_and_pty_endpoints': True, 'pty_controlling_terminal': False,
    'ipv4_loopback': True, 'external_networking': False,
    'dynamic_linker': True, 'virtio_gpu_and_evdev': True, 'graphics_qt': True,
    'dbus_session': True, 'qt_wayland_compositor_bridge': True,
    'kde_shared_data_cache': True,
    'kwin_nested_wayland': True, 'kwin_plasma': True,
    'persistent_disk': False, 'smp': False,
}


def native_assertion_count(name: str, text: str) -> int:
    pattern = NATIVE_COUNT_PATTERNS.get(name)
    if pattern is None:
        raise ValueError(f'unrecognized native count format for {name}')
    if name == 'vfs-host':
        # The same production VM/VFS suite runs in two fresh processes. Both
        # profiles must finish; arbitrary duplicate summaries cannot substitute
        # for the separate optional-archive address-space configuration.
        records = [line for line in text.splitlines()
                   if line.startswith(('PASS memory layout profile=', 'PASS VFS/TTY/IPC native:'))]
        normal = 'PASS memory layout profile=normal pool_pages=262144 permanent_pages=1027'
        desktop = 'PASS memory layout profile=desktop pool_pages=262144 permanent_pages=1027'
        if len(records) != 4 or records[0] != normal or records[2] != desktop:
            raise ValueError('missing or ambiguous normal/desktop memory profiles in vfs-host')
        counts = [re.fullmatch(pattern, records[index]) for index in (1, 3)]
        if any(match is None for match in counts):
            raise ValueError('missing or invalid native assertion count for a vfs-host memory profile')
        return sum(int(match.group(1)) for match in counts)
    # Counts describe the one successful summary emitted by this exact suite.
    # Diagnostic numbers, another suite's output and concatenated runs are not
    # substitutes for that summary. Release/evidence validation remains separate.
    matches = [match for line in text.splitlines()
               if (match := re.fullmatch(pattern, line)) is not None]
    if len(matches) != 1:
        raise ValueError(f'missing or ambiguous native assertion/check count in {name}')
    return int(matches[0].group(1))


def assertion_counts() -> dict[str, int]:
    counts = {}
    for name, _ in NATIVE_GATES:
        text = (ROOT / 'build' / f'{name}-results.txt').read_text()
        counts[name] = native_assertion_count(name, text)
    return counts


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, default=ROOT.parent / f'Kamome-{VERSION}.zip')
    args = parser.parse_args()
    output = args.output.resolve()
    if output.is_relative_to(ROOT) and not output.is_relative_to(ROOT / 'build'):
        parser.error('write the archive outside the source tree or under build/')
    try:
        report_path = ROOT / 'build/release-results.json'
        report = json.loads(report_path.read_text())
        validate_release_report(report)
        counts = assertion_counts()
        docker = json.loads(project_path(DOCKER_REPORT).read_text())
        dbus = json.loads(project_path(DBUS_REPORT).read_text())
        cache = validate_cache_evidence(project_path('build/cache-uart.log').read_text(),
                                        project_path('build/cache-results.txt').read_text())
        sessions = {}
        for name in ('compositor', 'kwin'):
            if name in DESKTOP_GATES:
                sessions[name] = {
                    **validate_session_teardown(name, project_path(f'build/{name}-uart.log').read_text(),
                                                project_path(f'build/{name}-results.txt').read_text()),
                    'uart': f'build/{name}-uart.log', 'screenshots': list(DESKTOP_SCREENSHOT_GROUPS[name]),
                }
        plasma = json.loads(project_path(PLASMA_REPORT).read_text()) if 'plasma' in DESKTOP_GATES else None
    except (OSError, ValueError, KeyError, TypeError) as error:
        parser.error(str(error))

    sources = source_paths()
    recorded_hashes = {
        **report['source_inputs_sha256'],
        **report['build_inputs_sha256'],
        **report['evidence_sha256'],
        'build/release-results.json': digest(report_path),
    }
    artifacts = [project_path(relative) for relative in
                 (*report['build_inputs_sha256'], *report['evidence_sha256'], 'build/release-results.json')]
    kernel = ROOT / 'build/kernel.elf'
    info = {
        'project': 'Kamome', 'version': VERSION, 'artifact_kind': 'verified-release',
        'validated_on': datetime.fromisoformat(report['finished_utc']).astimezone(timezone.utc).isoformat(),
        'validation_timezone': 'UTC',
        'target': {
            'machine': 'virt,secure=off,virtualization=off,gic-version=2', 'cpu': 'cortex-a53',
            'ram_mib': 2048, 'cpus': 1, 'kernel_el': 1, 'user_el': 0, 'entry': '0x40200000',
            'kernel_heap_mib': 256, 'physical_page_pool_mib': 1024,
            'entropy': 'modern virtio-mmio RNG', 'init': '/sbin/init', 'default_shell': '/bin/sh -i',
            'rust_shell': '/bin/yash3', 'rescue_bootarg': 'kamome.rescue=1',
        },
        'toolchain': report['tool_versions'],
        'tool_environment': report['configuration']['environment'],
        'kernel': metadata(kernel),
        'embedded_images': report['embedded_images'],
        'upstream': json.loads((ROOT / 'build/upstream/manifest.json').read_text()),
        'wayland': json.loads((ROOT / 'build/wayland/manifest.json').read_text()),
        'go': json.loads((ROOT / 'build/go/manifest.json').read_text()),
        'docker': {
            'images': json.loads((ROOT / 'build/docker/images-manifest.json').read_text()),
            'acceptance_report': DOCKER_REPORT, 'container_passed': docker['container_passed'],
            'scope': docker['scope'], 'required_lifecycle': 'exec, logs, stop, start, second exec, force-remove',
        },
        'desktop': {
            'target': {'ram_mib': 3072, 'cpus': 1, 'bootarg': 'kamome.desktop=1',
                       'archive_physical_address': '0xc0000000',
                       'devices': ['virtio-gpu-device', 'virtio-keyboard-device', 'virtio-mouse-device'],
                       'init': '/sbin/init', 'qt_platforms': ['linuxfb', 'wayland'],
                       'renderer': 'software', 'presentation': 'Qt Wayland bridge to LinuxFB and virtio GPU'},
            'runtime': report['external_runtime'],
            'upstream_package_lock': 'ThirdParty/desktop/PACKAGES.json',
            'required_gates': list(DESKTOP_GATES),
            'dbus': {'acceptance_report': DBUS_REPORT, 'session_passed': dbus['session_passed'],
                     'version': dbus['upstream_dbus_version'], 'cycles': dbus['cycles']},
            'cache': {**cache, 'uart': 'build/cache-uart.log', 'results': 'build/cache-results.txt'},
            'sessions': sessions,
            'plasma': ({'acceptance_report': PLASMA_REPORT, 'session_passed': plasma['session_passed'],
                        'processes': plasma['processes'], 'phases': plasma['phases'],
                        'process_inventory': plasma['process_inventory'],
                        'activitymanager_cleanup': plasma['activitymanager_cleanup'],
                        'kded_cleanup': plasma['kded_cleanup']}
                       if plasma is not None else {'session_passed': False}),
            'screenshots': [metadata(project_path(path)) for path in DESKTOP_SCREENSHOTS],
        },
        'system_images': [metadata(path) for path in artifacts if path.parent == ROOT / 'build/system'
                          and path.suffix == '.elf'],
        'verification': {
            'report': 'build/release-results.json',
            'qemu_suites': len(GUEST_GATES), 'native_suites': len(NATIVE_GATES), 'tool_suites': len(TOOL_GATES),
            'native_assertions': counts, 'all_gates_passed': True,
            'source_inputs_unchanged': True, 'build_inputs_unchanged': True,
            'embedded_payloads_match_kernel': True, 'evidence_hashes_checked': True,
            'external_archive_records_match_manifest_and_components': True,
        },
        'scope': dict(RELEASE_SCOPE),
        'rebuild': 'SWIFTC=/absolute/path/to/swiftc KAMOME_DOCKER_COMPONENTS=all make build',
        'desktop_rebuild': 'CLANG=/absolute/path/to/clang make ' + {
            'qt': 'desktop-build', 'compositor': 'compositor-build', 'kde': 'kde-build',
        }[json.loads(project_path('build/desktop/archive-manifest.json').read_text())['profile']],
        'verify': 'SWIFTC=/absolute/path/to/swiftc QEMU=/absolute/path/to/qemu-system-aarch64 make verify-release',
        'run': 'bash scripts/run.sh',
        'desktop_run': 'bash scripts/run_desktop.sh',
        'notes': [
            'Source, tests, documentation, pinned third-party inputs and licenses are included.',
            'Compiler/QEMU executables, expanded build trees and compiler caches are not included.',
            'The pinned official Docker archive and compiler bootstraps may need verified downloads when rebuilding.',
            'User programs execute at EL0 on the Swift kernel under full-system QEMU.',
            'The Docker gate requires real Engine import, container isolation, exit status and lifecycle operations.',
            'Docker scope is vfs, network none, cgroup v1 devices and explicit seccomp=unconfined.',
            'The wayland gate verifies core protocol/shared buffers; the compositor gate requires the real Qt Wayland software bridge.',
            'The 3072 MiB desktop profile boots an immutable external runtime.kar at 0xc0000000; default boot uses 2048 MiB.',
            'Dynamic musl/DSO/TLS, virtio GPU/evdev, upstream D-Bus sessions and actual Qt LinuxFB input/rendering are required gates.',
            'The cache gate requires actual upstream KF6 file-backed/anonymous insert-find, ICU timezone resource lookup and unconnected libpulse client fallback/dispatch, all four modes twice with exact resource recovery.',
            'The libpulse prerequisite gate creates and releases real client contexts; it does not claim a running PulseAudio service or audio hardware.',
            'The KDE runtime includes the complete MIME database generated by the pinned original shared-mime-info 2.4 tool, with every type XML, input/source identities and original license.',
            'The compositor gate requires a Wayland Qt client, real keyboard/mouse input and complete wrapper/child teardown with saved PID and wait-status evidence.',
            'The KWin gate requires real upstream KWin nested on the native Qt Wayland bridge, with keyboard/mouse input and complete process teardown.',
            'The narrow KWayland legacy-pointer frame compatibility patch and its official source/build provenance are recorded separately from unmodified Alpine runtime libraries.',
            'The separate Plasma gate requires actual desktop/panel objects, a visible mouse-operated launcher, normal session shutdown, ActivityManager/KDED quit/absence and exact full-PID-set recovery.',
            'kwin_plasma covers this single-output software session; wayland_desktop remains false for unrestricted complete desktop support. The separate desktop-power-test exercises graphical shutdown when the power bridge is installed.',
            'This software display route does not claim DRM/KMS, hardware acceleration, systemd or complete Linux/POSIX compatibility.',
            'The archive, component outputs/manifests and actual GPU screenshots are included; expanded sysroots are not.',
            'Desktop APK download caches are excluded. Rebuilding fetches the exact URL/SHA-256-pinned packages in ThirdParty/desktop/PACKAGES.json.',
            'Relocated QEMU installations may require the recorded QEMU_MODULE_DIR and LD_LIBRARY_PATH environment settings.',
            'The implementation remains bounded; no complete POSIX or Linux compatibility claim is made.',
        ],
    }
    info_path = ROOT / 'build/BUILD_INFO.json'
    info_path.write_text(json.dumps(info, indent=2, ensure_ascii=False) + '\n')
    artifacts.append(info_path)
    recorded_hashes[info_path.relative_to(ROOT).as_posix()] = digest(info_path)

    def checksum_file(filename: str, paths: list[Path]) -> Path:
        path = ROOT / 'build' / filename
        path.write_text(''.join(f'{digest(item)}  {item.relative_to(ROOT).as_posix()}\n'
                               for item in sorted(set(paths))))
        recorded_hashes[path.relative_to(ROOT).as_posix()] = digest(path)
        return path

    artifacts.append(checksum_file('checksums.sha256', artifacts))
    artifacts.append(checksum_file('source-checksums.sha256', sources))
    files = sorted(set(sources + artifacts))
    output.parent.mkdir(parents=True, exist_ok=True)
    temporary = output.with_suffix(output.suffix + '.tmp')
    try:
        with zipfile.ZipFile(temporary, 'w', compression=zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
            for path in files:
                archive.write(path, 'kamome/' + path.relative_to(ROOT).as_posix())
        with zipfile.ZipFile(temporary) as archive:
            if archive.testzip() is not None:
                raise ValueError('ZIP CRC verification failed')
            for relative, expected in recorded_hashes.items():
                value = hashlib.sha256()
                with archive.open('kamome/' + relative) as file:
                    for block in iter(lambda: file.read(1024 * 1024), b''):
                        value.update(block)
                if value.hexdigest() != expected:
                    raise ValueError(f'packaged file changed from verified contents: {relative}')
        # A concurrent edit, relink or evidence rewrite cannot publish an archive.
        validate_release_report(report)
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)
    print(json.dumps({
        'file': str(output), 'bytes': output.stat().st_size, 'sha256': digest(output),
        'entries': len(files), 'kernel_sha256': report['kernel_sha256'],
        'artifact_kind': 'verified-release', 'docker_container_passed': True,
        'desktop_prerequisites_passed': True, 'qt_wayland_compositor_passed': True,
        'kwin_nested_wayland_passed': RELEASE_SCOPE['kwin_nested_wayland'],
        'kwin_plasma_passed': RELEASE_SCOPE['kwin_plasma'],
    }, indent=2))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
