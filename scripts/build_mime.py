#!/usr/bin/env python3
"""Generate the complete real MIME database with a pinned upstream native tool.

The native Alpine tool and its ELF dependencies are extracted into a fresh,
isolated build directory. No package scripts run and the desktop sysroot is
read-only. All output files come from upstream update-mime-database 2.4.
"""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request
import xml.etree.ElementTree as ET

from fetch_desktop import extract
from prepare_kwayland_tools import verify_apk

ROOT = Path(__file__).resolve().parent.parent
BUILD = ROOT / 'build/mime'
LOCK = ROOT / 'ThirdParty/mime/TOOLS.json'
NAMESPACE = '{http://www.freedesktop.org/standards/shared-mime-info}'


def identity(path: Path) -> dict:
    data = path.read_bytes()
    return {'path': path.relative_to(ROOT).as_posix(), 'bytes': len(data),
            'sha256': hashlib.sha256(data).hexdigest()}


def check_file(path: Path, expected: dict) -> None:
    actual = identity(path)
    if any(actual[key] != expected[key] for key in ('bytes', 'sha256')):
        raise ValueError(f'pinned MIME input differs: {path}')


def main() -> int:
    lock = json.loads(LOCK.read_text())
    if lock.get('schema') != 1 or lock.get('architecture') != 'x86_64':
        raise ValueError('unsupported native MIME tool lock')
    if os.uname().machine != 'x86_64':
        raise ValueError('the pinned native MIME generator requires an x86_64 build host')
    BUILD.mkdir(parents=True, exist_ok=True)
    cache = BUILD / 'cache'
    cache.mkdir(exist_ok=True)
    source = ROOT / lock['input_xml']['path']
    check_file(source, lock['input_xml'])
    source_archive = ROOT / 'ThirdParty/mime/shared-mime-info-2.4.tar.gz'
    if hashlib.sha512(source_archive.read_bytes()).hexdigest() != lock['source_archive']['sha512']:
        raise ValueError('upstream MIME source archive differs from its original APKBUILD identity')
    with tarfile.open(source_archive, 'r:gz') as archive:
        licenses = [entry for entry in archive.getmembers() if entry.name.endswith('/COPYING')]
        if len(licenses) != 1:
            raise ValueError('ambiguous upstream MIME COPYING')
        license_data = archive.extractfile(licenses[0]).read()
    if (ROOT / 'ThirdParty/mime/COPYING').read_bytes() != license_data:
        raise ValueError('MIME license is not the unmodified upstream COPYING')

    with tempfile.TemporaryDirectory(prefix='generate-', dir=BUILD) as temporary:
        stage = Path(temporary)
        host = stage / 'host'
        for item in lock['packages']:
            path = cache / f"{item['name']}-{item['version']}.apk"
            if path.is_file():
                data = path.read_bytes()
            else:
                with urllib.request.urlopen(item['url'], timeout=45) as response:
                    data = response.read()
            if len(data) != item['bytes'] or hashlib.sha256(data).hexdigest() != item['sha256']:
                raise ValueError(f'pinned native MIME package differs: {item["name"]}')
            control = verify_apk(data, item)
            if control.get('origin', item['name']) != item['source_package'] \
                    or control.get('commit') != item['source_build_commit']:
                raise ValueError(f'native MIME source recipe differs: {item["name"]}')
            if not path.exists():
                pending = path.with_suffix('.tmp')
                pending.write_bytes(data)
                pending.replace(path)
            extract(path, host)
        for relative, expected in lock['executed_files'].items():
            path = (host / relative).resolve(strict=True)
            if not path.is_relative_to(host.resolve()):
                raise ValueError('native MIME dependency escaped the isolated host root')
            check_file(path, expected)
        loader = host / 'lib/ld-musl-x86_64.so.1'
        tool = host / 'usr/bin/update-mime-database'
        command = [str(loader), '--library-path', f'{host}/lib:{host}/usr/lib', str(tool)]
        environment = {key: value for key, value in os.environ.items()
                       if not key.startswith(('LD_', 'GCONV_', 'GIO_', 'GLIB_'))}
        environment.update(LC_ALL='C', XDG_DATA_DIRS=str(stage / 'share'))
        version = subprocess.run(command + ['-v'], env=environment, check=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout
        if not version.startswith('update-mime-database (shared-mime-info) 2.4\n'):
            raise ValueError('native MIME generator did not report its pinned upstream version')
        runtime = stage / 'runtime'
        mime = runtime / 'usr/share/mime'
        (mime / 'packages').mkdir(parents=True)
        shutil.copyfile(source, mime / 'packages/freedesktop.org.xml')
        generated = subprocess.run(command + [str(mime)], env=environment, check=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        (BUILD / 'generator.log').write_text(version + generated.stdout)
        declared = {entry.attrib['type'] for entry in ET.parse(source).getroot()
                    if entry.tag == NAMESPACE + 'mime-type'}
        types = set((mime / 'types').read_text().splitlines())
        xml_types = {path.relative_to(mime).as_posix()[:-4] for path in mime.rglob('*.xml')
                     if path.parent != mime / 'packages'}
        # Upstream preserves registered type spelling in the list/document but
        # lowercases filenames (for example audio/AMR -> audio/amr.xml).
        if not declared or declared != types or {name.lower() for name in types} != xml_types \
                or len(types) != len(xml_types):
            raise ValueError('upstream MIME generation did not produce every declared type XML')
        for name in types:
            document = ET.parse(mime / (name.lower() + '.xml')).getroot()
            if document.tag != NAMESPACE + 'mime-type' or document.get('type') != name:
                raise ValueError(f'generated MIME XML has an invalid type: {name}')
        license_path = runtime / 'usr/share/licenses/shared-mime-info/COPYING'
        license_path.parent.mkdir(parents=True)
        license_path.write_bytes(license_data)
        destination = BUILD / 'runtime'
        if destination.exists():
            shutil.rmtree(destination)
        shutil.move(str(runtime), destination)
        files = {}
        for path in sorted(destination.rglob('*')):
            if path.is_file():
                path.chmod(0o644)
                files['/' + path.relative_to(destination).as_posix()] = dict(identity(path), mode=0o644)
        inputs = ('scripts/build_mime.py', 'scripts/prepare_kwayland_tools.py',
                  'scripts/fetch_desktop.py', 'ThirdParty/mime/TOOLS.json',
                  'ThirdParty/mime/shared-mime-info-2.4.tar.gz', 'ThirdParty/mime/COPYING')
        manifest = {
            'schema': 1, 'files': files,
            'build_inputs': [identity(ROOT / name) for name in inputs],
            'generator': {'name': 'update-mime-database', 'version': '2.4',
                          'package': 'shared-mime-info-2.4-r6',
                          'elf_sha256': lock['executed_files']['usr/bin/update-mime-database']['sha256']},
            'input_xml': lock['input_xml'], 'complete_type_count': len(types),
            'note': 'Complete unmodified upstream-generated database and all type XML; original pinned package XML and COPYING retained. Guest KDE acceptance remains separate.',
        }
        pending = BUILD / 'manifest.tmp'
        pending.write_text(json.dumps(manifest, indent=2) + '\n')
        pending.replace(BUILD / 'manifest.json')
    print(f'Generated real shared-mime-info 2.4: {len(types)} MIME types, {len(files)} runtime files; guest verification still required.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
