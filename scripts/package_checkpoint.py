#!/usr/bin/env python3
"""Save a bounded, explicitly unverified Kamome development checkpoint.

This command does not build, run tests, approve a release, or change release
evidence. Stop builds/tests before using it: changing inputs abort publication
and leave the previous archive intact. --list only describes selected inputs.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import stat
import tempfile
import zipfile

ROOT = Path(__file__).resolve().parent.parent
SOURCE_TREES = ('Arch', 'Sources', 'User', 'scripts', 'Tests', 'ThirdParty', 'docs')
SOURCE_TOP = ('Makefile', 'README.md')
ARTIFACT_TREES = ('user', 'system', 'upstream', 'wayland', 'go', 'docker')
IMAGE_ASSEMBLIES = (
    'build/user/blobs.S', 'build/system/images.S', 'build/upstream/images.S',
    'build/wayland/images.S', 'build/go/images.S', 'build/docker/images.S',
)
RECEIPT_RECIPES = ('check_elf.py', 'fetch_docker.py', 'record_build.py', 'verify_release.py')
DOCKER_PHASES = (
    'boot', 'version:docker', 'version:dockerd', 'version:containerd',
    'version:runc', 'daemon-config', 'engine-api', 'image-import',
    'container-isolation', 'container-exit-status', 'container-lifecycle',
)
SKIP_DIRECTORIES = {'__pycache__', '.pytest_cache', '.git'}
SKIP_SUFFIXES = {'.pyc', '.tmp', '.partial', '.swp'}
CHUNK = 1024 * 1024
SHA256 = re.compile(r'^[0-9a-f]{64}$')
INCBIN = re.compile(r'^\s*\.incbin\s+"([^"\n]+)"\s*(?:(?://|#).*)?$')


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat()


def relative_path(value: str) -> str:
    """Require a canonical project-relative path, never normalize traversal."""
    if not isinstance(value, str) or not value or '\\' in value or '\0' in value \
            or any(part in ('', '.', '..') for part in value.split('/')) \
            or PurePosixPath(value).is_absolute():
        raise ValueError(f'invalid project-relative path: {value!r}')
    return value


def project_path(root: Path, relative: str) -> Path:
    relative_path(relative)
    current = root
    for component in PurePosixPath(relative).parts:
        current = current / component
        if current.is_symlink():
            raise ValueError(f'symlinks are not checkpoint inputs: {relative}')
    return current


@dataclass(frozen=True)
class Identity:
    device: int
    inode: int
    mode: int
    size: int
    mtime_ns: int
    ctime_ns: int

    @classmethod
    def from_stat(cls, value: os.stat_result) -> Identity:
        if not stat.S_ISREG(value.st_mode):
            raise ValueError('checkpoint input is not a regular file')
        return cls(value.st_dev, value.st_ino, value.st_mode, value.st_size,
                   value.st_mtime_ns, value.st_ctime_ns)


def identity(path: Path) -> Identity:
    return Identity.from_stat(path.lstat())


def hash_file(path: Path) -> str:
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(CHUNK), b''):
            value.update(block)
    return value.hexdigest()


def hash_mapping(value: dict[str, str]) -> str:
    return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(',', ':')).encode()).hexdigest()


def source_file(relative: str) -> bool:
    return relative in SOURCE_TOP or relative.split('/', 1)[0] in SOURCE_TREES


def collect_inputs(root: Path, kernel: str, frozen: str, receipt: str,
                   docker_report: str | None) -> dict[str, Identity]:
    """Enumerate explicit roots and flat outputs, never expanded build trees."""
    selected: dict[str, Identity] = {}

    def add(relative: str, *, required: bool = False) -> None:
        path = project_path(root, relative)
        try:
            selected[relative] = identity(path)
        except FileNotFoundError:
            if required:
                raise ValueError(f'required checkpoint input is missing: {relative}') from None

    def walk(relative: str, *, swift_only: bool = False, required: bool = False) -> None:
        directory = project_path(root, relative)
        if not directory.exists():
            if required:
                raise ValueError(f'required checkpoint source directory is missing: {relative}')
            return
        if not directory.is_dir():
            raise ValueError(f'expected input directory: {relative}')
        for parent, directories, files in os.walk(directory, followlinks=False):
            directories[:] = sorted(name for name in directories if name not in SKIP_DIRECTORIES)
            for name in directories:
                project_path(root, (Path(parent) / name).relative_to(root).as_posix())
            for name in sorted(files):
                path = Path(parent) / name
                if path.suffix in SKIP_SUFFIXES or name.endswith('~') \
                        or (swift_only and path.suffix != '.swift'):
                    continue
                add(path.relative_to(root).as_posix(), required=True)

    for relative in SOURCE_TOP:
        add(relative, required=True)
    for relative in SOURCE_TREES:
        walk(relative, required=True)
    add(kernel, required=True)
    add('build/kernel.map')
    add(receipt)
    if docker_report is not None:
        add(docker_report, required=True)
    walk(frozen, swift_only=True)

    build = project_path(root, 'build')
    for path in sorted(build.iterdir()):
        if path.name == 'checkpoint-transfer.json':
            continue
        if path.suffix in ('.log', '.txt', '.json', '.sha256') \
                or (path.name.startswith('build') and path.suffix == '.sh'):
            add(path.relative_to(root).as_posix())
    for name in ARTIFACT_TREES:
        directory = project_path(root, 'build/' + name)
        if not directory.exists():
            continue
        for path in sorted(directory.iterdir()):
            # Docker's compressed official archive and offline image are kept;
            # sources, sysroots, object trees and toolchains are not traversed.
            if path.suffix in ('.elf', '.json', '.txt', '.log', '.S', '.config', '.cfg', '.go') \
                    or (name == 'docker' and path.suffix in ('.tgz', '.tar')):
                add(path.relative_to(root).as_posix())

    for relative in IMAGE_ASSEMBLIES:
        add(relative)
        if relative not in selected:
            continue
        path = project_path(root, relative)
        text = path.read_text()
        if identity(path) != selected[relative]:
            raise ValueError(f'input changed while selecting payloads: {relative}')
        for line in text.splitlines():
            if re.match(r'^\s*\.incbin\b', line):
                match = INCBIN.fullmatch(line)
                if match is None:
                    raise ValueError(f'unsupported .incbin directive in {relative}: {line!r}')
                add(relative_path(match.group(1)), required=True)
    return dict(sorted(selected.items()))


def copy_input(root: Path, stage: Path, relative: str, expected: Identity) -> dict:
    """Copy from one stable inode and hash exactly the staged byte stream."""
    path = project_path(root, relative)
    if identity(path) != expected:
        raise ValueError(f'input changed before snapshot: {relative}')
    destination = stage / relative
    destination.parent.mkdir(parents=True, exist_ok=True)
    flags = os.O_RDONLY | getattr(os, 'O_NOFOLLOW', 0)
    value = hashlib.sha256()
    with os.fdopen(os.open(path, flags), 'rb') as source, destination.open('xb') as target:
        if Identity.from_stat(os.fstat(source.fileno())) != expected:
            raise ValueError(f'input was replaced before snapshot: {relative}')
        for block in iter(lambda: source.read(CHUNK), b''):
            value.update(block)
            target.write(block)
        if Identity.from_stat(os.fstat(source.fileno())) != expected:
            raise ValueError(f'input changed while copying: {relative}')
    if identity(project_path(root, relative)) != expected:
        raise ValueError(f'input was replaced while copying: {relative}')
    if destination.stat().st_size != expected.size:
        raise ValueError(f'incomplete snapshot copy: {relative}')
    destination.chmod(stat.S_IMODE(expected.mode))
    os.utime(destination, ns=(expected.mtime_ns, expected.mtime_ns))
    return {'path': relative, 'bytes': expected.size, 'sha256': value.hexdigest(),
            'mtime_ns': expected.mtime_ns}


def assert_inventory(expected: dict[str, Identity], actual: dict[str, Identity]) -> None:
    added = sorted(actual.keys() - expected.keys())
    removed = sorted(expected.keys() - actual.keys())
    changed = sorted(path for path in expected.keys() & actual.keys() if expected[path] != actual[path])
    if added or removed or changed:
        raise ValueError(f'checkpoint inputs changed; added={added[:5]}, removed={removed[:5]}, '
                         f'modified={changed[:5]}; stop builds/tests and retry')


def verify_live_inputs(root: Path, expected: dict[str, Identity], records: dict[str, dict]) -> None:
    for relative, original in expected.items():
        path = project_path(root, relative)
        if identity(path) != original or hash_file(path) != records[relative]['sha256'] \
                or identity(path) != original:
            raise ValueError(f'input changed before publication: {relative}')


def swift_hashes(records: dict[str, dict], directory: str) -> dict[str, str]:
    prefix = directory + '/'
    return {'Sources/' + path[len(prefix):]: record['sha256']
            for path, record in records.items() if path.startswith(prefix) and path.endswith('.swift')}


def compilation_hashes(records: dict[str, dict]) -> dict[str, str]:
    return {path: record['sha256'] for path, record in records.items()
            if path.split('/', 1)[0] in ('Arch', 'Sources', 'User', 'ThirdParty')
            or path in {'scripts/' + name for name in RECEIPT_RECIPES}
            or (PurePosixPath(path).parent == PurePosixPath('scripts')
                and PurePosixPath(path).name.startswith('build') and path.endswith('.sh'))}


def valid_hashes(value: object) -> bool:
    if not isinstance(value, dict) or not value:
        return False
    try:
        return all(relative_path(key) == key and isinstance(item, str) and SHA256.fullmatch(item)
                   for key, item in value.items())
    except ValueError:
        return False


def assess_provenance(receipt: object, records: dict[str, dict], kernel: str, frozen: str) -> dict:
    """Compare the archived receipt with archived bytes; do not invent a build."""
    result = {
        'status': 'unverified', 'kernel_frozen_sources_correspondence': 'unverified',
        'kernel_working_sources_correspondence': 'unverified', 'checks': {},
        'limitations': [
            'A matching receipt records build identity, not test success or release approval.',
            'Link object hashes are retained in the receipt; link objects are not packaged or rechecked.',
            'Embedded file hashes are compared with the receipt; this packager does not rescan ELF symbols.',
        ],
    }
    if not isinstance(receipt, dict) or receipt.get('schema') != 1 \
            or receipt.get('method') not in ('build-script', 'frozen-source-snapshot'):
        result['reason'] = 'No recognized schema-1 build receipt accompanies these bytes.'
        return result
    compiled = receipt.get('compiled_sources_sha256')
    inputs = receipt.get('compilation_inputs_sha256')
    if not valid_hashes(compiled) or not valid_hashes(inputs) \
            or any(not key.startswith('Sources/') or not key.endswith('.swift') for key in compiled):
        result['reason'] = 'The build receipt contains missing or malformed compilation hashes.'
        return result
    working = swift_hashes(records, 'Sources')
    frozen_hashes = swift_hashes(records, frozen)
    current_inputs = compilation_hashes(records)
    images = receipt.get('embedded_images')
    payload_match = isinstance(images, dict) and bool(images)
    if payload_match:
        for item in images.values():
            if not isinstance(item, dict) or not isinstance(item.get('path'), str):
                payload_match = False
                break
            record = records.get(item['path'])
            if record is None or item.get('sha256') != record['sha256'] \
                    or type(item.get('bytes')) is not int or item['bytes'] != record['bytes']:
                payload_match = False
                break
    checks = {
        'kernel_matches_receipt': receipt.get('kernel_sha256') == records[kernel]['sha256']
            and type(receipt.get('kernel_bytes')) is int and receipt['kernel_bytes'] == records[kernel]['bytes'],
        'receipt_swift_maps_agree': compiled == {k: v for k, v in inputs.items() if k.startswith('Sources/')},
        'working_swift_sources_match_receipt': bool(working) and working == compiled,
        'frozen_swift_sources_match_receipt': bool(frozen_hashes) and frozen_hashes == compiled,
        'other_compilation_inputs_match_receipt':
            {k: v for k, v in inputs.items() if not k.startswith('Sources/')} ==
            {k: v for k, v in current_inputs.items() if not k.startswith('Sources/')},
        'packaged_embedded_files_match_receipt': payload_match,
    }
    result.update({'receipt_method': receipt['method'], 'receipt_source_snapshot': receipt.get('source_snapshot'),
                   'receipt_recorded_utc': receipt.get('recorded_utc'), 'checks': checks})
    shared_match = all(checks[key] for key in ('kernel_matches_receipt', 'receipt_swift_maps_agree',
                                             'other_compilation_inputs_match_receipt',
                                             'packaged_embedded_files_match_receipt'))
    if shared_match and checks['frozen_swift_sources_match_receipt']:
        result['kernel_frozen_sources_correspondence'] = 'recorded_by_matching_build_receipt'
        result['status'] = 'receipt_matches_kernel_and_frozen_sources'
    if shared_match and checks['working_swift_sources_match_receipt']:
        result['kernel_working_sources_correspondence'] = 'recorded_by_matching_build_receipt'
        if result['status'] == 'unverified':
            result['status'] = 'receipt_matches_kernel_and_working_sources_only'
    result['reason'] = ('Only the explicitly matched source set is associated with the packaged kernel; '
                        'timestamps and directory names are not build provenance.')
    return result


def read_json(path: Path) -> tuple[object | None, str | None]:
    try:
        return json.loads(path.read_text()), None
    except (OSError, ValueError) as error:
        return None, str(error)


def docker_evidence(stage: Path, records: dict[str, dict], kernel: str, explicit: str | None) -> dict:
    candidates = [path for path in records if PurePosixPath(path).parent == PurePosixPath('build')
                  and PurePosixPath(path).name.startswith('docker') and path.endswith('.json')]
    selected = explicit or (max(candidates, key=lambda path: (records[path]['mtime_ns'], path))
                            if candidates else None)
    result = {'selection': 'explicit --docker-report' if explicit else
              'newest flat build/docker*.json by file mtime_ns, then lexical path',
              'path': selected, 'kernel_matches_packaged_kernel': False,
              'all_container_phases_reported_passed': False,
              'interpretation': 'The original report is evidence only; it does not promote this checkpoint to a release.'}
    if selected is None:
        result['status'] = 'no_report'
        return result
    report, error = read_json(stage / selected)
    result['file'] = records[selected]
    if error is not None:
        result.update({'status': 'unreadable_report', 'error': error})
        return result
    result['report'] = report
    if not isinstance(report, dict) or not isinstance(report.get('phases'), dict):
        result['status'] = 'unrecognized_report'
        return result
    result['status'] = 'reported'
    result['kernel_matches_packaged_kernel'] = report.get('kernel_sha256') == records[kernel]['sha256']
    phases = report['phases']
    result['all_container_phases_reported_passed'] = (
        report.get('requested_phase') == 'container' and report.get('container_passed') is True
        and report.get('result') == 'bounded_container_smoke_passed'
        and all(isinstance(phases.get(name), dict) and phases[name].get('status') == 'passed'
                for name in DOCKER_PHASES)
        and all(isinstance(phase, dict) and phase.get('status') == 'passed' for phase in phases.values()))
    return result


def make_manifest(stage: Path, records: dict[str, dict], *, kernel: str, frozen: str,
                  receipt_path: str, docker_report: str | None, started: str, notes: list[str]) -> dict:
    receipt, receipt_error = read_json(stage / receipt_path) if receipt_path in records else (None, 'missing receipt')
    provenance = assess_provenance(receipt, records, kernel, frozen)
    provenance['receipt_file'] = records.get(receipt_path)
    if receipt_error:
        provenance['receipt_read_error'] = receipt_error
    source_hashes = {path: item['sha256'] for path, item in records.items() if source_file(path)}
    working = swift_hashes(records, 'Sources')
    frozen_hashes = swift_hashes(records, frozen)
    return {
        'schema': 1, 'project': 'Kamome', 'artifact_kind': 'development-checkpoint',
        'development': True, 'verified_release': False, 'container_passed': False,
        'acceptance_policy': 'Development checkpoints always set container_passed=false; '
            'consult latest_docker_evidence for the exact separately reported outcome and kernel identity.',
        'snapshot_started_utc': started, 'created_utc': utc_now(), 'kernel': records[kernel],
        'working_sources': {'directory': 'Sources', 'sha256': hash_mapping(working),
                            'files': working},
        'frozen_sources': {'directory': frozen, 'present': bool(frozen_hashes),
                           'sha256': hash_mapping(frozen_hashes), 'files': frozen_hashes},
        'repository_sources_sha256': hash_mapping(source_hashes),
        'build_provenance': provenance,
        'latest_docker_evidence': docker_evidence(stage, records, kernel, docker_report),
        'snapshot_method': 'Inputs copied from stable regular-file identities into a private staging directory. '
            'The archive contains only staged bytes. Full source hashes and inventory are rechecked before atomic publication.',
        'included': [
            'Source, tests, documentation, pinned ThirdParty distfiles and licenses.',
            'Kernel, frozen Swift sources, flat build logs/manifests and immediate guest ELFs.',
            'Exact existing .incbin payloads and the pinned compressed Docker archive/offline rootfs.',
        ],
        'excluded': ['Toolchains, link objects, compiler caches and expanded source/build/sysroot trees.'],
        'historical_evidence': 'Any archived BUILD_INFO.json, checksums or release-results.json are copied as found. '
            'They are not regenerated or endorsed for this checkpoint; CHECKPOINT.json describes this artifact.',
        'developer_notes': notes,
        'files_manifest_note': 'File hashes cover all archive inputs; CHECKPOINT.json itself is excluded from its own manifest.',
        'files': list(records.values()),
    }


def validate_output(root: Path, output: Path) -> None:
    if output.suffix.lower() != '.zip':
        raise ValueError('checkpoint output must have the .zip extension')
    if re.fullmatch(r'Kamome-\d+(?:\.\d+)*(?:[-+][A-Za-z0-9.]+)?\.zip', output.name):
        raise ValueError('use a development/checkpoint filename, not a versioned release filename')
    if output.is_symlink():
        raise ValueError('checkpoint output must not be a symlink')
    resolved = output.resolve()
    if resolved.is_relative_to(root) and not resolved.is_relative_to(root / 'build'):
        raise ValueError('write the checkpoint outside the source tree or under build/')


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--root', type=Path, default=ROOT)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--kernel', default='build/kernel.elf')
    parser.add_argument('--frozen-sources', default='build/integrated-sources')
    parser.add_argument('--receipt', default='build/build-receipt.json')
    parser.add_argument('--docker-report', help='project-relative report; otherwise select the newest actual report file')
    parser.add_argument('--note', action='append', default=[], help='context only, never acceptance evidence')
    parser.add_argument('--max-input-mib', type=int, default=1024)
    parser.add_argument('--compression', type=int, choices=range(10), default=6)
    parser.add_argument('--list', action='store_true', help='list bounded inputs without copying or packaging')
    args = parser.parse_args()
    temporary_zip: Path | None = None
    try:
        root = args.root.resolve(strict=True)
        output = Path(os.path.abspath(args.output or root.parent / 'Kamome-Docker-work-in-progress.zip'))
        validate_output(root, output)
        for relative in (args.kernel, args.frozen_sources, args.receipt):
            relative_path(relative)
        if args.docker_report is not None:
            relative_path(args.docker_report)
        if not args.frozen_sources.startswith('build/'):
            raise ValueError('the frozen source directory must be a separate snapshot under build/')
        if args.max_input_mib <= 0:
            raise ValueError('--max-input-mib must be positive')

        def inventory() -> dict[str, Identity]:
            return collect_inputs(root, args.kernel, args.frozen_sources, args.receipt, args.docker_report)

        started = utc_now()
        selected = inventory()
        total_bytes = sum(item.size for item in selected.values())
        if len(selected) > 20000 or total_bytes > args.max_input_mib * CHUNK:
            raise ValueError(f'bounded checkpoint limit exceeded: {len(selected)} files, {total_bytes} bytes')
        if args.list:
            print(json.dumps({'output': str(output), 'development': True, 'verified_release': False,
                              'files': [{'path': path, 'bytes': item.size} for path, item in selected.items()],
                              'total_bytes': total_bytes}, indent=2))
            return 0
        output.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(prefix='.kamome-checkpoint-', dir=output.parent) as temporary:
            stage = Path(temporary) / 'kamome'
            records = {path: copy_input(root, stage, path, expected) for path, expected in selected.items()}
            assert_inventory(selected, inventory())
            manifest = make_manifest(stage, records, kernel=args.kernel, frozen=args.frozen_sources,
                                     receipt_path=args.receipt, docker_report=args.docker_report,
                                     started=started, notes=args.note)
            checkpoint = stage / 'CHECKPOINT.json'
            checkpoint.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + '\n')
            archived_hashes = {path: item['sha256'] for path, item in records.items()}
            archived_hashes['CHECKPOINT.json'] = hash_file(checkpoint)
            descriptor, filename = tempfile.mkstemp(prefix='.' + output.name + '.', suffix='.partial', dir=output.parent)
            os.close(descriptor)
            temporary_zip = Path(filename)
            with zipfile.ZipFile(temporary_zip, 'w', compression=zipfile.ZIP_DEFLATED,
                                 compresslevel=args.compression, strict_timestamps=False) as archive:
                for relative in sorted(archived_hashes):
                    archive.write(stage / relative, 'kamome/' + relative)
            with zipfile.ZipFile(temporary_zip) as archive:
                if set(archive.namelist()) != {'kamome/' + relative for relative in archived_hashes} \
                        or len(archive.infolist()) != len(archived_hashes):
                    raise ValueError('checkpoint ZIP entry inventory does not match the snapshot')
                for relative, expected_hash in archived_hashes.items():
                    value = hashlib.sha256()
                    with archive.open('kamome/' + relative) as stream:
                        for block in iter(lambda: stream.read(CHUNK), b''):
                            value.update(block)
                    if value.hexdigest() != expected_hash:
                        raise ValueError(f'checkpoint ZIP hash mismatch: {relative}')
            archive_hash = hash_file(temporary_zip)
            archive_bytes = temporary_zip.stat().st_size
            with temporary_zip.open('rb') as stream:
                os.fsync(stream.fileno())
            assert_inventory(selected, inventory())
            verify_live_inputs(root, selected, records)
            assert_inventory(selected, inventory())
            validate_output(root, output)
            os.replace(temporary_zip, output)
            temporary_zip = None
            descriptor = os.open(output.parent, os.O_RDONLY | getattr(os, 'O_DIRECTORY', 0))
            try:
                os.fsync(descriptor)
            finally:
                os.close(descriptor)
        print(json.dumps({'file': str(output), 'bytes': archive_bytes, 'sha256': archive_hash,
                          'entries': len(archived_hashes), 'kernel_sha256': records[args.kernel]['sha256'],
                          'development': True, 'verified_release': False, 'container_passed': False,
                          'build_provenance': manifest['build_provenance']['status'],
                          'docker_report': manifest['latest_docker_evidence']['path']}, indent=2))
        return 0
    except (OSError, ValueError, TypeError, zipfile.BadZipFile) as error:
        parser.error(str(error))
    finally:
        if temporary_zip is not None:
            temporary_zip.unlink(missing_ok=True)


if __name__ == '__main__':
    raise SystemExit(main())
