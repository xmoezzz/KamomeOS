#!/usr/bin/env python3
"""Pure checkpoint metadata and snapshot checks; never package the workspace."""
from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent.parent / 'scripts/package_checkpoint.py'
SPEC = importlib.util.spec_from_file_location('kamome_checkpoint', SCRIPT)
checkpoint = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = checkpoint
SPEC.loader.exec_module(checkpoint)


def record(path: str, contents: bytes) -> dict:
    return {'path': path, 'bytes': len(contents), 'sha256': hashlib.sha256(contents).hexdigest(), 'mtime_ns': 0}


class CheckpointTests(unittest.TestCase):
    def setUp(self) -> None:
        self.records = {path: record(path, contents) for path, contents in {
            'Sources/Main.swift': b'kernel code',
            'build/integrated-sources/Main.swift': b'kernel code',
            'Arch/start.S': b'entry code',
            'scripts/build.sh': b'build code',
            'build/kernel.elf': b'linked kernel',
            'build/system/init.elf': b'init image',
        }.items()}
        self.receipt = {
            'schema': 1, 'method': 'frozen-source-snapshot',
            'source_snapshot': 'build/integrated-sources',
            'kernel_sha256': self.records['build/kernel.elf']['sha256'],
            'kernel_bytes': self.records['build/kernel.elf']['bytes'],
            'compiled_sources_sha256': checkpoint.swift_hashes(self.records, 'Sources'),
            'compilation_inputs_sha256': checkpoint.compilation_hashes(self.records),
            'embedded_images': {'init': self.records['build/system/init.elf']},
            'release_verified': False,
        }

    def provenance(self, receipt=None, records=None) -> dict:
        return checkpoint.assess_provenance(self.receipt if receipt is None else receipt,
            self.records if records is None else records, 'build/kernel.elf', 'build/integrated-sources')

    def test_matching_receipt_identifies_both_source_sets(self) -> None:
        result = self.provenance()
        self.assertEqual(result['status'], 'receipt_matches_kernel_and_frozen_sources')
        self.assertTrue(all(result['checks'].values()))
        self.assertEqual(result['kernel_working_sources_correspondence'], 'recorded_by_matching_build_receipt')

    def test_new_working_source_does_not_relabel_frozen_build(self) -> None:
        self.records['Sources/Main.swift'] = record('Sources/Main.swift', b'newer uncompiled code')
        result = self.provenance()
        self.assertEqual(result['status'], 'receipt_matches_kernel_and_frozen_sources')
        self.assertFalse(result['checks']['working_swift_sources_match_receipt'])
        self.assertEqual(result['kernel_working_sources_correspondence'], 'unverified')

    def test_old_frozen_copy_is_not_associated_with_normal_build(self) -> None:
        self.receipt.update({'method': 'build-script', 'source_snapshot': None})
        self.records['build/integrated-sources/Main.swift'] = record(
            'build/integrated-sources/Main.swift', b'old frozen code')
        result = self.provenance()
        self.assertEqual(result['status'], 'receipt_matches_kernel_and_working_sources_only')
        self.assertEqual(result['kernel_frozen_sources_correspondence'], 'unverified')

    def test_mismatched_kernel_recipe_or_embedded_file_is_unverified(self) -> None:
        for path in ('build/kernel.elf', 'scripts/build.sh', 'build/system/init.elf'):
            with self.subTest(path=path):
                records = copy.deepcopy(self.records)
                records[path] = record(path, b'different bytes')
                self.assertEqual(self.provenance(records=records)['status'], 'unverified')

    def test_malformed_and_missing_receipts_remain_unverified(self) -> None:
        for receipt in (None, {}, {'schema': 2}, {**self.receipt, 'compiled_sources_sha256': {'../source': 'bad'}}):
            with self.subTest(receipt=receipt):
                result = checkpoint.assess_provenance(receipt, self.records, 'build/kernel.elf', 'build/integrated-sources')
                self.assertEqual(result['status'], 'unverified')

    def test_disagreeing_receipt_source_maps_do_not_verify(self) -> None:
        self.receipt['compilation_inputs_sha256']['Sources/Main.swift'] = '0' * 64
        self.assertEqual(self.provenance()['status'], 'unverified')

    def test_relative_paths_reject_traversal_and_aliases(self) -> None:
        for value in ('', '/tmp/a', '../a', 'build/../a', './a', 'build//a', 'build/', 'a\\b', 'a\0b', 7):
            with self.subTest(value=value):
                with self.assertRaises(ValueError):
                    checkpoint.relative_path(value)
        self.assertEqual(checkpoint.relative_path('build/integrated-sources/Main.swift'),
                         'build/integrated-sources/Main.swift')

    def test_snapshot_rejects_mutation_even_if_mtime_is_restored(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary) / 'source'
            root.mkdir()
            path = root / 'kernel.elf'
            path.write_bytes(b'first')
            original = checkpoint.identity(path)
            copied = checkpoint.copy_input(root, Path(temporary) / 'stage', 'kernel.elf', original)
            checkpoint.verify_live_inputs(root, {'kernel.elf': original}, {'kernel.elf': copied})
            path.write_bytes(b'other')
            os.utime(path, ns=(original.mtime_ns, original.mtime_ns))
            with self.assertRaisesRegex(ValueError, 'input changed'):
                checkpoint.verify_live_inputs(root, {'kernel.elf': original}, {'kernel.elf': copied})

    def test_snapshot_rejects_inode_replacement_and_parent_symlink(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            (root / 'inside').mkdir()
            path = root / 'inside/kernel.elf'
            path.write_bytes(b'first')
            original = checkpoint.identity(path)
            replacement = root / 'other'
            replacement.write_bytes(b'first')
            replacement.replace(path)
            with self.assertRaisesRegex(ValueError, 'input changed'):
                checkpoint.copy_input(root, root / 'stage', 'inside/kernel.elf', original)
            (root / 'alias').symlink_to(root / 'inside', target_is_directory=True)
            with self.assertRaisesRegex(ValueError, 'symlinks'):
                checkpoint.project_path(root, 'alias/kernel.elf')

    def test_new_or_removed_evidence_aborts_inventory_check(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / 'data'
            path.write_bytes(b'x')
            item = checkpoint.identity(path)
            for before, after in (({}, {'new-report': item}), ({'old-report': item}, {})):
                with self.assertRaisesRegex(ValueError, 'inputs changed'):
                    checkpoint.assert_inventory(before, after)

    def test_latest_report_is_preserved_but_wip_never_claims_container_pass(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            stage = Path(temporary)
            (stage / 'build').mkdir()
            report = {
                'kernel_sha256': '0' * 64, 'requested_phase': 'container', 'container_passed': True,
                'result': 'bounded_container_smoke_passed',
                'phases': {name: {'status': 'passed'} for name in checkpoint.DOCKER_PHASES},
            }
            relative = 'build/docker-container-latest.json'
            data = json.dumps(report).encode()
            (stage / relative).write_bytes(data)
            self.records[relative] = record(relative, data)
            result = checkpoint.make_manifest(stage, self.records, kernel='build/kernel.elf',
                frozen='build/integrated-sources', receipt_path='build/build-receipt.json',
                docker_report=None, started='fixture', notes=[])
            self.assertTrue(result['development'])
            self.assertFalse(result['verified_release'])
            self.assertFalse(result['container_passed'])
            evidence = result['latest_docker_evidence']
            self.assertEqual(evidence['report'], report)
            self.assertTrue(evidence['all_container_phases_reported_passed'])
            self.assertFalse(evidence['kernel_matches_packaged_kernel'])

    def test_missing_lifecycle_is_not_full_reported_acceptance(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            stage = Path(temporary)
            (stage / 'build').mkdir()
            relative = 'build/docker-container.json'
            report = {'requested_phase': 'container', 'container_passed': True,
                      'result': 'bounded_container_smoke_passed',
                      'kernel_sha256': self.records['build/kernel.elf']['sha256'],
                      'phases': {name: {'status': 'passed'} for name in checkpoint.DOCKER_PHASES[:-1]}}
            data = json.dumps(report).encode()
            (stage / relative).write_bytes(data)
            self.records[relative] = record(relative, data)
            result = checkpoint.docker_evidence(stage, self.records, 'build/kernel.elf', relative)
            self.assertTrue(result['kernel_matches_packaged_kernel'])
            self.assertFalse(result['all_container_phases_reported_passed'])

    def test_new_invalid_report_is_not_silently_replaced_by_older_success(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            stage = Path(temporary)
            (stage / 'build').mkdir()
            for relative, data, order in (('build/docker-old.json', b'{"phases": {}}', 1),
                                          ('build/docker-new.json', b'incomplete JSON', 2)):
                (stage / relative).write_bytes(data)
                self.records[relative] = {**record(relative, data), 'mtime_ns': order}
            result = checkpoint.docker_evidence(stage, self.records, 'build/kernel.elf', None)
            self.assertEqual(result['path'], 'build/docker-new.json')
            self.assertEqual(result['status'], 'unreadable_report')

    def test_versioned_release_output_cannot_be_overwritten(self) -> None:
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            for name in ('Kamome-0.5.zip', 'Kamome-1.0.0.zip'):
                with self.assertRaisesRegex(ValueError, 'release filename'):
                    checkpoint.validate_output(root, root.parent / name)


if __name__ == '__main__':
    unittest.main()
