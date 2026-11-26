#!/usr/bin/env python3
"""Cross-build the Kamome desktop tools using pinned Qt and FFmpeg packages."""
from __future__ import annotations

import json
import os
from pathlib import Path
import subprocess
import tarfile

from fetch_desktop import ROOT, THIRD_PARTY, download, extract
from verify_release import digest


OUTPUT = ROOT / 'build/desktop-tools'
SOURCE = ROOT / 'User/desktop'
SEARCH_PLUGIN = 'usr/lib/qt6/plugins/kf6/krunner/krunner_services.so'
PACKAGES = {
    'musl', 'musl-dev', 'libgcc', 'libstdc++', 'libstdc++-dev',
    'qt6-qtbase', 'qt6-qtbase-dev', 'qt6-qtbase-x11', 'ffmpeg-libavcodec', 'ffmpeg-libavutil',
    'ffmpeg-libavformat', 'ffmpeg-libswscale', 'ffmpeg-dev',
}


def main() -> None:
    sysroot = OUTPUT / 'sysroot'
    sysroot.mkdir(parents=True, exist_ok=True)
    packages = {}
    for name in ('PACKAGES.json', 'TOOLS_PACKAGES.json'):
        packages.update({item['name']: item for item in json.loads((THIRD_PARTY / name).read_text())['packages']})
    for name in sorted(PACKAGES):
        item = download(packages[name], pin=False)
        extract(THIRD_PARTY / 'distfiles' / f"{name}-{item['version']}.apk", sysroot)

    headers = sysroot / 'usr/include'
    libraries = sysroot / 'usr/lib'
    cxx = headers / 'c++' / packages['libstdc++']['version'].split('-')[0]
    qt = headers / 'qt6'
    binary = OUTPUT / 'kamome-tools'
    subprocess.run([
        os.environ.get('CLANG', 'clang'), '--target=aarch64-linux-musl', f'--sysroot={sysroot}',
        '-mcpu=cortex-a53', '-mno-outline-atomics', '-fuse-ld=lld', '-nostdlib', '-nostdinc++',
        '-std=c++17', '-Os', '-fPIE', '-pie', '-Wall', '-Wextra', '-Werror',
        f'-ffile-prefix-map={ROOT}=/kamome',
        '-isystem', str(cxx), '-isystem', str(cxx / 'aarch64-alpine-linux-musl'),
        '-isystem', str(qt), '-isystem', str(qt / 'QtCore'), '-isystem', str(qt / 'QtGui'),
        '-isystem', str(qt / 'QtWidgets'),
        str(libraries / 'Scrt1.o'), str(libraries / 'crti.o'),
        str(SOURCE / 'desktop_tools.cpp'), str(SOURCE / 'video_player.cpp'),
        f'-L{libraries}', f'-L{sysroot / "lib"}',
        '-lQt6Widgets', '-lQt6Gui', '-lQt6Core', '-lavformat', '-lavcodec', '-lavutil', '-lswscale',
        '-lstdc++', '-l:libgcc_s.so.1', '-lc', str(libraries / 'crtn.o'),
        '-Wl,--dynamic-linker,/lib/ld-musl-aarch64.so.1', '-Wl,--allow-shlib-undefined',
        '-Wl,-z,max-page-size=4096', '-Wl,--build-id=none', '-Wl,-z,relro', '-Wl,-z,now',
        '-o', str(binary),
    ], check=True)

    sample = OUTPUT / 'sample.mp4'
    subprocess.run([
        os.environ.get('FFMPEG', 'ffmpeg'), '-hide_banner', '-loglevel', 'error', '-y',
        '-f', 'lavfi', '-i', 'testsrc2=size=320x180:rate=20', '-t', '6', '-an',
        '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', str(sample),
    ], check=True)
    # Kickoff delegates application searches to this Plasma Workspace plugin.
    workspace = download(packages['plasma-workspace'], pin=False)
    package = THIRD_PARTY / 'distfiles' / f"plasma-workspace-{workspace['version']}.apk"
    search = OUTPUT / Path(SEARCH_PLUGIN).name
    with tarfile.open(package, 'r:gz', ignore_zeros=True) as apk:
        with apk.extractfile(SEARCH_PLUGIN) as source:
            search.write_bytes(source.read())

    files = {
        '/usr/bin/kamome-tools': (binary, 0o755),
        '/share/kamome/media/sample.mp4': (sample, 0o644),
        '/' + SEARCH_PLUGIN: (search, 0o755),
    }
    for name in ('Files', 'Editor', 'Player'):
        filename = f'org.kamome.{name}.desktop'
        files[f'/usr/share/applications/{filename}'] = (SOURCE / filename, 0o644)
    entries = {guest: {'path': file.relative_to(ROOT).as_posix(), 'mode': mode,
                       'bytes': file.stat().st_size, 'sha256': digest(file)}
               for guest, (file, mode) in files.items()}
    (OUTPUT / 'manifest.json').write_text(json.dumps({'schema': 1, 'files': entries}, indent=2) + '\n')
    print('Built Kamome Files, Editor and Player with a generated H.264 sample.')


if __name__ == '__main__':
    main()
