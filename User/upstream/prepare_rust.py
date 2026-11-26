#!/usr/bin/env python3
"""Verify/extract the pinned upstream Rust shell and its Cargo.lock dependencies.

--fetch downloads missing archives from their recorded primary upstream URLs.
Without it, preparation is completely offline. Cargo uses checksum-verified
vendor directories and never resolves a new dependency version at build time.
"""
from pathlib import Path
import argparse
import concurrent.futures
import hashlib
import json
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
DIST = ROOT / 'ThirdParty' / 'distfiles'
OUT = ROOT / 'build' / 'upstream'
MANIFEST = ROOT / 'ThirdParty' / 'RUST_SOURCES.json'


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def extract(archive, directory):
    directory.mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive) as tar:
        tar.extractall(directory, filter='data')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--fetch', action='store_true')
    args = parser.parse_args()
    entries = json.loads(MANIFEST.read_text())
    toolchain = json.loads((ROOT / 'ThirdParty/RUST_TOOLCHAIN.json').read_text())
    for name, entry in toolchain['archives'].items():
        if entry['bundled']:
            archive = DIST / name
            if not archive.is_file() or digest(archive) != entry['sha256']:
                raise SystemExit(f'Missing or corrupt bundled Rust runtime source: {archive}')

    def prepare(item):
        name, entry = item
        archive = DIST / name
        if not archive.is_file():
            if not args.fetch:
                raise SystemExit(f'Missing {archive}; run {__file__} --fetch')
            archive.parent.mkdir(parents=True, exist_ok=True)
            temporary = archive.with_suffix(archive.suffix + '.part')
            with urllib.request.urlopen(entry['url'], timeout=90) as r, temporary.open('wb') as f:
                while block := r.read(1024 * 1024):
                    f.write(block)
            if digest(temporary) != entry['sha256']:
                raise SystemExit(f'SHA-256 mismatch: {temporary}')
            temporary.replace(archive)
        if digest(archive) != entry['sha256']:
            raise SystemExit(f'SHA-256 mismatch: {archive}')
        package = entry['crate'] + '-' + entry['version']
        target = OUT / ('src' if entry['crate'] == 'yash-cli' else 'rust-vendor')
        directory = target / package
        if not directory.is_dir():
            extract(archive, target)
        # Compare extracted source to the verified original archive on every
        # build. Do not bless an edited vendor file by hashing it as a new input.
        checksums = {}
        with tarfile.open(archive) as tar:
            for member in tar.getmembers():
                if not member.isfile():
                    continue
                relative = Path(member.name).relative_to(package)
                if '..' in relative.parts:
                    raise SystemExit(f'Unsafe source path: {member.name}')
                expected = hashlib.sha256(tar.extractfile(member).read()).hexdigest()
                file = directory / relative
                if not file.is_file() or digest(file) != expected:
                    raise SystemExit(f'Extracted source differs from pinned archive: {file}')
                checksums[str(relative)] = expected
        if entry['crate'] != 'yash-cli':
            # Cargo's directory source also checks every file and package hash.
            (directory / '.cargo-checksum.json').write_text(
                json.dumps({'files': checksums, 'package': entry['sha256']}, sort_keys=True))
        return package

    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        for name in pool.map(prepare, entries.items()):
            print('Verified Rust source:', name, flush=True)
    source = OUT / 'src' / 'yash-cli-3.7.0'
    config = source / '.cargo' / 'config.toml'
    config.parent.mkdir(exist_ok=True)
    config.write_text('[source.crates-io]\nreplace-with = "vendored-sources"\n'
                      '[source.vendored-sources]\ndirectory = "' + str(OUT / 'rust-vendor') + '"\n')

if __name__ == '__main__':
    main()
