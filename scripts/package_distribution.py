#!/usr/bin/env python3
"""Package the repository sources or a bootable QEMU image for distribution."""
from __future__ import annotations

import argparse
import hashlib
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile

from verify_release import ROOT, desktop_runtime, digest, project_path, source_paths

IMAGE_FILES = (
    'build/kernel.elf', 'build/desktop/runtime.kar', 'build/desktop/archive-manifest.json',
    'scripts/run.sh', 'scripts/run_desktop.sh', 'scripts/desktop_resume.py',
    'Tests/test_qemu.py', 'Tests/test_dynamic.py', 'Tests/test_graphics.py',
    'Tests/test_desktop.py', 'Tests/test_plasma.py', 'Tests/test_plasma_autostart.py',
    'Tests/test_desktop_tools.py', 'Tests/test_desktop_power.py',
    'docs/DESKTOP.md', 'docs/THIRD_PARTY.md',
)


def image_files(sources: dict[str, Path]) -> tuple[dict[str, Path], dict[str, str]]:
    runtime = desktop_runtime()
    guest_files = {item['path'] for item in runtime['files']}
    if runtime['profile'] != 'kde' or not {'/usr/bin/kamome-tools', '/usr/bin/kamome-desktop-power'} <= guest_files:
        raise ValueError('the KDE image must contain the desktop tools and the graphical power service')
    files = {name: project_path(name) for name in IMAGE_FILES}
    kernel = files['build/kernel.elf']
    verified = {'build/kernel.elf': digest(kernel),
                runtime['archive']['path']: runtime['archive']['sha256'],
                runtime['manifest']['path']: runtime['manifest']['sha256']}
    subprocess.run([sys.executable, str(ROOT / 'scripts/check_elf.py'), str(kernel)], check=True)
    files.update({name: path for name, path in sources.items()
                  if name.startswith(('docs/licenses/', 'docs/images/')) or name in ('LICENSE', 'COPYING', 'NOTICE')
                  or (name.startswith('ThirdParty/') and path.suffix in ('.json', '.md', '.txt'))
                  or name == 'ThirdParty/mime/COPYING'})
    files['README.md'] = sources['docs/IMAGE.md']
    return files, verified


def package(output: Path, prefix: str, files: dict[str, Path], verified: dict[str, str]) -> None:
    expected = {name: digest(path) for name, path in sorted(files.items())}
    for name, value in verified.items():
        if expected[name] != value:
            raise ValueError(f'boot input changed after verification: {name}')
    checksums = ''.join(f'{value}  {name}\n' for name, value in expected.items())
    output.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(prefix='.package-', dir=output) as staging:
        archive_path = Path(staging) / f'{prefix}.zip'
        with ZipFile(archive_path, 'w', compression=ZIP_DEFLATED) as archive:
            for name in expected:
                archive.write(files[name], f'{prefix}/{name}')
            archive.writestr(f'{prefix}/SHA256SUMS', checksums)
        with ZipFile(archive_path) as archive:
            for name, value in expected.items():
                actual = hashlib.sha256()
                with archive.open(f'{prefix}/{name}') as stream:
                    for block in iter(lambda: stream.read(1024 * 1024), b''):
                        actual.update(block)
                if actual.hexdigest() != value:
                    raise ValueError(f'file changed while packaging: {name}')
        checksum = archive_path.with_suffix('.zip.sha256')
        checksum.write_text(f'{digest(archive_path)}  {archive_path.name}\n', encoding='ascii')
        final = output / archive_path.name
        archive_path.replace(final)
        checksum.replace(output / checksum.name)
    print(f'Packaged and verified {len(files)} files in {final} ({final.stat().st_size:,} bytes).')


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kind', choices=('source', 'image'))
    parser.add_argument('--output', type=Path, default=ROOT / 'dist')
    args = parser.parse_args()
    sources = {path.relative_to(ROOT).as_posix(): path for path in source_paths()}
    if args.kind == 'source':
        package(args.output.resolve(), 'Kamome-source', sources, {})
    else:
        files, verified = image_files(sources)
        package(args.output.resolve(), 'Kamome-aarch64-kde', files, verified)


if __name__ == '__main__':
    main()
