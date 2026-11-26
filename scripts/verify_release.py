#!/usr/bin/env python3
"""Run complete release gates against one unchanged kernel and source snapshot.

This does not build. --list prints the plan without running gates or changing
evidence. A release requires actual Docker container execution and lifecycle;
version/API/import checks and --allow-blocked are never substitutes.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from datetime import datetime, timezone
import hashlib
import json
import mmap
import os
from pathlib import Path, PurePosixPath
import platform
import posixpath
import re
import shutil
import signal
import struct
import subprocess
import sys
import threading
import time
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
# Use the same complete-UART parser as the actual desktop/Plasma harnesses.
# Structured kernel diagnostics may interrupt a shell echo mid-line.
sys.path.insert(0, str(ROOT / 'Tests'))
from test_desktop import unexpected_kernel_events
from test_cache import (MARKERS as CACHE_MARKERS, BEGIN_MARKERS as CACHE_BEGIN_MARKERS,
                        TIMEZONE_NAMES as CACHE_TIMEZONE_NAMES, recovery_summary as cache_recovery_summary,
                        QT_SYSTEM_TIMEZONE_RESULT as CACHE_SYSTEM_TIMEZONE_RESULT,
                        QT_SYSTEM_TIMEZONE_PASS as CACHE_SYSTEM_TIMEZONE_PASS,
                        system_timezone_evidence, pulse_client_evidence)
from test_mmap import ARCHIVE_MARKERS as MMAP_ARCHIVE_MARKERS, archive_boundary_result
from test_qemu import TestFailure

VERSION = '0.5'
REPORT_SCHEMA = 3
DOCKER_REPORT = 'build/docker-release-report.json'
DOCKER_UART = 'build/docker-uart.log'
DBUS_REPORT = 'build/dbus-release-report.json'
PLASMA_REPORT = 'build/plasma-release-report.json'
RUNTIME_ARCHIVE = 'build/desktop/runtime.kar'
RUNTIME_MANIFEST = 'build/desktop/archive-manifest.json'
DESKTOP_MANIFESTS = (
    'build/desktop/application-manifest.json', 'build/dynamic/manifest.json',
    'build/graphics/manifest.json', 'build/dbus/manifest.json',
)
DESKTOP_PROFILE_MANIFESTS = {
    'qt': (), 'compositor': ('build/compositor/manifest.json',),
    'kde': ('build/compositor/manifest.json', 'build/kwayland/manifest.json',
            'build/cache-probe/manifest.json', 'build/mime/manifest.json'),
}
DESKTOP_TOOLS_MANIFEST = 'build/desktop-tools/manifest.json'
DESKTOP_POWER_MANIFEST = 'build/desktop-power/manifest.json'
MIME_BUILD_INPUTS = ('scripts/build_mime.py', 'scripts/prepare_kwayland_tools.py',
                     'scripts/fetch_desktop.py', 'ThirdParty/mime/TOOLS.json',
                     'ThirdParty/mime/shared-mime-info-2.4.tar.gz', 'ThirdParty/mime/COPYING')
MIME_INDEX_FILES = ('aliases', 'generic-icons', 'globs', 'globs2', 'icons', 'magic',
                    'mime.cache', 'subclasses', 'treemagic', 'types', 'version', 'XMLnamespaces')
DESKTOP_GATES = ('dynamic', 'graphics', 'dbus', 'cache', 'desktop', 'compositor', 'kwin', 'plasma')
DESKTOP_SESSION_MODES = {'desktop': 'qt', 'compositor': 'wayland', 'kwin': 'kwin'}
DESKTOP_SCREENSHOT_GROUPS = {
    'graphics': ('build/graphics-screen.ppm',),
    'desktop': ('build/desktop-screen.ppm', 'build/desktop-input-screen.ppm'),
    'compositor': ('build/compositor-screen.ppm', 'build/compositor-input-screen.ppm'),
    'kwin': ('build/kwin-screen.ppm', 'build/kwin-input-screen.ppm'),
    'plasma': ('build/plasma-screen.ppm', 'build/plasma-screen-menu.ppm', 'build/plasma-screen-closed.ppm'),
}
DESKTOP_SCREENSHOTS = tuple(path for name in DESKTOP_GATES for path in DESKTOP_SCREENSHOT_GROUPS.get(name, ()))
DESKTOP_REQUIRED_FILES = (
    '/bin/dynamic-test', '/bin/dynamic-missing', '/lib/ld-kamome-test.so.1',
    '/lib/dynamic/libdynamic-base.so', '/lib/dynamic/libdynamic-plugin.so',
    '/bin/graphics-test', '/usr/bin/dbus-daemon', '/usr/bin/dbus-send',
    '/usr/libexec/kamome/dbus-auth-test', '/share/kamome/dbus-session.conf',
    '/usr/bin/kamome-cache-probe',
    '/usr/share/applications/org.kde.plasmashell.desktop',
    '/usr/lib/libexec/kf6/kioworker',
    '/usr/lib/qt6/plugins/kf6/kio/desktop.so',
    '/usr/lib/qt6/plugins/kf6/kio/kio_file.so',
    '/usr/lib/qt6/plugins/kf6/kded/desktopnotifier.so',
    '/usr/share/kio_desktop/directory.desktop',
    '/usr/share/kio_desktop/directory.trash',
    '/usr/bin/kamome-qt-check', '/share/kamome/start-qt.sh', '/etc/fonts/kamome-fonts.conf',
    '/lib/ld-musl-aarch64.so.1', '/usr/lib/qt6/plugins/platforms/libqlinuxfb.so',
    '/usr/share/fonts/dejavu/DejaVuSans.ttf', '/usr/share/fonts/dejavu/DejaVuSansMono.ttf',
)
DESKTOP_REQUIRED_SYMLINKS = {
    'kde': {'/etc/localtime': '/usr/share/zoneinfo/Etc/UTC'},
}
TOOL_ENVIRONMENT = ('QEMU_MODULE_DIR', 'LD_LIBRARY_PATH')
DOCKER_PHASES = (
    'boot', 'version:docker', 'version:dockerd', 'version:containerd',
    'version:runc', 'daemon-config', 'engine-api', 'image-import',
    'container-isolation', 'container-exit-status', 'container-lifecycle',
)
GUEST_GATES = (
    ('test', 'test_qemu.py', ()),
    ('stress', 'test_qemu.py', ('--stress',)),
    ('posix', 'test_posix.py', ()),
    ('posix-stress', 'test_posix.py', ('--stress',)),
    ('shell', 'test_shell.py', ()),
    ('shell-stress', 'test_shell.py', ('--stress',)),
    ('signal', 'test_signals.py', ('--cycles', '2')),
    ('pthread', 'test_pthreads.py', ('--cycles', '3')),
    ('ipc', 'test_ipc.py', ('--cycles', '2')),
    ('rust-shell', 'test_rust_shell.py', ()),
    ('init', 'test_init.py', ()),
    ('mmap', 'test_mmap.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2')),
    ('wayland', 'test_wayland.py', ('--cycles', '2')),
    ('linux-memory', 'test_linux_memory.py', ('--cycles', '2')),
    ('process-control', 'test_process_control.py', ('--cycles', '2')),
    ('netlink', 'test_netlink.py', ('--cycles', '2')),
    ('namespaces', 'test_namespace_guest.py', ('--cycles', '2')),
    ('filesystem', 'test_filesystem.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2')),
    ('devices', 'test_devices.py', ('--cycles', '2')),
    ('nsfs', 'test_nsfs.py', ('--cycles', '2')),
    ('proc-tasks', 'test_proc_tasks.py', ('--cycles', '2')),
    ('mqueue', 'test_mqueues.py', ('--cycles', '2')),
    ('exec', 'test_exec.py', ('--cycles', '2')),
    ('seqpacket', 'test_seqpacket.py', ('--cycles', '2')),
    ('devpts', 'test_devpts.py', ('--cycles', '2')),
    ('go', 'test_go.py', ('--mode', 'all', '--cycles', '2')),
    ('docker', 'test_docker.py', ('--phase', 'container', '--report', DOCKER_REPORT)),
    ('docker-init', 'test_docker_init.py', ()),
    ('dynamic', 'test_dynamic.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2')),
    ('graphics', 'test_graphics.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2',
                                    '--screenshot', DESKTOP_SCREENSHOTS[0])),
    ('dbus', 'test_dbus.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2', '--report', DBUS_REPORT)),
    ('cache', 'test_cache.py', ('--archive', RUNTIME_ARCHIVE, '--cycles', '2')),
    ('desktop', 'test_desktop.py', ('--archive', RUNTIME_ARCHIVE, '--session', 'qt',
                                  '--screenshot', DESKTOP_SCREENSHOT_GROUPS['desktop'][0],
                                  '--input-screenshot', DESKTOP_SCREENSHOT_GROUPS['desktop'][1])),
    ('compositor', 'test_desktop.py', ('--archive', RUNTIME_ARCHIVE, '--session', 'wayland',
                                     '--screenshot', DESKTOP_SCREENSHOT_GROUPS['compositor'][0],
                                     '--input-screenshot', DESKTOP_SCREENSHOT_GROUPS['compositor'][1])),
    ('kwin', 'test_desktop.py', ('--archive', RUNTIME_ARCHIVE, '--session', 'kwin',
                               '--screenshot', DESKTOP_SCREENSHOT_GROUPS['kwin'][0],
                               '--input-screenshot', DESKTOP_SCREENSHOT_GROUPS['kwin'][1])),
    ('plasma', 'test_plasma.py', ('--archive', RUNTIME_ARCHIVE, '--report', PLASMA_REPORT,
                               '--screenshot', DESKTOP_SCREENSHOT_GROUPS['plasma'][0])),
    ('boot-archive', 'test_boot_archive.py', ()),
)
NATIVE_GATES = (
    ('vfs-host', ('bash', 'Tests/host_vfs/run.sh')),
    ('heap-host', ('bash', 'Tests/host_heap/run.sh')),
    ('entropy-host', ('bash', 'Tests/host_entropy/run.sh')),
    ('cgroups-host', ('bash', 'Tests/host_cgroups/run.sh')),
    ('namespaces-host', ('python', 'Tests/test_namespaces.py')),
    ('procfiles-host', ('python', 'Tests/test_procfiles.py')),
)
TOOL_GATES = (('release-tools', ('python', 'Tests/test_release_tools.py')),)
GATE_NAMES = tuple(gate[0] for gate in (*GUEST_GATES, *NATIVE_GATES, *TOOL_GATES))
SYSTEM_IMAGES = (
    'init', 'initctl', 'init_test', 'timer_test', 'mmap_test', 'linux_memory_test',
    'process_control_test', 'netlink_test', 'namespace_test', 'filesystem_test',
    'device_test', 'nsfs_test', 'mqueue_test', 'exec_test', 'seqpacket_test', 'devpts_test', 'proc_task_test',
)
DOCKER_COMPONENTS = ('cli', 'daemon', 'containerd', 'shim', 'runc', 'init', 'proxy', 'ctr')
IMAGE_ASSEMBLIES = (
    'build/user/blobs.S', 'build/upstream/images.S', 'build/system/images.S',
    'build/wayland/images.S', 'build/go/images.S', 'build/docker/images.S',
)
BUILD_METADATA = (
    'build/kernel.elf', 'build/kernel.map', 'build/toolchain.txt',
    'build/build-receipt.json',
    'build/upstream/manifest.json', 'build/upstream/applets.txt', 'build/upstream/busybox.config',
    'build/wayland/manifest.json', 'build/go/manifest.json',
    'build/docker/images-manifest.json', 'build/docker/upstream-manifest.json',
    'build/docker/kamome-busybox-rootfs.json',
    RUNTIME_ARCHIVE, RUNTIME_MANIFEST, *DESKTOP_MANIFESTS,
)


def digest(path: Path) -> str:
    value = hashlib.sha256()
    with path.open('rb') as file:
        for block in iter(lambda: file.read(1024 * 1024), b''):
            value.update(block)
    return value.hexdigest()


def project_path(relative: str) -> Path:
    path = Path(relative)
    if path.is_absolute() or '..' in path.parts or not path.parts:
        raise ValueError(f'invalid project-relative evidence path: {relative}')
    result = ROOT / path
    if result.is_symlink() or not result.resolve().is_relative_to(ROOT.resolve()):
        raise ValueError(f'evidence path escapes the project or is a symlink: {relative}')
    return result


def guest_path(value: str) -> str:
    if not isinstance(value, str) or '\0' in value:
        raise ValueError('invalid desktop guest path')
    path = PurePosixPath(value)
    if path.anchor != '/' or str(path) != value or len(path.parts) < 2 \
            or any(part in ('.', '..') for part in path.parts[1:]) \
            or len(value.encode()) > 256 or any(len(part.encode()) > 127 for part in path.parts[1:]):
        raise ValueError(f'noncanonical or oversized desktop guest path: {value}')
    return value


def desktop_manifest_paths(manifest: dict | None = None) -> tuple[str, ...]:
    if manifest is None:
        manifest = json.loads(project_path(RUNTIME_MANIFEST).read_text())
    if not isinstance(manifest, dict) or manifest.get('profile') not in DESKTOP_PROFILE_MANIFESTS:
        raise ValueError('unrecognized full desktop archive profile')
    components = (*DESKTOP_MANIFESTS, *DESKTOP_PROFILE_MANIFESTS[manifest['profile']])
    for field, path in (('desktop_tools', DESKTOP_TOOLS_MANIFEST), ('desktop_power', DESKTOP_POWER_MANIFEST)):
        if manifest.get(field) is True:
            if manifest['profile'] != 'kde':
                raise ValueError(f'{field} requires the KDE archive profile')
            components += (path,)
    return components


def desktop_components(manifests: tuple[str, ...] | None = None) -> tuple[dict[str, dict], set[str]]:
    """Pin only the named outputs/configuration, never an expanded sysroot."""
    entries: dict[str, dict] = {}
    sources: set[str] = set()
    for relative in desktop_manifest_paths() if manifests is None else manifests:
        manifest = json.loads(project_path(relative).read_text())
        if not isinstance(manifest, dict) or manifest.get('schema') != 1 \
                or not isinstance(manifest.get('files'), dict) or not manifest['files']:
            raise ValueError(f'invalid desktop component manifest: {relative}')
        for name, item in manifest['files'].items():
            guest_path(name)
            if name in entries or not isinstance(item, dict):
                raise ValueError(f'duplicate or invalid desktop component: {name}')
            if 'symlink' in item:
                target = item['symlink']
                if not isinstance(target, str) or not target or '\0' in target or len(target.encode()) > 256:
                    raise ValueError(f'invalid component symlink: {name}')
                data = target.encode()
                entries[name] = {'path': name, 'kind': 3, 'mode': 0o777, 'bytes': len(data),
                                 'sha256': hashlib.sha256(data).hexdigest(), 'target': target}
                continue
            source = item.get('path')
            if not isinstance(source, str) or not source.startswith(('build/', 'User/')) \
                    or '/sysroot/' in source or '/musl/' in source:
                raise ValueError(f'component must name an isolated artifact or source fixture: {name}')
            path = project_path(source)
            mode = item.get('mode')
            if type(mode) is not int or mode & ~0o777 or type(item.get('bytes')) is not int \
                    or item['bytes'] != path.stat().st_size or item.get('sha256') != digest(path):
                raise ValueError(f'desktop component differs from its named artifact: {name}')
            entries[name] = {'path': name, 'kind': 1, 'mode': mode, 'bytes': item['bytes'],
                             'sha256': item['sha256'], 'source': source}
            sources.add(source)
        if relative == 'build/mime/manifest.json':
            validate_mime_component(manifest)
    return entries, sources


def validate_mime_component(manifest: dict) -> None:
    """Retain every real generated type and its independently pinned recipe."""
    lock = json.loads(project_path('ThirdParty/mime/TOOLS.json').read_text())
    if manifest.get('generator') != {
            'name': 'update-mime-database', 'version': '2.4', 'package': 'shared-mime-info-2.4-r6',
            'elf_sha256': lock['executed_files']['usr/bin/update-mime-database']['sha256']} \
            or manifest.get('input_xml') != lock['input_xml']:
        raise ValueError('MIME component differs from its pinned original tool or input XML')
    inputs = manifest.get('build_inputs')
    if not isinstance(inputs, list) or [item.get('path') for item in inputs if isinstance(item, dict)] != list(MIME_BUILD_INPUTS):
        raise ValueError('MIME component lacks its complete source and build recipe identities')
    for item in inputs:
        path = project_path(item['path'])
        if item.get('bytes') != path.stat().st_size or item.get('sha256') != digest(path):
            raise ValueError('MIME source or recipe changed after generation: ' + item['path'])
    files = manifest['files']
    prefix = '/usr/share/mime/'
    original = files.get(prefix + 'packages/freedesktop.org.xml', {})
    if any(original.get(key) != lock['input_xml'][key] for key in ('bytes', 'sha256')):
        raise ValueError('MIME component did not retain the original locked package XML')
    namespace = '{http://www.freedesktop.org/standards/shared-mime-info}'
    try:
        declared = {entry.attrib['type'] for entry in ET.parse(project_path(original['path'])).getroot()
                    if entry.tag == namespace + 'mime-type'}
        lines = project_path(files[prefix + 'types']['path']).read_text().splitlines()
        types = set(lines)
        expected = {prefix + name for name in MIME_INDEX_FILES}
        expected |= {prefix + name.lower() + '.xml' for name in types}
        expected |= {prefix + 'packages/freedesktop.org.xml', '/usr/share/licenses/shared-mime-info/COPYING'}
        if not declared or types != declared or len(types) != len(lines) \
                or type(manifest.get('complete_type_count')) is not int \
                or manifest['complete_type_count'] != len(types) or set(files) != expected:
            raise ValueError('MIME component omits or adds generated types or complete database files')
        for name in types:
            document = ET.parse(project_path(files[prefix + name.lower() + '.xml']['path'])).getroot()
            if document.tag != namespace + 'mime-type' or document.get('type') != name:
                raise ValueError('MIME generated document does not describe its original type: ' + name)
        if project_path(files[prefix + 'version']['path']).read_text().strip() != '2.4' \
                or project_path(files['/usr/share/licenses/shared-mime-info/COPYING']['path']).read_bytes() \
                != project_path('ThirdParty/mime/COPYING').read_bytes():
            raise ValueError('MIME component lacks the upstream database version or original license')
    except (ET.ParseError, KeyError) as error:
        raise ValueError('MIME component contains incomplete or invalid original/generated XML') from error


def resolve_archive_link(name: str, records: dict[str, dict]) -> dict:
    """Resolve within the archive only; a host filesystem must never participate."""
    for _ in range(41):
        parts = PurePosixPath(guest_path(name)).parts[1:]
        for index in range(len(parts)):
            prefix = '/' + '/'.join(parts[:index + 1])
            record = records.get(prefix)
            if record is None:
                raise ValueError(f'dangling desktop archive symlink: {name}')
            if record['kind'] == 3:
                name = posixpath.normpath(posixpath.join(posixpath.dirname(prefix),
                    record['target'], *parts[index + 1:]))
                break
            if index != len(parts) - 1 and record['kind'] != 2:
                raise ValueError(f'desktop symlink traverses a non-directory: {name}')
        else:
            return record
    raise ValueError(f'cyclic desktop archive symlink: {name}')


def archive_records(archive: Path, manifest: dict) -> list[dict]:
    """Read the actual boot bytes, not an index which merely claims their hash."""
    header = struct.Struct('<8sIIQII')
    record_header = struct.Struct('<IIIIQQ')
    if not isinstance(manifest, dict) or not isinstance(manifest.get('files'), list) \
            or manifest.get('bytes') != archive.stat().st_size or manifest.get('sha256') != digest(archive):
        raise ValueError('desktop archive does not match its manifest identity')
    records: list[dict] = []
    seen: dict[str, dict] = {}
    if archive.stat().st_size < header.size:
        raise ValueError('truncated desktop archive header')
    with archive.open('rb') as stream, mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
        magic, version, header_size, total, count, reserved = header.unpack_from(data)
        if (magic, version, header_size, reserved) != (b'KAMOMEAR', 1, header.size, 0) \
                or total != len(data) or total > 1024 * 1024 * 1024 \
                or not 0 < count < 7680 or count != len(manifest['files']):
            raise ValueError('invalid desktop archive header, record count or memory bound')
        offset = header.size
        for index in range(count):
            if offset > total - record_header.size:
                raise ValueError('truncated desktop archive record')
            kind, mode, path_bytes, reserved, size, span = record_header.unpack_from(data, offset)
            payload_at = (record_header.size + path_bytes + 15) & ~15
            expected_span = (payload_at + size + 15) & ~15
            if kind not in (1, 2, 3) or mode & ~0o777 or reserved != 0 \
                    or not 2 <= path_bytes <= 256 or size > 256 * 1024 * 1024 \
                    or span != expected_span or span > total - offset:
                raise ValueError('invalid desktop archive record boundary, kind, mode or size')
            name = guest_path(data[offset + record_header.size:offset + record_header.size + path_bytes].decode())
            parent = str(PurePosixPath(name).parent)
            if name in seen or (parent != '/' and (parent not in seen or seen[parent]['kind'] != 2)):
                raise ValueError(f'duplicate or unordered desktop archive path: {name}')
            if kind == 2 and size != 0 or kind == 3 and not 0 < size <= 256:
                raise ValueError(f'invalid directory/symlink payload: {name}')
            first = offset + payload_at
            if any(data[offset + record_header.size + path_bytes:first]) \
                    or any(data[first + size:offset + span]):
                raise ValueError(f'nonzero desktop archive padding: {name}')
            value = hashlib.sha256()
            for at in range(first, first + size, 1024 * 1024):
                value.update(data[at:min(first + size, at + 1024 * 1024)])
            actual = {'path': name, 'kind': kind, 'mode': mode, 'bytes': size, 'sha256': value.hexdigest()}
            expected = manifest['files'][index]
            if not isinstance(expected, dict) or any(expected.get(key) != val for key, val in actual.items()):
                raise ValueError(f'desktop archive record differs from its manifest: {name}')
            if kind == 3:
                target = data[first:first + size].decode()
                if '\0' in target:
                    raise ValueError(f'invalid desktop archive symlink: {name}')
                actual['target'] = target
            if 'source' in expected:
                if kind != 1 or not isinstance(expected['source'], str):
                    raise ValueError(f'invalid desktop archive source identity: {name}')
                actual['source'] = expected['source']
            records.append(actual)
            seen[name] = actual
            offset += span
        if offset != total:
            raise ValueError('unindexed trailing desktop archive bytes')
    for record in records:
        if record['kind'] == 3:
            resolve_archive_link(record['path'], seen)
    return records


def desktop_runtime() -> dict:
    manifest = json.loads(project_path(RUNTIME_MANIFEST).read_text())
    manifests = desktop_manifest_paths(manifest)
    if not isinstance(manifest, dict) or any(manifest.get(key) != value for key, value in (
            ('schema', 1), ('path', RUNTIME_ARCHIVE),
            ('physical_address', '0xc0000000'), ('guest_ram_mib', 3072), ('read_only', True))):
        raise ValueError('release requires the full immutable desktop archive and 3072 MiB profile')
    components, _ = desktop_components(manifests)
    records = archive_records(project_path(RUNTIME_ARCHIVE), manifest)
    indexed = {item['path']: item for item in records}
    for name, expected in components.items():
        if indexed.get(name) != expected:
            raise ValueError(f'desktop archive omits or differs from component artifact: {name}')
    for item in records:
        if item['kind'] == 1 and item['path'] not in components \
                and item.get('source') != 'build/desktop/sysroot' + item['path']:
            raise ValueError(f'desktop runtime file lacks its selected upstream source identity: {item["path"]}')
    for name in DESKTOP_REQUIRED_FILES:
        if name not in indexed or resolve_archive_link(name, indexed)['kind'] != 1:
            raise ValueError(f'desktop runtime lacks a required regular file: {name}')
    for name, target in DESKTOP_REQUIRED_SYMLINKS.get(manifest['profile'], {}).items():
        item = indexed.get(name, {})
        if item.get('kind') != 3 or item.get('target') != target or item.get('mode') != 0o777 \
                or resolve_archive_link(name, indexed)['kind'] != 1:
            raise ValueError(f'desktop runtime lacks its required system configuration symlink: {name}')
    return {'archive': {'path': RUNTIME_ARCHIVE, 'bytes': manifest['bytes'], 'sha256': manifest['sha256']},
            'manifest': {'path': RUNTIME_MANIFEST, 'sha256': digest(project_path(RUNTIME_MANIFEST))},
            'component_manifests': {name: digest(project_path(name)) for name in manifests},
            'profile': manifest['profile'], 'guest_ram_mib': 3072, 'physical_address': '0xc0000000',
            'read_only': True, 'files': records}


def source_paths() -> list[Path]:
    paths = [ROOT / 'Makefile', ROOT / 'README.md']
    paths.extend(ROOT / name for name in ('.gitignore', 'SMP-UPDATE.txt', 'LICENSE', 'COPYING', 'NOTICE')
                 if (ROOT / name).is_file())
    for directory in ('Arch', 'Sources', 'User', 'scripts', 'Tests', 'ThirdParty', 'docs'):
        paths.extend(path for path in (ROOT / directory).rglob('*') if path.is_file()
                     and not {'__pycache__', '.pytest_cache', '.git'}.intersection(path.relative_to(ROOT).parts)
                     and path.name != '.DS_Store' and path.suffix not in ('.pyc', '.pyo', '.tmp', '.partial', '.part')
                     and not (path.suffix == '.apk' and ROOT / 'ThirdParty/desktop/distfiles' in path.parents))
    if any(path.is_symlink() for path in paths):
        raise ValueError('source symlinks require an explicit packaging decision')
    return sorted(set(paths))


def inputs() -> dict[str, str]:
    return {path.relative_to(ROOT).as_posix(): digest(path) for path in source_paths()}


def swift_sources(directory: Path | None = None) -> dict[str, str]:
    directory = ROOT / 'Sources' if directory is None else directory
    paths = sorted(directory.rglob('*.swift'))
    if not paths:
        raise ValueError(f'empty Swift compilation source directory: {directory}')
    return {'Sources/' + path.relative_to(directory).as_posix(): digest(path) for path in paths}


def compilation_inputs() -> dict[str, str]:
    paths = [path for path in source_paths() if path.relative_to(ROOT).parts[0]
             in ('Arch', 'Sources', 'User', 'ThirdParty')]
    recipes = set((ROOT / 'scripts').glob('build*.sh'))
    recipes.update(ROOT / 'scripts' / name for name in
                   ('check_elf.py', 'fetch_docker.py', 'record_build.py', 'verify_release.py'))
    paths.extend(recipes)
    return {path.relative_to(ROOT).as_posix(): digest(path) for path in sorted(set(paths))}


def validate_build_receipt(kernel_hash: str) -> None:
    path = ROOT / 'build/build-receipt.json'
    if not path.is_file():
        raise ValueError('missing build receipt; rebuild or record the actual immutable compilation snapshot')
    receipt = json.loads(path.read_text())
    if receipt.get('schema') != 1 or receipt.get('method') not in ('build-script', 'frozen-source-snapshot'):
        raise ValueError('unrecognized build receipt')
    if receipt.get('kernel_sha256') != kernel_hash:
        raise ValueError('build receipt belongs to a different kernel')
    if receipt.get('compiled_sources_sha256') != swift_sources():
        raise ValueError('current Sources differ from the sources actually recorded for this kernel')
    if receipt.get('compilation_inputs_sha256') != compilation_inputs():
        raise ValueError('build source/recipe inputs changed after the recorded compilation')


def image_sources(*, require_full: bool = True) -> dict[str, str]:
    images = {}
    pattern = re.compile(r'(?m)^([A-Za-z0-9_]+)_start:\n\.incbin "([^"\n]+)"\n'
                         r'\.global \1_end\n\1_end:')
    for relative in IMAGE_ASSEMBLIES:
        text = project_path(relative).read_text()
        matches = pattern.findall(text)
        optional_empty = not require_full and relative == 'build/docker/images.S' and not matches
        if (not matches and not optional_empty) or len(matches) != text.count('.incbin '):
            raise ValueError(f'missing or unrecognized embedded image entries in {relative}')
        for name, filename in matches:
            if name in images:
                raise ValueError(f'duplicate embedded image symbol: {name}')
            project_path(filename)
            images[name] = filename
    required = {'system_' + name for name in SYSTEM_IMAGES}
    required |= {'docker_' + name for name in (*DOCKER_COMPONENTS, 'config', 'rootfs', 'start', 'smoke')}
    required |= {'go_hello', 'go_runtime_test', 'system_init_config', 'system_rc'}
    missing = required - images.keys()
    if require_full and missing:
        raise ValueError('full release requires embedded images: ' + ', '.join(sorted(missing)))
    return images


def build_inputs(images: dict[str, str]) -> dict[str, str]:
    paths = set(BUILD_METADATA) | set(IMAGE_ASSEMBLIES)
    paths.update(path for path in images.values() if path.startswith('build/'))
    manifests = desktop_manifest_paths()
    _, component_sources = desktop_components(manifests)
    paths.update(manifests)
    paths.update(component_sources)
    # An available build transcript gets its own hash. Ordinary make build does
    # not require a manually redirected transcript to produce a valid image.
    if (ROOT / 'build/build-results.txt').is_file():
        paths.add('build/build-results.txt')
    return {path: digest(project_path(path)) for path in sorted(paths)}


def embedded_images(kernel: Path, images: dict[str, str]) -> dict[str, dict]:
    """Match every .incbin source to its actual symbol-delimited kernel bytes."""
    wanted = {name + suffix for name in images for suffix in ('_start', '_end')}
    symbols = {}
    with kernel.open('rb') as file, mmap.mmap(file.fileno(), 0, access=mmap.ACCESS_READ) as elf:
        header = struct.unpack_from('<16sHHIQQQIHHHHHH', elf)
        if header[0][:6] != b'\x7fELF\x02\x01' or header[1:3] != (2, 183):
            raise ValueError('release kernel must be a little-endian AArch64 ELF64 executable')
        sections = [struct.unpack_from('<IIQQQQIIQQ', elf, header[6] + index * header[11])
                    for index in range(header[12])]
        for section in sections:
            if section[1] != 2:
                continue
            if section[9] != 24:
                raise ValueError('unsupported kernel symbol-table format')
            strings = sections[section[6]]
            names = elf[strings[4]:strings[4] + strings[5]]
            for offset in range(section[4], section[4] + section[5], section[9]):
                name, _, _, index, value, _ = struct.unpack_from('<IBBHQQ', elf, offset)
                end = names.find(b'\0', name)
                text = names[name:end].decode('utf-8', errors='replace')
                if text in wanted and 0 < index < len(sections):
                    symbols[text] = (index, value)
        records = {}
        for name, relative in sorted(images.items()):
            if name + '_start' not in symbols or name + '_end' not in symbols:
                raise ValueError(f'kernel lacks current embedded image: {name}; relink after rebuilding assets')
            index, first = symbols[name + '_start']
            end_index, last = symbols[name + '_end']
            section = sections[index]
            if index != end_index or last < first or first < section[3] or last > section[3] + section[5]:
                raise ValueError(f'invalid embedded image range: {name}')
            source = project_path(relative)
            length = last - first
            offset = section[4] + first - section[3]
            actual = hashlib.sha256(elf[offset:offset + length]).hexdigest()
            if source.stat().st_size != length or digest(source) != actual:
                raise ValueError(f'kernel contains stale {relative}; rebuild its blobs and relink')
            records[name] = {'path': relative, 'bytes': length, 'sha256': actual}
    return records


def gate_commands(qemu: str, python: str = sys.executable) -> dict[str, list[str]]:
    commands = {}
    for name, script, extra in GUEST_GATES:
        commands[name] = [python, 'Tests/' + script, 'build/kernel.elf', '--qemu', qemu,
                          '--timeout', '10' if name == 'boot-archive' else
                          '90' if name == 'cache' else
                          '180' if name in ('docker', 'docker-init', 'dbus', 'desktop', 'compositor', 'kwin', 'plasma') else '120',
                          '--log', f'build/{name}-uart.log', *extra]
    for name, command in (*NATIVE_GATES, *TOOL_GATES):
        commands[name] = [python if part == 'python' else part for part in command]
    return commands


def evidence_paths() -> tuple[str, ...]:
    return tuple(f'build/{name}-results.txt' for name in GATE_NAMES) + tuple(
        f'build/{name}-uart.log' for name, _, _ in GUEST_GATES) + (
            DOCKER_REPORT, DBUS_REPORT, *DESKTOP_SCREENSHOTS) + ((PLASMA_REPORT,) if 'plasma' in DESKTOP_GATES else ())


def validate_docker_report(report: dict, kernel_hash: str) -> None:
    if not isinstance(report, dict):
        raise ValueError('Docker report must be an object')
    if report.get('kernel_sha256') != kernel_hash:
        raise ValueError('Docker report belongs to a different kernel')
    if report.get('requested_phase') != 'container' or report.get('container_passed') is not True \
            or report.get('result') != 'bounded_container_smoke_passed':
        raise ValueError('actual complete Docker container acceptance has not passed')
    phases = report.get('phases', {})
    if not isinstance(phases, dict) or any(not isinstance(value, dict) for value in phases.values()):
        raise ValueError('Docker report contains invalid phase records')
    if any(phases.get(name, {}).get('status') != 'passed' for name in DOCKER_PHASES):
        raise ValueError('Docker report lacks a required passed container/API/lifecycle phase')
    if any(value.get('status') != 'passed' for value in phases.values()):
        raise ValueError('Docker report contains a blocked or failed phase')
    # A runtime helper can crash while Docker recovers enough for every CLI
    # phase to succeed. Require the actual UART scan, including for old reports
    # which never recorded whether unexpected faults or OOM occurred.
    if report.get('unexpected_kernel_events') != []:
        raise ValueError('Docker report must explicitly confirm no unexpected kernel events')
    scope = report.get('scope', {})
    if not isinstance(scope, dict):
        raise ValueError('Docker report contains an invalid scope')
    if any(scope.get(key) != value for key, value in
           (('storage', 'vfs'), ('network', 'none'), ('cgroups', 'v1 devices'))):
        raise ValueError('Docker report does not identify the required bounded profile')


def validate_docker_evidence(kernel_hash: str) -> None:
    validate_docker_report(json.loads(project_path(DOCKER_REPORT).read_text()), kernel_hash)
    # Scan the final saved UART as well as the structured report. The harness
    # writes this after daemon shutdown, which can expose faults after its last
    # successful CLI assertion and its earlier in-memory event scan.
    events = unexpected_kernel_events(project_path(DOCKER_UART).read_text())
    if events:
        raise ValueError('Docker UART contains unexpected kernel events: ' + '\n'.join(events[:8]))


def validate_dbus_report(report: dict, kernel_hash: str, archive_hash: str) -> None:
    phases = ('normal-init', 'upstream-version', *(f'cycle-{cycle}:{phase}'
        for cycle in (1, 2) for phase in ('start', 'authentication', 'client-credentials', 'shutdown')),
        'init-poweroff')
    if not isinstance(report, dict) or report.get('schema') != 1 \
            or report.get('kernel_sha256') != kernel_hash or report.get('archive_sha256') != archive_hash:
        raise ValueError('D-Bus report belongs to a different kernel or desktop archive')
    if report.get('session_passed') is not True or report.get('result') != 'upstream_session_bus_passed' \
            or report.get('cycles') != 2 or report.get('upstream_dbus_version') != '1.16.2' \
            or report.get('unexpected_kernel_events') != []:
        raise ValueError('complete two-cycle upstream D-Bus acceptance has not passed without kernel events')
    recorded = report.get('phases')
    if not isinstance(recorded, dict) or set(recorded) != set(phases) \
            or any(not isinstance(value, dict) or value.get('status') != 'passed' for value in recorded.values()):
        raise ValueError('D-Bus report lacks required real authentication, credentials or shutdown phases')


def validate_screenshot(relative: str) -> None:
    path = project_path(relative)
    # QMP's raw RGB dump must include its entire 1024x768 scanout. The actual
    # graphics/Qt gates additionally inspect colors and exercise real input.
    with path.open('rb') as stream:
        header = stream.read(64)
    match = re.match(rb'P6\s+1024\s+768\s+255(?:\r\n|[ \t\r\n])', header)
    if match is None or path.stat().st_size != match.end() + 1024 * 768 * 3:
        raise ValueError(f'missing or incomplete actual GPU screenshot: {relative}')


def desktop_marker_text(value: str) -> str:
    # The LinuxFB plugin restores terminal state immediately before wrapper
    # markers. Retain original evidence bytes; strip only CSI and NUL for parsing.
    return re.sub(r'\x1b\[[0-?]*[ -/]*[@-~]', '', value).replace('\x00', '')


def validate_session_teardown(name: str, transcript: str, output: str) -> dict:
    mode = DESKTOP_SESSION_MODES.get(name)
    if mode not in ('wayland', 'kwin'):
        raise ValueError('unknown native desktop teardown profile')
    text = desktop_marker_text(transcript)
    starts = re.findall(r'^KAMOME_DESKTOP_SESSION_START mode=' + mode
                        + r' pid=(\d+) state=(/tmp/kamome-kde-\d+)\s*$', text, re.M)
    if len(starts) != 1:
        raise ValueError(f'{name} lacks one actual wrapper start')
    wrapper, state = int(starts[0][0]), starts[0][1]
    roles = ('wrapper', 'compositor', 'client') + (('kwin', 'dbus') if mode == 'kwin' else ())
    saved = re.findall(r'^DESKTOP_SAVED_PID:(\w+):(\d+)\s*$', text, re.M)
    pids = {role: int(pid) for role, pid in saved}
    if len(saved) != len(roles) or set(pids) != set(roles) \
            or pids.get('wrapper') != wrapper or state != f'/tmp/kamome-kde-{wrapper}' \
            or any(pid <= 1 for pid in pids.values()) or len(set(pids.values())) != len(pids):
        raise ValueError(f'{name} saved process identities do not match its actual wrapper')
    reaped = ('kwin', 'compositor', 'dbus') if mode == 'kwin' else ('client', 'compositor')
    for role in reaped:
        statuses = re.findall(r'^KAMOME_DESKTOP_REAP role=' + role + ' pid=' + str(pids[role])
                              + r' status=(\d+)\s*$', text, re.M)
        if statuses != ['0']:
            raise ValueError(f'{name} lacks exactly one successful real wait for {role}')
    for expression in (r'^DESKTOP_EXIT_STATUS:(\d+)\s*$',
                       r'^KAMOME_DESKTOP_SESSION_EXIT mode=' + mode + r' status=(\d+)\s*$',
                       r'^KAMOME_QT_EXIT:(\d+)\s*$', r'^QT_SHELL_STATUS:(\d+)\s*$'):
        if re.findall(expression, text, re.M) != ['0']:
            raise ValueError(f'{name} client or wrapper exit evidence is missing or unsuccessful')
    checks = re.findall(r'^DESKTOP_CHECK_STATUS:(\d+)\s*$', text, re.M)
    summary = f'PASS {mode} wrapper reaps its actual session processes and records exit status zero'
    if len(checks) < 2 or checks[0] != '0' or checks[-1] != '0' \
            or output.splitlines().count(summary) != 1:
        raise ValueError(f'{name} lacks the actual saved-state and final process-absence checks')
    if mode == 'kwin':
        ready = re.findall(r'^KAMOME_KWIN_READY pid=(\d+) version=[^\n]+$', text, re.M)
        if ready != [str(pids['kwin'])]:
            raise ValueError('KWin readiness differs from the actual saved KWin process')
    return {'mode': mode, 'processes': pids, 'state_directory': state,
            'client_exit_status': 0, 'wrapper_exit_status': 0, 'owned_processes_reaped': True}


PLASMA_PHASES = ('normal-init', 'session-processes', 'upstream-dbus-state', 'real-panel-geometry',
                 'drawn-desktop', 'launcher-mouse-input', 'session-cleanup', 'pid1-poweroff', 'complete-final-uart')


def validate_plasma_report(report: dict, kernel_hash: str, archive_hash: str) -> None:
    if not isinstance(report, dict) or report.get('schema') != 1 \
            or report.get('kernel_sha256') != kernel_hash or report.get('archive_sha256') != archive_hash:
        raise ValueError('Plasma report belongs to a different kernel or desktop archive')
    if report.get('result') != 'passed' or report.get('session_passed') is not True \
            or report.get('unexpected_kernel_events') != [] or report.get('unexpected_desktop_errors') != [] \
            or report.get('expected_kwin_version') != '6.3.6' or report.get('expected_plasma_version') != '6.3.6':
        raise ValueError('complete pinned upstream KWin/Plasma acceptance has not passed without kernel events')
    phases = report.get('phases')
    if not isinstance(phases, dict) or set(phases) != set(PLASMA_PHASES) \
            or any(value != 'passed' for value in phases.values()):
        raise ValueError('Plasma report lacks actual rendering, launcher input or complete teardown phases')
    pids = report.get('processes')
    if not isinstance(pids, dict) or set(pids) != {'wrapper', 'compositor', 'dbus', 'kwin', 'client'} \
            or any(type(pid) is not int or pid <= 1 for pid in pids.values()) \
            or len(set(pids.values())) != len(pids):
        raise ValueError('Plasma report does not identify distinct actual session processes')
    inventory = report.get('process_inventory')
    if not isinstance(inventory, dict) or set(inventory) != {'baseline', 'final', 'remaining', 'missing'} \
            or inventory.get('remaining') != [] or inventory.get('missing') != []:
        raise ValueError('Plasma report lacks complete process recovery, including activated services')
    for label in ('baseline', 'final'):
        values = inventory.get(label)
        if not isinstance(values, list) or any(type(pid) is not int or pid <= 0 for pid in values) \
                or len(set(values)) != len(values) or 1 not in values:
            raise ValueError('Plasma report has an invalid complete PID inventory: ' + label)
    baseline = set(inventory['baseline'])
    if baseline != set(inventory['final']) or baseline.intersection(pids.values()):
        raise ValueError('Plasma final PID set did not restore the exact pre-session baseline')
    actual_services = []
    for key, label, executable in (
        ('activitymanager_cleanup', 'ActivityManager', '/usr/lib/libexec/kactivitymanagerd'),
        ('kded_cleanup', 'KDED', '/usr/bin/kded6'),
    ):
        service = report.get(key)
        if not isinstance(service, dict) or service.get('activated_for_cleanup') is not False:
            raise ValueError('Plasma report lacks non-activating ' + label + ' cleanup evidence')
        if service.get('state') == 'no-owner-and-no-process':
            if set(service) != {'state', 'activated_for_cleanup'}:
                raise ValueError('Absent ' + label + ' cannot claim a PID, request or non-child wait status')
        elif service.get('state') == 'normal-quit-and-absent':
            if set(service) != {'state', 'owner', 'pid', 'executable', 'request_status',
                               'process_absent', 'activated_for_cleanup'} \
                    or not isinstance(service.get('owner'), str) \
                    or re.fullmatch(r':[0-9]+\.[0-9]+', service['owner']) is None \
                    or type(service.get('pid')) is not int or service['pid'] <= 1 \
                    or service['pid'] in pids.values() or service['pid'] in baseline \
                    or service.get('executable') != executable \
                    or type(service.get('request_status')) is not int or service['request_status'] != 0 \
                    or service.get('process_absent') is not True:
                raise ValueError(label + ' requires its real identity, successful quit and absence, not a non-child wait status')
            actual_services.append(service)
        else:
            raise ValueError(label + ' did not complete a normal quit or verified prior absence')
    if len({service['pid'] for service in actual_services}) != len(actual_services) \
            or len({service['owner'] for service in actual_services}) != len(actual_services):
        raise ValueError('Activated desktop service identities are not distinct')
    support = report.get('kwin_support_information')
    if not isinstance(support, str) or 'Operation Mode: Wayland' not in support \
            or re.search(r'KWin version: 6\.3\.6(?:\\n|\n)', support) is None:
        raise ValueError('Plasma report lacks upstream KWin Wayland D-Bus state')
    state, launcher = report.get('plasma_state'), report.get('launcher')
    if not isinstance(state, dict) or state.get('version') != '6.3.6' \
            or state.get('screens') != [[0, 0, 1024, 768]] \
            or not isinstance(state.get('desktops'), list) or not state['desktops'] \
            or any(not isinstance(item, dict) or type(item.get('id')) is not int or item['id'] <= 0
                   or not isinstance(item.get('type'), str) or not item['type'] for item in state['desktops']):
        raise ValueError('Plasma report lacks actual desktop objects and the real output')
    if not isinstance(launcher, dict) or any(type(launcher.get(key)) is not int or launcher[key] <= 0
        for key in ('panel_id', 'applet_id', 'required_open_pixels')) \
            or launcher.get('applet_type') not in ('org.kde.plasma.kickoff', 'org.kde.plasma.kicker', 'org.kde.plasma.kickerdash'):
        raise ValueError('Plasma report lacks an actual upstream launcher identity')
    panels = state.get('panels')
    if not isinstance(panels, list) or not any(isinstance(panel, dict) and panel.get('id') == launcher['panel_id']
        and isinstance(panel.get('widgets'), list) and any(isinstance(widget, dict)
            and widget.get('id') == launcher['applet_id'] and widget.get('type') == launcher['applet_type']
            for widget in panel['widgets']) for panel in panels):
        raise ValueError('Plasma launcher does not belong to the actual panel/applet objects')
    region = report.get('comparison_region')
    if not isinstance(region, list) or len(region) != 4 or any(type(value) is not int for value in region) \
            or not (0 <= region[0] < region[2] <= 1024 and 0 <= region[1] < region[3] <= 768):
        raise ValueError('Plasma pixel comparison region is not inside the real scanout')
    area = (region[2] - region[0]) * (region[3] - region[1])
    render = report.get('desktop_render')
    if not isinstance(render, dict) or render.get('ready') is not True \
            or render.get('region') != region or type(render.get('pixels')) is not int or render['pixels'] != area \
            or any(type(render.get(key)) is not int for key in ('colors', 'dominant_pixels', 'near_black_pixels')) \
            or not (32 <= render['colors'] <= area) or not (1 <= render['dominant_pixels'] <= area) \
            or not (0 <= render['near_black_pixels'] <= area) \
            or render['dominant_pixels'] * 100 >= area * 98 \
            or (area - render['near_black_pixels']) * 100 <= area * 98 \
            or render['colors'] != report.get('desktop_colors'):
        raise ValueError('Plasma baseline lacks the actual drawn desktop-region evidence')
    opened, closed = launcher.get('open_changed_pixels'), launcher.get('closed_changed_pixels')
    if type(opened) is not int or type(closed) is not int \
            or launcher['required_open_pixels'] != max(10000, area // 50) \
            or type(launcher.get('maximum_open_pixels')) is not int \
            or launcher['maximum_open_pixels'] != area * 98 // 100 \
            or not (launcher['required_open_pixels'] <= opened <= launcher['maximum_open_pixels']) \
            or not (0 <= closed <= max(512, area // 500)) \
            or type(report.get('desktop_colors')) is not int or report['desktop_colors'] < 32:
        raise ValueError('Plasma launcher input did not visibly open and close the real menu')
    screenshots = report.get('screenshots')
    if not isinstance(screenshots, dict) or set(screenshots) != {'desktop', 'launcher', 'closed'} \
            or any(not isinstance(item, dict) or not isinstance(item.get('path'), str)
                   or not isinstance(item.get('sha256'), str) or re.fullmatch(r'[0-9a-f]{64}', item['sha256']) is None
                   for item in screenshots.values()):
        raise ValueError('Plasma report lacks all three actual screenshot identities')


def validate_plasma_cleanup_evidence(report: dict, text: str) -> None:
    """Tie whole-process recovery and the non-child quit to the actual UART."""
    from test_plasma import desktop_services_cleanup_evidence

    pids = report['processes']
    try:
        services = desktop_services_cleanup_evidence(text, pids)
    except (TestFailure, ValueError) as error:
        raise ValueError('Plasma final UART lacks real activated-service cleanup: ' + str(error)) from error
    if any(service != report.get(key) for key, service in services.items()):
        raise ValueError('Activated service report differs from its actual unique owner, quit or absence evidence')
    session_start = text.index('KAMOME_DESKTOP_SESSION_START mode=plasma ')
    session_end = text.index('KAMOME_DESKTOP_SESSION_EXIT mode=plasma status=0')
    inventory = report['process_inventory']
    for label, key in (('before', 'baseline'), ('after', 'final')):
        sections = list(re.finditer(r'^PLASMA_PROCESS_SET_BEGIN:' + label + r'\n(.*?)'
                                   r'^PLASMA_PROCESS_SET_END:' + label + r'$', text, re.M | re.S))
        begins = re.findall(r'^PLASMA_PROCESS_SET_BEGIN:' + label + r'$', text, re.M)
        ends = re.findall(r'^PLASMA_PROCESS_SET_END:' + label + r'$', text, re.M)
        if not sections or len(sections) != len(begins) or len(sections) != len(ends) \
                or (label == 'before' and len(sections) != 1):
            raise ValueError('Plasma final UART lacks a complete unambiguous PID inventory: ' + label)
        total = 0
        observed: set[int] = set()
        for section in sections:
            body = section.group(1)
            values = [int(pid) for pid in re.findall(r'^PLASMA_PROCESS_SET:' + label + r':([1-9][0-9]*)$', body, re.M)]
            if len(values) != len(body.splitlines()) or len(set(values)) != len(values) or 1 not in values:
                raise ValueError('Plasma final UART contains a malformed complete PID inventory: ' + label)
            if (label == 'before' and section.end() >= session_start) \
                    or (label == 'after' and section.start() <= session_end):
                raise ValueError('Plasma PID inventories do not bracket the actual session lifecycle')
            observed = set(values)
            total += len(values)
        if total != len(re.findall(r'^PLASMA_PROCESS_SET:' + label + r':.*$', text, re.M)) \
                or observed != set(inventory[key]):
            raise ValueError('Plasma report differs from its complete actual PID inventory: ' + label)


def validate_plasma_evidence(report: dict, transcript: str) -> None:
    from test_plasma import plasma_desktop_errors

    text = desktop_marker_text(transcript)
    if plasma_desktop_errors(text):
        raise ValueError('Plasma final UART contains desktop KIO worker errors')
    pids = report['processes']
    starts = re.findall(r'^KAMOME_DESKTOP_SESSION_START mode=plasma pid=(\d+) state=(/tmp/kamome-kde-\d+)\s*$', text, re.M)
    recorded = {(role, int(pid)) for role, pid in re.findall(r'^PLASMA_ROLE:(\w+):(\d+)\s*$', text, re.M)}
    if starts != [(str(pids['wrapper']), f'/tmp/kamome-kde-{pids["wrapper"]}')] \
            or set(pids.items()) != recorded or re.findall(r'^PLASMA_WRAPPER_STATUS:(\d+)\s*$', text, re.M) != ['0'] \
            or re.findall(r'^KAMOME_DESKTOP_SESSION_EXIT mode=plasma status=(\d+)\s*$', text, re.M) != ['0']:
        raise ValueError('Plasma final UART does not confirm its actual process identities and wrapper exit')
    for role in ('kwin', 'compositor', 'dbus'):
        statuses = re.findall(r'^KAMOME_DESKTOP_REAP role=' + role + ' pid=' + str(pids[role])
                              + r' status=(\d+)\s*$', text, re.M)
        if not statuses or any(status not in ('0', '143') for status in statuses):
            raise ValueError('Plasma final UART lacks orderly termination and real wait status for ' + role)
    validate_plasma_cleanup_evidence(report, text)
    for name, relative in zip(('desktop', 'launcher', 'closed'), DESKTOP_SCREENSHOT_GROUPS['plasma']):
        item = report['screenshots'][name]
        path = Path(item['path'])
        if not path.is_absolute():
            path = ROOT / path
        if path.resolve() != project_path(relative).resolve() or digest(project_path(relative)) != item['sha256']:
            raise ValueError('Plasma screenshot differs from its actual acceptance report: ' + name)


def validate_mmap_archive_evidence(transcript: str, output: str) -> None:
    """Keep intentional mmap faults confined to the actual isolation fixture."""
    text = desktop_marker_text(transcript)
    if re.search(r'^Desktop archive: installed [1-9]\d* entries, [1-9]\d* bytes of immutable guest data\s*$',
                 text, re.M) is None:
        raise ValueError('mmap archive isolation lacks an installed actual boot archive')
    if any(text.splitlines().count(marker) != 2 for marker in MMAP_ARCHIVE_MARKERS):
        raise ValueError('mmap archive isolation lacks both successful endpoint checks in both cycles')
    runs = re.findall(r'^kamome> run /bin/mmap-test --archive-boundary\s*\n(.*?)(?=^kamome> |\Z)',
                      text, re.M | re.S)
    if len(runs) != 2:
        raise ValueError('mmap archive isolation lacks two actual boundary fixture invocations')
    for run in runs:
        try:
            archive_boundary_result(run)
        except TestFailure as error:
            raise ValueError('mmap archive isolation failed: ' + str(error)) from error
    # The ordinary mmap fixture deliberately triggers additional handled and
    # fatal user faults. OOM victims or kernel faults are never expected here.
    events = [event for event in unexpected_kernel_events(text) if not event.startswith('USER FAULT ')]
    if events:
        raise ValueError('mmap final UART contains unexpected kernel events: ' + '\n'.join(events[:8]))
    summaries = [f'{prefix}, cycle {cycle}' for cycle in (1, 2) for prefix in (
        'PASS shared mappings, seals, faults, OOM rollback and exact resource recovery',
        'PASS archive endpoints, exact permission faults and resource recovery')]
    if any(output.splitlines().count(summary) != 1 for summary in summaries) \
            or output.splitlines().count('ALL MMAP TESTS PASSED') != 1:
        raise ValueError('mmap archive isolation lacks complete ordinary and archive cycle summaries')


def validate_mmap_evidence() -> None:
    validate_mmap_archive_evidence(project_path('build/mmap-uart.log').read_text(),
                                   project_path('build/mmap-results.txt').read_text())


def validate_cache_evidence(transcript: str, output: str) -> dict:
    """Require real cache, Qt/ICU timezone and libpulse operations and cleanup."""
    text = desktop_marker_text(transcript)
    modes = ['file', 'anonymous', 'timezone', 'pulse']
    expected = modes * 2
    starts = list(re.finditer(r'^KAMOME_CACHE_PROBE_BEGIN [^\n]+$', text, re.M))
    exits = list(re.finditer(r'^KAMOME_CACHE_PROBE_EXIT mode=(\w+) status=(\d+)[ \t]*$', text, re.M))
    if [match.group() for match in starts] != [CACHE_BEGIN_MARKERS[mode] for mode in expected] \
            or [match.groups() for match in exits] != [(mode, '0') for mode in expected]:
        raise ValueError('cache lacks both cache modes, real ICU/libpulse operations and successful exits in two cycles')
    lines = text.splitlines()
    for marker in (*CACHE_MARKERS.values(), CACHE_TIMEZONE_NAMES, CACHE_SYSTEM_TIMEZONE_PASS):
        if lines.count(marker) != 2:
            raise ValueError('cache lacks actual insert/find, Qt/ICU timezone or libpulse operations for both cycles')
    system_zones = []
    pulse_contexts = []
    for index, (mode, start, end) in enumerate(zip(expected, starts, exits)):
        if start.end() >= end.start() or (index + 1 < len(starts) and end.end() >= starts[index + 1].start()):
            raise ValueError('cache probe operations are not bounded by their own successful exit')
        block = text[start.end():end.start()]
        if block.splitlines().count(CACHE_MARKERS[mode]) != 1 \
                or (mode == 'timezone' and block.splitlines().count(CACHE_TIMEZONE_NAMES) != 1):
            raise ValueError('cache probe borrowed operation evidence from another run')
        if mode == 'timezone':
            try:
                system_zones.append(system_timezone_evidence(block))
            except TestFailure as error:
                raise ValueError('cache lacks real Qt default UTC conversion in each cycle: ' + str(error)) from error
        elif mode == 'pulse':
            try:
                pulse_contexts.append(pulse_client_evidence(block))
            except TestFailure as error:
                raise ValueError('cache lacks a real successful libpulse fallback in each cycle: ' + str(error)) from error
    if len(re.findall(r'^KAMOME_PULSE_CLIENT[^\n]*$', text, re.M)) != 2:
        raise ValueError('cache requires exactly two actual libpulse client result records')
    if len(re.findall(r'^KAMOME_QT_SYSTEM_TIMEZONE[^\n]*$', text, re.M)) != 2:
        raise ValueError('cache requires exactly two actual Qt system timezone result records')
    processes = re.findall(r'^process (\d+) exited status=(\d+)\s*$', text, re.M)
    pids = [int(pid) for pid, _ in processes]
    if len(processes) != len(expected) or len(set(pids)) != len(expected) or any(pid <= 0 for pid in pids) \
            or any(status != '0' for _, status in processes):
        raise ValueError('cache process exits do not match its eight actual probe runs')
    pages = [tuple(map(int, item)) for item in re.findall(
        r'^mmu: page_size=4096 pool_pages=(\d+) used_pages=(\d+) free_pages=(\d+)\s*$', text, re.M)]
    heap = [tuple(map(int, item)) for item in re.findall(
        r'^heap: used=(\d+) free=(\d+) total=(\d+) blocks=(\d+) requested=(\d+)\s*$', text, re.M)]
    if len(pages) != len(expected) + 1 or any(item != pages[0] for item in pages) or pages[0][1] + pages[0][2] != pages[0][0] \
            or len(heap) != len(expected) + 1 or any(item != heap[0] for item in heap) or heap[0][0] + heap[0][1] != heap[0][2]:
        raise ValueError('cache final UART lacks exact page and heap recovery after every run')
    if lines.count('kamome> processes') != len(expected) or lines.count('PID PPID STATE ROOT') != len(expected) \
            or re.search(r'^\d+ \d+ (?:live|stopped|zombie) ', text, re.M):
        raise ValueError('cache lacks complete final process-absence checks')
    summaries = [cache_recovery_summary(mode, cycle) for cycle in (1, 2) for mode in modes]
    if any(output.splitlines().count(summary) != 1 for summary in summaries) \
            or output.splitlines().count('ALL KDE CACHE TESTS PASSED') != 1:
        raise ValueError('cache lacks its complete two-cycle acceptance summary')
    return {'implementation': 'upstream KF6 KSharedDataCache, Qt system timezone, ICU TimeZoneNames and unconnected libpulse client', 'cycles': 2,
            'modes': modes, 'payload_bytes': 16777216,
            'timezone': {'icu_version': '76.1', 'locale': 'en', 'zone': 'Asia/Tokyo',
                         'city': 'Tokyo', 'standard': 'Japan Standard Time', 'system_zones': system_zones},
            'pulse': {'version': '17.0.0', 'contexts': pulse_contexts, 'service_connected': False},
            'processes': pids, 'exact_resource_recovery': True,
            'baseline': {'used_pages': pages[0][1], 'free_pages': pages[0][2],
                         'heap_used_bytes': heap[0][0], 'heap_free_bytes': heap[0][1]}}


def validate_desktop_evidence(name: str, kernel_hash: str, archive_hash: str) -> None:
    success = {
        'dynamic': 'ALL DYNAMIC TESTS PASSED',
        'graphics': 'ALL GRAPHICS TESTS PASSED',
        'dbus': 'ALL UPSTREAM DBUS SESSION TESTS PASSED',
        'cache': 'ALL KDE CACHE TESTS PASSED',
        'desktop': 'ALL QT DESKTOP PREREQUISITE TESTS PASSED session=qt',
        'compositor': 'ALL QT DESKTOP PREREQUISITE TESTS PASSED session=wayland',
        'kwin': 'ALL QT DESKTOP PREREQUISITE TESTS PASSED session=kwin',
        'plasma': 'ALL PLASMA SESSION ACCEPTANCE TESTS PASSED',
    }
    output = project_path(f'build/{name}-results.txt').read_text()
    if output.splitlines().count(success[name]) != 1:
        raise ValueError(f'{name} lacks its actual guest acceptance summary')
    transcript = project_path(f'build/{name}-uart.log').read_text()
    events = unexpected_kernel_events(transcript)
    if events:
        raise ValueError(f'{name} final UART contains unexpected kernel events: ' + '\n'.join(events[:8]))
    if name == 'dbus':
        validate_dbus_report(json.loads(project_path(DBUS_REPORT).read_text()), kernel_hash, archive_hash)
    if name == 'cache':
        validate_cache_evidence(transcript, output)
    if name in ('compositor', 'kwin'):
        validate_session_teardown(name, transcript, output)
    if name == 'plasma':
        report = json.loads(project_path(PLASMA_REPORT).read_text())
        validate_plasma_report(report, kernel_hash, archive_hash)
        validate_plasma_evidence(report, transcript)
    for screenshot in DESKTOP_SCREENSHOT_GROUPS.get(name, ()):
        validate_screenshot(screenshot)


def validate_report_structure(report: dict) -> None:
    if not isinstance(report, dict):
        raise ValueError('release report must be an object')
    if report.get('schema') != REPORT_SCHEMA or report.get('version') != VERSION:
        raise ValueError('release report uses an obsolete schema or version; rerun all gates')
    if report.get('passed') is not True or report.get('inputs_unchanged') is not True \
            or report.get('build_inputs_unchanged') is not True:
        raise ValueError('release gates did not pass with unchanged source and build inputs')
    results = report.get('results', {})
    if not isinstance(results, dict) or set(results) != set(GATE_NAMES):
        raise ValueError(f'release report must contain all {len(GATE_NAMES)} required gates')
    config = report.get('configuration', {})
    if not isinstance(config, dict) or not isinstance(config.get('qemu'), str) or not isinstance(config.get('python'), str):
        raise ValueError('release report is missing its tool configuration')
    environment = config.get('environment')
    if not isinstance(environment, dict) or set(environment) != set(TOOL_ENVIRONMENT) \
            or any(value is not None and (not isinstance(value, str) or '\0' in value) for value in environment.values()):
        raise ValueError('release report must record QEMU module and shared-library environment configuration')
    expected = gate_commands(config['qemu'], config['python'])
    for name in GATE_NAMES:
        result = results[name]
        if not isinstance(result, dict) or result.get('returncode') != 0 or result.get('command') != expected[name] \
                or result.get('result') != f'build/{name}-results.txt':
            raise ValueError(f'release gate {name} failed or used a different command/profile')
    evidence = report.get('evidence_sha256', {})
    if not isinstance(evidence, dict) or set(evidence) != set(evidence_paths()):
        raise ValueError('release report does not pin all expected evidence files')


def validate_release_report(report: dict) -> None:
    validate_report_structure(report)
    if inputs() != report.get('source_inputs_sha256'):
        raise ValueError('source, tests, documentation or third-party inputs changed after verification')
    images = image_sources()
    if build_inputs(images) != report.get('build_inputs_sha256'):
        raise ValueError('kernel, embedded programs or build metadata changed after verification')
    kernel = ROOT / 'build/kernel.elf'
    if digest(kernel) != report.get('kernel_sha256') or kernel.stat().st_size != report.get('kernel_bytes'):
        raise ValueError('kernel differs from the verified image')
    validate_build_receipt(report['kernel_sha256'])
    if embedded_images(kernel, images) != report.get('embedded_images'):
        raise ValueError('embedded program identities differ from verified kernel contents')
    runtime = desktop_runtime()
    if runtime != report.get('external_runtime'):
        raise ValueError('desktop boot archive records or component identities differ from verified inputs')
    for relative, expected_hash in report['evidence_sha256'].items():
        if digest(project_path(relative)) != expected_hash:
            raise ValueError(f'test evidence changed after verification: {relative}')
    validate_docker_evidence(report['kernel_sha256'])
    validate_mmap_evidence()
    for name in DESKTOP_GATES:
        validate_desktop_evidence(name, report['kernel_sha256'], runtime['archive']['sha256'])


def write_report(report: dict) -> None:
    path = ROOT / 'build/release-results.json'
    path.parent.mkdir(parents=True, exist_ok=True)
    temporary = path.with_suffix('.tmp')
    temporary.write_text(json.dumps(report, indent=2) + '\n')
    temporary.replace(path)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--qemu', default=os.environ.get('QEMU', 'qemu-system-aarch64'))
    parser.add_argument('--swiftc', default=os.environ.get('SWIFTC', 'swiftc'))
    parser.add_argument('--jobs', type=int, default=3)
    parser.add_argument('--list', action='store_true', help='show required commands without executing any gate')
    args = parser.parse_args()
    if not 1 <= args.jobs <= 4:
        parser.error('--jobs must be between 1 and 4')
    commands = gate_commands(args.qemu)
    if args.list:
        print(json.dumps(commands, indent=2))
        return 0
    report = {'schema': REPORT_SCHEMA, 'version': VERSION, 'passed': False,
              'started_utc': datetime.now(timezone.utc).isoformat(), 'status': 'preflight',
              'configuration': {'qemu': args.qemu, 'swiftc': args.swiftc,
                                'python': sys.executable, 'jobs': args.jobs,
                                'environment': {name: os.environ.get(name) for name in TOOL_ENVIRONMENT}}, 'results': {}}
    # A new attempt cannot accidentally leave an older passing report active.
    write_report(report)
    try:
        kernel = ROOT / 'build/kernel.elf'
        before = digest(kernel)
        validate_build_receipt(before)
        source_before = inputs()
        images = image_sources()
        builds_before = build_inputs(images)
        embedded_before = embedded_images(kernel, images)
        runtime_before = desktop_runtime()
        report.update(kernel_sha256=before, kernel_bytes=kernel.stat().st_size,
                      source_inputs_sha256=source_before, build_inputs_sha256=builds_before,
                      embedded_images=embedded_before, external_runtime=runtime_before)
        environment = os.environ.copy()
        environment['SWIFTC'] = args.swiftc
        versions = {'host': platform.system() + ' ' + platform.machine()}
        for name, executable in (('qemu', args.qemu), ('swift', args.swiftc)):
            if shutil.which(executable) is None:
                raise ValueError(f'missing {name} executable: {executable}')
            versions[name] = subprocess.check_output([executable, '--version'], env=environment,
                                                    text=True, timeout=20).splitlines()[0]
        report['tool_versions'] = versions
        for relative in evidence_paths():
            project_path(relative).unlink(missing_ok=True)
        report['status'] = 'running'
        write_report(report)
        active = {}
        lock = threading.Lock()
        cancelled = threading.Event()

        def run(entry):
            name, command = entry
            start = time.monotonic()
            path = ROOT / 'build' / f'{name}-results.txt'
            code = 130 if cancelled.is_set() else 127
            error = None
            try:
                with path.open('w') as output:
                    if not cancelled.is_set():
                        process = subprocess.Popen(command, cwd=ROOT, env=environment, stdout=output,
                                                   stderr=subprocess.STDOUT, start_new_session=True)
                        with lock:
                            active[name] = process
                            if cancelled.is_set():
                                os.killpg(process.pid, signal.SIGKILL)
                        try:
                            code = process.wait(timeout=1800 if name in ('docker', 'docker-init', 'go') else 900)
                        except subprocess.TimeoutExpired:
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait()
                            code = 124
                        finally:
                            with lock:
                                active.pop(name, None)
                    if name == 'docker' and code == 0:
                        validate_docker_evidence(before)
                    if name == 'mmap' and code == 0:
                        validate_mmap_evidence()
                    if name in DESKTOP_GATES and code == 0:
                        validate_desktop_evidence(name, before, runtime_before['archive']['sha256'])
            except (OSError, ValueError, TypeError) as failure:
                error = str(failure)
                code = 1
                with path.open('a') as output:
                    output.write(error + '\n')
            result = {'returncode': code, 'seconds': round(time.monotonic() - start, 3),
                      'command': command, 'result': path.relative_to(ROOT).as_posix()}
            if error:
                result['acceptance_error'] = error
            return name, result

        with ThreadPoolExecutor(max_workers=args.jobs) as pool:
            futures = [pool.submit(run, entry) for entry in commands.items()]
            try:
                for future in as_completed(futures):
                    name, result = future.result()
                    report['results'][name] = result
                    print(('PASS ' if result['returncode'] == 0 else 'FAIL ') + name
                          + f" ({result['seconds']:.2f}s)", flush=True)
            except KeyboardInterrupt:
                cancelled.set()
                with lock:
                    for process in active.values():
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            pass
                for future in as_completed(futures):
                    name, result = future.result()
                    report['results'][name] = result
                report['error'] = 'verification interrupted'
        report['inputs_unchanged'] = source_before == inputs()
        report['build_inputs_unchanged'] = builds_before == build_inputs(image_sources())
        report['evidence_sha256'] = {relative: digest(project_path(relative)) for relative in evidence_paths()
                                     if project_path(relative).is_file()}
        report['passed'] = not cancelled.is_set() and report['inputs_unchanged'] \
            and report['build_inputs_unchanged'] and len(report['results']) == len(GATE_NAMES) \
            and all(value['returncode'] == 0 for value in report['results'].values()) \
            and set(report['evidence_sha256']) == set(evidence_paths())
        if report['passed']:
            validate_release_report(report)
    except (OSError, ValueError, KeyError, TypeError, struct.error, subprocess.SubprocessError) as error:
        report['passed'] = False
        report['error'] = str(error)
        print('FAIL release verification: ' + str(error), file=sys.stderr, flush=True)
    report['finished_utc'] = datetime.now(timezone.utc).isoformat()
    report['status'] = 'passed' if report['passed'] else 'failed'
    report['results'] = {name: report['results'][name] for name in GATE_NAMES if name in report['results']}
    write_report(report)
    print('ALL RELEASE GATES PASSED' if report['passed'] else 'RELEASE GATES FAILED', flush=True)
    return 0 if report['passed'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
