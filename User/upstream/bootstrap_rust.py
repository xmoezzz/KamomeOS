#!/usr/bin/env python3
"""Install the four pinned official Rust cross-build components into a local path.

Downloads only the versioned archives in ThirdParty/RUST_TOOLCHAIN.json; verifies
their recorded SHA-256 before extracting or running the upstream installer.
Compiler binaries are build tools, not kernel code or guest programs.
"""
from pathlib import Path
import argparse
import concurrent.futures
import hashlib
import json
import subprocess
import tarfile
import urllib.request

ROOT = Path(__file__).resolve().parents[2]


def sha256(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--prefix', type=Path, default=ROOT.parent / 'toolchains/rust-1.100.0')
    parser.add_argument('--cache', type=Path, default=ROOT.parent / 'toolchains/rust-download')
    args = parser.parse_args()
    prefix, cache = args.prefix.resolve(), args.cache.resolve()
    cache.mkdir(parents=True, exist_ok=True)
    manifest = json.loads((ROOT / 'ThirdParty/RUST_TOOLCHAIN.json').read_text())
    entries = [(name, entry) for name, entry in manifest['archives'].items()
               if not entry['bundled']]

    def download(item):
        name, entry = item
        path = cache / name
        if not path.is_file():
            print('Downloading', name, flush=True)
            temporary = path.with_suffix(path.suffix + '.part')
            with urllib.request.urlopen(entry['url'], timeout=120) as r, temporary.open('wb') as f:
                while block := r.read(1024 * 1024):
                    f.write(block)
            if sha256(temporary) != entry['sha256']:
                raise SystemExit(f'SHA-256 mismatch: {temporary}')
            temporary.replace(path)
        if sha256(path) != entry['sha256']:
            raise SystemExit(f'SHA-256 mismatch: {path}')
        print('Verified', name, flush=True)
        return path

    with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
        archives = list(pool.map(download, entries))
    for path in archives:
        directory = cache / path.name.removesuffix('.tar.xz')
        # Restore the installer directly from the verified archive each time.
        with tarfile.open(path) as tar:
            tar.extractall(cache, filter='data')
        subprocess.run(['bash', str(directory / 'install.sh'),
                        '--prefix=' + str(prefix), '--disable-ldconfig'], check=True)
    subprocess.run([str(prefix / 'bin/rustc'), '--version'], check=True)


if __name__ == '__main__':
    main()
