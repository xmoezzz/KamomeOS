#!/usr/bin/env python3
"""Integrate desktop components into an existing KDE runtime archive."""
from __future__ import annotations

import argparse
import hashlib
import json
import mmap
from pathlib import Path, PurePosixPath
from tempfile import TemporaryDirectory

from build_desktop_archive import HEADER, MAGIC, RECORD, elf_dependencies, write_record
from verify_release import (
    DESKTOP_POWER_MANIFEST, DESKTOP_TOOLS_MANIFEST, RUNTIME_ARCHIVE, RUNTIME_MANIFEST, archive_records,
    desktop_components, digest, project_path, resolve_archive_link,
)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--power', action='store_true', help='install the native Plasma power action')
    args = parser.parse_args()
    field = 'desktop_power' if args.power else 'desktop_tools'
    component = DESKTOP_POWER_MANIFEST if args.power else DESKTOP_TOOLS_MANIFEST
    archive = project_path(RUNTIME_ARCHIVE)
    index = project_path(RUNTIME_MANIFEST)
    manifest = json.loads(index.read_text())
    if manifest.get('profile') != 'kde':
        raise ValueError('build the KDE runtime archive before integrating desktop tools')
    records = archive_records(archive, manifest)
    existing = {item['path']: item for item in records}
    additions, _ = desktop_components((component,))
    wrapper = '/share/kamome/start-kde.sh'
    compositor_index = None
    compositor_manifest = None
    if args.power:
        compositor_index = project_path('build/compositor/manifest.json')
        compositor_manifest = json.loads(compositor_index.read_text())
        prior = compositor_manifest['files'][wrapper]
        original = existing[wrapper]
        if original['kind'] != 1 or original['source'] != prior['path'] or prior['path'] != 'User/desktop/start-kde.sh':
            raise ValueError('expected the original Kamome desktop startup wrapper')
        source = project_path(prior['path'])
        changes = {'bytes': source.stat().st_size, 'sha256': digest(source)}
        prior.update(changes)
        additions[wrapper] = {**original, **changes}
    if manifest.get(field) is True and all(existing.get(name) == entry for name, entry in additions.items()):
        if compositor_index is None or json.loads(compositor_index.read_text()) == compositor_manifest:
            print(f'{field} is already integrated.')
            return
    for name in additions.keys() & existing.keys():
        if args.power and name == wrapper:
            continue
        if manifest.get(field) is not True or existing[name].get('source') != additions[name]['source']:
            raise ValueError(f'desktop component conflicts with an existing runtime file: {name}')

    for entry in additions.values():
        if entry['mode'] != 0o755 or entry['path'] == wrapper:
            continue
        artifact = project_path(entry['source'])
        interpreter, needed, _ = elf_dependencies(artifact)
        if interpreter and resolve_archive_link(interpreter, existing)['kind'] != 1:
            raise ValueError(f'KDE runtime is missing the interpreter for {entry["path"]}')
        for name in needed:
            if not any(path in existing and resolve_archive_link(path, existing)['kind'] == 1
                       for path in (f'/lib/{name}', f'/usr/lib/{name}')):
                raise ValueError(f'KDE runtime is missing a desktop tools dependency: {name}')

    directories = {}
    for name in additions:
        for parent in reversed(PurePosixPath(name).parents):
            path = str(parent)
            if path == '/':
                continue
            if path in existing:
                if existing[path]['kind'] != 2:
                    raise ValueError(f'desktop tool parent is not a directory: {path}')
                continue
            directories[path] = {'path': path, 'kind': 2, 'mode': 0o755, 'bytes': 0,
                                 'sha256': hashlib.sha256(b'').hexdigest()}
    new_records = [*directories.values(), *additions.values()]
    first_symlink = next((index for index, record in enumerate(records) if record['kind'] == 3), len(records))
    with TemporaryDirectory(dir=archive.parent) as staging:
        updated = Path(staging) / archive.name
        new_index = updated.parent / index.name
        output_records = []
        with archive.open('rb') as source, mmap.mmap(source.fileno(), 0, access=mmap.ACCESS_READ) as data, \
                memoryview(data) as view, updated.open('wb') as output:
            output.write(bytes(HEADER.size))
            offset = HEADER.size
            for record in records[:first_symlink]:
                span = RECORD.unpack_from(view, offset)[-1]
                if record['path'] not in additions:
                    output.write(view[offset:offset + span])
                    output_records.append(record)
                offset += span
            for entry in new_records:
                payload = project_path(entry['source']).read_bytes() if 'source' in entry else b''
                write_record(output.write, entry['path'], entry['kind'], entry['mode'], payload)
            output_records.extend(new_records)
            output.write(view[offset:])
            output_records.extend(records[first_symlink:])
            size = output.tell()
            output.seek(0)
            output.write(HEADER.pack(MAGIC, 1, HEADER.size, size, len(output_records), 0))
        manifest.update(bytes=size, sha256=digest(updated), files=output_records,
                        guest_execution_passed=False)
        manifest[field] = True
        archive_records(updated, manifest)
        new_index.write_text(json.dumps(manifest, indent=2) + '\n')
        if compositor_index is not None:
            new_compositor = updated.parent / 'compositor-manifest.json'
            new_compositor.write_text(json.dumps(compositor_manifest, indent=2) + '\n')
        updated.replace(archive)
        new_index.replace(index)
        if compositor_index is not None:
            new_compositor.replace(compositor_index)
    print(f'Integrated {field} into the KDE runtime.')


if __name__ == '__main__':
    main()
