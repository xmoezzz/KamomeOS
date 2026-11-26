#!/usr/bin/env python3
"""Build the guest bridge between Plasma's power actions and Kamome init."""
from __future__ import annotations

import json
import os
import subprocess

from fetch_desktop import ROOT, THIRD_PARTY, download, extract
from verify_release import DESKTOP_POWER_MANIFEST, digest


def main() -> None:
    manifest = ROOT / DESKTOP_POWER_MANIFEST
    output = manifest.parent
    sysroot = output / 'sysroot'
    sysroot.mkdir(parents=True, exist_ok=True)
    packages = json.loads((THIRD_PARTY / 'PACKAGES.json').read_text())['packages']
    for package in packages:
        if package['name'] not in ('musl', 'musl-dev', 'dbus-dev', 'dbus-libs'):
            continue
        item = download(package, pin=False)
        extract(THIRD_PARTY / 'distfiles' / f"{item['name']}-{item['version']}.apk", sysroot)

    libraries = sysroot / 'usr/lib'
    source = ROOT / 'User/desktop'
    binary = output / 'kamome-desktop-power'
    subprocess.run([
        os.environ.get('CLANG', 'clang'), '--target=aarch64-linux-musl', f'--sysroot={sysroot}',
        '-mcpu=cortex-a53', '-mno-outline-atomics', '-fuse-ld=lld', '-nostdlib',
        '-std=c11', '-D_POSIX_C_SOURCE=200809L', '-Os', '-fPIE', '-pie', '-Wall', '-Wextra', '-Werror',
        '-isystem', str(sysroot / 'usr/include/dbus-1.0'), '-isystem', str(libraries / 'dbus-1.0/include'),
        str(libraries / 'Scrt1.o'), str(libraries / 'crti.o'), str(source / 'desktop_power.c'),
        f'-L{libraries}', '-ldbus-1', '-lc', str(libraries / 'crtn.o'),
        '-Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1', '-Wl,-z,max-page-size=4096',
        '-Wl,--build-id=none', '-Wl,-z,relro', '-Wl,-z,now', '-o', str(binary),
    ], check=True)
    files = {
        '/usr/bin/kamome-desktop-power': (binary, 0o755),
        '/usr/share/dbus-1/services/org.freedesktop.login1.service': (source / 'org.freedesktop.login1.service', 0o644),
    }
    entries = {name: {'path': path.relative_to(ROOT).as_posix(), 'mode': mode,
                      'bytes': path.stat().st_size, 'sha256': digest(path)}
               for name, (path, mode) in files.items()}
    manifest.write_text(json.dumps({'schema': 1, 'files': entries}, indent=2) + '\n')


if __name__ == '__main__':
    main()
