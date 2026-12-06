"""Crash-injected provisioning with tiny local archives; no runtime or network."""
from contextlib import closing, contextmanager
import hashlib
import io
import json
import os
from pathlib import Path
import platform
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'AgentRuntime'))
import managed_openclaw as managed
from Tests.Python.test_managed_native_addons import macho


class Interrupted(BaseException):
    pass


class ProvisioningTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.base = Path(temporary.name).resolve()
        self.root = self.base / 'managed'
        self.root.mkdir(mode=0o700)
        (self.root / 'installations').mkdir(mode=0o700)
        self.resources = self.base / 'resources'
        self.resources.mkdir()
        for name in ('package.json', 'package-lock.json'):
            (self.resources / name).write_text('{}')
        self.archive = self.resources / 'fixture.tar.gz'
        with tarfile.open(self.archive, 'w:gz') as archive:
            for name in ('bin/node', 'lib/node_modules/npm/bin/npm-cli.js'):
                info = tarfile.TarInfo('fixture/' + name)
                info.size = len(b'fixture'); info.mode = 0o700
                archive.addfile(info, io.BytesIO(b'fixture'))
        self.fingerprint = hashlib.sha256(b'fixture-installation').hexdigest()
        self.manifest = dict(openclaw_version='2026.9.5', node_version='24.22.1',
                             cli_contract=dict(version=1, required_capabilities=list(managed.CLI_CAPABILITIES),
                                               package_lock_sha256=hashlib.sha256(b'{}').hexdigest()),
                             provisioning_space=dict(version=1, node_archive_bytes=1024, node_expanded_bytes=4096,
                                                     package_archive_bytes=8192, package_expanded_bytes=32768),
                             node_archive_limits=dict(version=1, max_members=20000, max_namespace_nodes=250000,
                                                      max_expanded_bytes=4096, max_file_bytes=2048, max_depth=64),
                             node_archives={platform.machine(): dict(name='fixture.tar.gz', sha256=managed.digest(self.archive))})
        self.calls = []

    def cli(self, argv, **kwargs):
        self.calls.append((argv, kwargs))
        if 'ci' in argv:
            package = Path(kwargs['cwd']) / 'node_modules/openclaw'
            package.mkdir(parents=True)
            (package / 'package.json').write_text(json.dumps({'version':self.manifest['openclaw_version']}))
            (package / 'openclaw.mjs').write_text('fixture module')
        if '--version' in argv:
            return 'v' + self.manifest['node_version'] if len(argv) == 2 else self.manifest['openclaw_version']
        if 'config' in argv and 'OPENCLAW_CONFIG_PATH' in kwargs.get('env', {}):
            config = Path(kwargs['env']['OPENCLAW_CONFIG_PATH'])
            value = json.loads(config.read_text())
            if 'patch' in argv:
                patch_value = json.loads(kwargs['input_data'])
                if '--replace-path' in argv: value['agents']['defaults']['models'] = patch_value['agents']['defaults']['models']
                else: value.setdefault('gateway', {}).update(patch_value['gateway'])
                managed.atomic_json(config, value)
            if 'get' in argv:
                for part in argv[argv.index('get') + 1].split('.'): value = value[part]
                return json.dumps(value)
            if 'validate' in argv and '--json' in argv:
                valid = type(value.get('gateway', {}).get('mode')) is str
                output = json.dumps(dict(valid=valid))
                return (0 if valid else 1, output) if kwargs.get('result') else output
        if 'paste-api-key' in argv and '--help' in argv:
            return 'Usage: openclaw models auth paste-api-key [options]\n  --provider <id> Provider\n  --profile-id <id> Profile\n'
        return ''

    @contextmanager
    def build(self):
        def download(url, destination, expected):
            self.assertEqual(expected, managed.digest(self.archive))
            destination.write_bytes(self.archive.read_bytes())
        with patch.object(managed, 'specification', return_value=(self.manifest, self.fingerprint)), \
             patch.object(managed, 'verify_binary_compatibility', return_value=True), \
             patch.object(managed, 'verify_native_addons', return_value=0), \
             patch.object(managed, 'download', side_effect=download) as downloads, \
             patch.object(managed.shutil, 'disk_usage', return_value=SimpleNamespace(free=64 * 1024**3)), \
             patch.object(managed, 'bounded_run', side_effect=self.cli) as runs:
            yield downloads, runs

    @contextmanager
    def native_build(self):
        self.manifest['compatibility'] = dict(version=1, architectures=[platform.machine()], minimum_macos='13.5')
        scanner = managed.verify_native_addons
        def cli(argv, **kwargs):
            result = self.cli(argv, **kwargs)
            if 'ci' in argv:
                (Path(kwargs['cwd']) / 'node_modules/openclaw/native.node').write_bytes(macho(platform.machine()))
            return result
        with self.build() as (downloads, runs), patch.object(managed, 'verify_native_addons', wraps=scanner):
            runs.side_effect = cli
            yield downloads, runs

    @contextmanager
    def crash_at(self, phase):
        original = managed.ProvisioningJournal.record
        def record(journal, *args, **kwargs):
            value = original(journal, *args, **kwargs)
            if value['phase'] == phase and (phase != 'staging' or value['stage_identity'] is not None):
                raise Interrupted()
            return value
        with patch.object(managed.ProvisioningJournal, 'record', new=record):
            yield

    def sealed(self, directory, fingerprint):
        directory.mkdir(mode=0o700)
        (directory / 'code').write_text('previous verified code')
        (directory / 'package').mkdir()
        (directory / 'package/package-lock.json').write_text('{}')
        managed.atomic_json(directory / managed.CLI_CAPABILITY_FILE, dict(version=1,
            package_lock_sha256=hashlib.sha256(b'{}').hexdigest(), capabilities=list(managed.CLI_CAPABILITIES)))
        managed.atomic_json(directory / 'integrity.json', dict(fingerprint=fingerprint, files=managed.seal(directory)))
        return directory

    def marker(self):
        with managed.ProvisioningJournal(self.root) as journal:
            return journal.read()

    def preserve_active(self):
        old = self.sealed(self.root / 'installations/old', 'old')
        managed.atomic_json(self.root / 'runtime.json', {'fixture':'previous descriptor'})
        before = {p.relative_to(self.root):p.read_bytes() for p in old.rglob('*') if p.is_file()}
        before[Path('runtime.json')] = (self.root / 'runtime.json').read_bytes()
        return before

    def assert_preserved(self, before):
        for name, data in before.items():
            self.assertEqual((self.root / name).read_bytes(), data)

    def test_incomplete_stage_is_removed_without_touching_other_work(self):
        for phase in ('staging', 'sealing'):
            with self.subTest(phase=phase):
                self.root = self.base / phase; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                unrelated = self.root / 'installations/.stage-unrelated'
                unrelated.mkdir(); (unrelated / 'keep').write_text('unrelated')
                with self.build() as (downloads, _):
                    with self.crash_at(phase), self.assertRaises(Interrupted):
                        managed.install(self.resources, self.root)
                    record = self.marker(); stage = self.root / 'installations' / ('.stage-' + record['stage_id'])
                    self.assertTrue(stage.exists())
                    downloads.reset_mock()
                    target, fingerprint, _ = managed.install(self.resources, self.root)
                    downloads.assert_called_once()
                    self.assertFalse(stage.exists())
                    self.assertTrue(managed.validate_install(target, fingerprint, force_full=True))
                self.assertEqual((unrelated / 'keep').read_text(), 'unrelated')
                self.assert_preserved(before)

    def test_sealed_stage_resumes_only_after_full_integrity_validation(self):
        for phase in ('sealed', 'promoting'):
            with self.subTest(phase=phase):
                self.root = self.base / phase; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                with self.build() as (downloads, runs):
                    with self.crash_at(phase), self.assertRaises(Interrupted):
                        managed.install(self.resources, self.root)
                    downloads.reset_mock(); runs.reset_mock()
                    with patch.object(managed, '_hash_installation_file', wraps=managed._hash_installation_file) as hashes:
                        target, fingerprint, _ = managed.install(self.resources, self.root)
                    self.assertGreater(hashes.call_count, 0)
                    downloads.assert_not_called(); runs.assert_not_called()
                    self.assertTrue(managed.validate_install(target, fingerprint))
                self.assert_preserved(before)

    def test_corrupt_sealed_stage_and_changed_bundle_are_not_resumed(self):
        for change in ('contents', 'fingerprint'):
            with self.subTest(change=change):
                self.root = self.base / change; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                with self.build():
                    with self.crash_at('sealed'), self.assertRaises(Interrupted):
                        managed.install(self.resources, self.root)
                record = self.marker()
                stage = self.root / 'installations' / ('.stage-' + record['stage_id'])
                if change == 'contents': (stage / 'node/bin/node').write_text('tampered')
                else: self.fingerprint = hashlib.sha256(b'new-bundle').hexdigest()
                with self.build() as (downloads, _):
                    target, fingerprint, _ = managed.install(self.resources, self.root)
                    downloads.assert_called_once()
                self.assertFalse(stage.exists())
                self.assertTrue(managed.validate_install(target, fingerprint))

    def test_promotion_crashes_preserve_active_and_resume_without_reinstallation(self):
        for crash_after in ('quarantine', 'promotion'):
            with self.subTest(after=crash_after):
                self.root = self.base / crash_after; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                target = self.root / 'installations' / self.fingerprint
                target.mkdir(mode=0o700); (target / 'broken').write_text('bad')
                rename = Path.rename
                def interrupt(path, destination):
                    result = rename(path, destination)
                    if (crash_after == 'quarantine' and Path(destination).name.startswith('.corrupt-') or
                            crash_after == 'promotion' and path.name.startswith('.stage-')):
                        raise Interrupted()
                    return result
                with self.build() as (downloads, runs):
                    with patch.object(Path, 'rename', new=interrupt), self.assertRaises(Interrupted):
                        managed.install(self.resources, self.root)
                    self.assertEqual(self.marker()['phase'], 'promoting')
                    downloads.reset_mock(); runs.reset_mock()
                    installed, fingerprint, _ = managed.install(self.resources, self.root)
                    downloads.assert_not_called(); runs.assert_not_called()
                self.assertTrue(managed.validate_install(installed, fingerprint))
                self.assertEqual(len(list(target.parent.glob('.corrupt-*'))), 1)
                self.assert_preserved(before)

    def test_existing_verified_target_wins_over_recovered_duplicate(self):
        with self.build():
            target, _, _ = managed.install(self.resources, self.root)
            identity = target.stat().st_ino
            with managed.ProvisioningJournal(self.root) as journal:
                stage_id = 'a' * 32
                stage = self.sealed(target.parent / ('.stage-' + stage_id), self.fingerprint)
                info = stage.stat()
                journal.record('sealed', self.fingerprint, stage_id, dict(device=info.st_dev, inode=info.st_ino))
            with self.build() as (downloads, runs):
                installed, _, _ = managed.install(self.resources, self.root)
                downloads.assert_not_called(); runs.assert_not_called()
            self.assertEqual(installed.stat().st_ino, identity)
            self.assertFalse(stage.exists())

    def test_marker_is_private_bounded_and_contains_only_opaque_fields(self):
        snapshots = []
        original = managed.atomic_json
        def capture(path, value, **kwargs):
            if path.name == 'provisioning.json': snapshots.append(value.copy())
            result = original(path, value, **kwargs)
            if path.name == 'provisioning.json':
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
            return result
        with self.build(), patch.object(managed, 'atomic_json', side_effect=capture), \
             patch.object(managed, 'verify_settings'):
            descriptor = managed.ensure(self.resources, self.root, key='secret-api-key-not-in-journal')
        phases = [v['phase'] for v in snapshots]
        for phase in ('staging', 'sealing', 'sealed', 'promoting', 'promoted', 'configuration', 'readback', 'activating', 'activated'):
            self.assertIn(phase, phases)
        for value in snapshots:
            self.assertTrue(managed.ProvisioningJournal.valid(value))
            self.assertLess(len(json.dumps(value)), 4096)
        data = json.dumps(snapshots)
        for forbidden in ('secret-api-key', str(self.root), descriptor['instance_id'], 'gateway', 'config_contents'):
            self.assertNotIn(forbidden, data)
        self.assertFalse((self.root / 'provisioning.json').exists())
        self.assertEqual((self.root / 'provisioning-lease.lock').stat().st_mode & 0o777, 0o600)
        self.assertTrue(all(call[1]['pass_fds'] for call in self.calls))

    def test_interrupted_readback_repeats_authoritative_configuration_checks(self):
        with self.build(), patch.object(managed, 'verify_settings') as readback:
            first = managed.ensure(self.resources, self.root)
            before = (self.root / 'runtime.json').read_bytes()
            config = Path(first['config']).read_bytes()
            readback.reset_mock(); self.calls.clear()
            with self.crash_at('readback'), self.assertRaises(Interrupted):
                managed.ensure(self.resources, self.root)
            self.assertEqual((self.root / 'runtime.json').read_bytes(), before)
            self.assertEqual(Path(first['config']).read_bytes(), config)
            managed.ensure(self.resources, self.root)
            readback.assert_called_once()
            self.assertFalse(any('patch' in argv for argv, _ in self.calls))
            self.assertFalse((self.root / 'provisioning.json').exists())
            # A healthy refresh uses no patch/readback generation or reinstalls.
            readback.reset_mock(); self.calls.clear()
            managed.ensure(self.resources, self.root)
            readback.assert_not_called()
            self.assertFalse(any('patch' in argv for argv, _ in self.calls))

    def test_activation_flag_survives_repeated_interruption(self):
        original = managed.atomic_json
        def interrupt(path, value, **kwargs):
            if path.name == 'activation-verification.json': raise Interrupted()
            original(path, value, **kwargs)
        with self.build(), patch.object(managed, 'verify_settings'):
            with patch.object(managed, 'atomic_json', side_effect=interrupt), self.assertRaises(Interrupted):
                managed.ensure(self.resources, self.root)
            self.assertEqual(self.marker()['phase'], 'activating')
            descriptor = managed.load_descriptor(self.root / 'runtime.json')
            with self.crash_at('configuration'), self.assertRaises(Interrupted):
                managed.ensure(self.resources, self.root)
            flag = self.root / 'activation-verification.json'
            self.assertEqual(json.loads(flag.read_text())['installation_fingerprint'], descriptor['installation_fingerprint'])
            managed.ensure(self.resources, self.root)
            self.assertTrue(flag.exists())
            self.assertFalse((self.root / 'provisioning.json').exists())

    def test_failed_readback_cannot_publish_new_runtime_or_change_old_configuration(self):
        with self.build(), patch.object(managed, 'verify_settings'):
            first = managed.ensure(self.resources, self.root)
        before = (self.root / 'runtime.json').read_bytes()
        config = Path(first['config']).read_bytes()
        self.fingerprint = hashlib.sha256(b'new-bundle').hexdigest()
        with self.build(), patch.object(managed, 'verify_settings', side_effect=managed.ManagedRuntimeError('readback failed')):
            with self.assertRaisesRegex(managed.ManagedRuntimeError, 'readback failed'):
                managed.ensure(self.resources, self.root)
        self.assertEqual((self.root / 'runtime.json').read_bytes(), before)
        self.assertEqual(Path(first['config']).read_bytes(), config)
        self.assertTrue(managed.validate_install(Path(first['node']).parents[2], first['installation_fingerprint']))

    def test_malformed_markers_cannot_trigger_cleanup_or_installation(self):
        before = self.preserve_active()
        valid = dict(version=1, phase='staging', fingerprint=self.fingerprint, stage_id='a'*32, stage_identity=None)
        cases = [b'{', b'x'*4097, b'['*1500 + b']'*1500, json.dumps({**valid, 'stage_id':'../outside'}).encode(),
                 json.dumps({**valid, 'version':True}).encode(), json.dumps({**valid, 'phase':[]}).encode(),
                 json.dumps({**valid, 'stage_identity':{'device':True, 'inode':1}}).encode(),
                 json.dumps({**valid, 'extra':'secret'}).encode(),
                 json.dumps(valid).replace('"version": 1', '"version": 1, "version": 1').encode()]
        for data in cases:
            with self.subTest(data=data[:80]), self.build() as (downloads, runs):
                marker = self.root / 'provisioning.json'
                marker.write_bytes(data); marker.chmod(0o600)
                with self.assertRaisesRegex(managed.ManagedRuntimeError, 'journal needs attention'):
                    managed.install(self.resources, self.root)
                downloads.assert_not_called(); runs.assert_not_called()
                self.assert_preserved(before)

    def test_marker_symlink_or_fifo_is_rejected_without_following_or_blocking(self):
        marker = self.root / 'provisioning.json'
        outside = self.base / 'keep'; outside.write_text('keep')
        marker.symlink_to(outside)
        for kind in ('symlink', 'fifo'):
            with self.subTest(kind=kind), managed.ProvisioningJournal(self.root) as journal:
                if kind == 'fifo': marker.unlink(); os.mkfifo(marker, 0o600)
                with self.assertRaises(managed.ManagedRuntimeError): journal.read()
        self.assertEqual(outside.read_text(), 'keep')
        marker.unlink()

    def test_unbound_empty_stage_can_be_removed_but_unbound_contents_are_preserved(self):
        with managed.ProvisioningJournal(self.root) as journal:
            record = journal.record('staging', self.fingerprint, 'a'*32)
            stage = journal.stage(record); stage.mkdir(mode=0o700)
            journal.recover_stage(self.fingerprint)
            self.assertFalse(stage.exists()); self.assertIsNone(journal.read())
            record = journal.record('staging', self.fingerprint, 'b'*32)
            stage = journal.stage(record); stage.mkdir(mode=0o700); (stage / 'unexpected').write_text('keep')
            with self.assertRaisesRegex(managed.ManagedRuntimeError, 'not empty'):
                journal.recover_stage(self.fingerprint)
            self.assertEqual((stage / 'unexpected').read_text(), 'keep')

    def test_stage_replacement_is_rejected_and_nested_symlink_cleanup_is_confined(self):
        outside = self.base / 'outside'; outside.mkdir(); (outside / 'keep').write_text('keep')
        with managed.ProvisioningJournal(self.root) as journal:
            record = journal.record('staging', self.fingerprint, 'a'*32)
            stage = journal.stage(record); stage.mkdir(mode=0o700)
            info = stage.stat()
            record = journal.record('staging', self.fingerprint, 'a'*32, dict(device=info.st_dev, inode=info.st_ino))
            moved = stage.with_name('moved'); stage.rename(moved); stage.mkdir(mode=0o700)
            (stage / 'replacement').write_text('keep')
            with self.assertRaisesRegex(managed.ManagedRuntimeError, 'identity changed'):
                journal.recover_stage(self.fingerprint)
            self.assertEqual((stage / 'replacement').read_text(), 'keep')
            (stage / 'replacement').unlink(); stage.rmdir(); moved.rename(stage)
            (stage / 'link').symlink_to(outside, target_is_directory=True)
            journal.recover_stage(self.fingerprint)
            self.assertFalse(stage.exists())
        self.assertEqual((outside / 'keep').read_text(), 'keep')

    def test_journal_write_failure_prevents_payload_work_and_preserves_previous_marker(self):
        before = self.preserve_active()
        with managed.ProvisioningJournal(self.root) as journal:
            journal.record('configuration', 'old')
        previous = (self.root / 'provisioning.json').read_bytes()
        replace = os.replace
        def fail(source, target, **kwargs):
            if Path(target).name == 'provisioning.json': raise OSError('injected write failure')
            return replace(source, target, **kwargs)
        with self.build() as (downloads, runs), patch.object(os, 'replace', side_effect=fail):
            with self.assertRaises(OSError): managed.install(self.resources, self.root)
            downloads.assert_not_called(); runs.assert_not_called()
        self.assertEqual((self.root / 'provisioning.json').read_bytes(), previous)
        self.assertFalse(list(self.root.glob('.provisioning.json*')))
        self.assertFalse(list((self.root / 'installations').glob('.stage-*')))
        self.assert_preserved(before)

    def test_space_budget_counts_only_remaining_allocations_and_accepts_exact_headroom(self):
        phases = {'download':46104, 'extraction':45080, 'npm installation':40984, 'promotion':16}
        with patch.object(managed, 'PROVISIONING_RESERVE_BYTES', 16), patch.object(managed, 'PROVISIONING_TEMPORARY_BYTES', 8):
            for phase, required in phases.items():
                with self.subTest(phase=phase):
                    with patch.object(managed.shutil, 'disk_usage', return_value=SimpleNamespace(free=required)):
                        managed.require_provisioning_space(self.root, self.manifest, phase)
                    with patch.object(managed.shutil, 'disk_usage', return_value=SimpleNamespace(free=required - 1)):
                        with self.assertRaises(managed.ProvisioningResourceError) as caught:
                            managed.require_provisioning_space(self.root, self.manifest, phase)
                    self.assertEqual(caught.exception.required_bytes, required)
                    self.assertEqual(caught.exception.available_bytes, required - 1)
                    self.assertEqual(caught.exception.code, 'local_resource_disk_space')

    def test_space_shortage_at_each_phase_preserves_working_runtime(self):
        for index, phase in enumerate(('download', 'extraction', 'npm installation', 'promotion')):
            with self.subTest(phase=phase):
                self.root = self.base / f'space-{index}'; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                with self.build() as (downloads, runs), \
                     patch.object(managed.shutil, 'disk_usage', side_effect=[SimpleNamespace(free=64 * 1024**3)] * index + [SimpleNamespace(free=0)]) as capacity, \
                     patch.object(tarfile.TarFile, 'extractall', autospec=True, side_effect=tarfile.TarFile.extractall) as extract:
                    with self.assertRaises(managed.ProvisioningResourceError) as caught:
                        managed.install(self.resources, self.root)
                    self.assertEqual(caught.exception.phase, phase)
                    self.assertEqual(capacity.call_count, index + 1)
                    self.assertEqual(downloads.call_count, 0 if index == 0 else 1)
                    self.assertEqual(extract.call_count, 0 if index < 2 else 1)
                    self.assertEqual(runs.call_count, {2: 1, 3: 10}.get(index, 0))
                self.assert_preserved(before)
                stages = list((self.root / 'installations').glob('.stage-*'))
                self.assertEqual(len(stages), 1 if phase == 'promotion' else 0)
                if phase == 'promotion':
                    self.assertEqual(self.marker()['phase'], 'sealed')
                    with self.build() as (downloads, runs):
                        managed.install(self.resources, self.root)
                        downloads.assert_not_called(); runs.assert_not_called()
                    self.assert_preserved(before)

    def test_recovered_stage_checks_space_before_moving_any_existing_target(self):
        with self.build():
            with self.crash_at('sealed'), self.assertRaises(Interrupted):
                managed.install(self.resources, self.root)
        broken = self.root / 'installations' / self.fingerprint
        broken.mkdir(mode=0o700); (broken / 'keep').write_text('retained until safe promotion')
        identity = broken.stat().st_ino
        with self.build() as (downloads, runs), patch.object(managed.shutil, 'disk_usage', return_value=SimpleNamespace(free=0)):
            with self.assertRaises(managed.ProvisioningResourceError): managed.install(self.resources, self.root)
            downloads.assert_not_called(); runs.assert_not_called()
        self.assertEqual(broken.stat().st_ino, identity)
        self.assertFalse(list(broken.parent.glob('.corrupt-*')))
        self.assertEqual(self.marker()['phase'], 'sealed')

    def test_healthy_installation_skips_provisioning_space_checks(self):
        with self.build():
            first = managed.install(self.resources, self.root)
            with patch.object(managed.shutil, 'disk_usage', side_effect=AssertionError('healthy runtime must not provision')):
                self.assertEqual(managed.install(self.resources, self.root), first)

    def test_archive_collisions_reject_before_any_extraction_or_cli_and_preserve_active_install(self):
        cases = [
            [('fixture/extra', tarfile.REGTYPE), ('fixture/extra', tarfile.REGTYPE)],
            [('fixture/Extra', tarfile.REGTYPE), ('fixture/extra', tarfile.REGTYPE)],
            [('fixture/caf\u00e9', tarfile.REGTYPE), ('fixture/cafe\u0301', tarfile.REGTYPE)],
            [('fixture/More/a', tarfile.REGTYPE), ('fixture/more/b', tarfile.REGTYPE)],
            [('fixture/extra', tarfile.REGTYPE), ('fixture/extra/child', tarfile.REGTYPE)],
            [('fixture/extra/child', tarfile.REGTYPE), ('fixture/extra', tarfile.REGTYPE)],
            [('fixture/extra', tarfile.SYMTYPE), ('fixture/extra/child', tarfile.REGTYPE)],
            [('fixture/extra', tarfile.DIRTYPE), ('fixture/extra/', tarfile.DIRTYPE)],
        ]
        for index, entries in enumerate(cases):
            with self.subTest(entries=entries):
                self.root = self.base / f'archive-{index}'; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                with tarfile.open(self.archive, 'w:gz') as archive:
                    # A collision late in the archive must not extract earlier valid entries.
                    for name, kind in [('fixture/bin/node', tarfile.REGTYPE), *entries]:
                        info = tarfile.TarInfo(name); info.type = kind
                        if kind == tarfile.REGTYPE:
                            info.size = 7; archive.addfile(info, io.BytesIO(b'fixture'))
                        else:
                            info.linkname = 'target' if kind == tarfile.SYMTYPE else ''
                            archive.addfile(info)
                self.manifest['node_archives'][platform.machine()]['sha256'] = managed.digest(self.archive)
                with self.build() as (downloads, runs), patch.object(tarfile.TarFile, 'extractall') as extract:
                    with self.assertRaisesRegex(managed.ManagedRuntimeError, 'path collision'):
                        managed.install(self.resources, self.root)
                    downloads.assert_called_once(); extract.assert_not_called(); runs.assert_not_called()
                self.assert_preserved(before)
                self.assertIsNone(self.marker())
                self.assertFalse(list((self.root / 'installations').glob('.stage-*')))
                self.assertFalse((self.root / 'installations' / self.fingerprint).exists())

    def test_archive_limits_reject_before_extraction_and_preserve_active_install(self):
        cases = [
            ('member-count', dict(max_members=2), [('fixture/a', 1), ('fixture/b', 1), ('fixture/c', 1)]),
            ('total expanded-size', dict(max_expanded_bytes=10, max_file_bytes=8), [('fixture/a', 6), ('fixture/b', 6)]),
            ('individual-file size', dict(max_file_bytes=5), [('fixture/a', 6)]),
            ('path-depth', dict(max_depth=2), [('fixture/bin/node', 1)]),
        ]
        for index, (reason, overrides, entries) in enumerate(cases):
            with self.subTest(reason=reason):
                self.root = self.base / f'archive-limit-{index}'; self.root.mkdir(mode=0o700)
                (self.root / 'installations').mkdir(mode=0o700)
                before = self.preserve_active()
                limits = dict(version=1, max_members=20000, max_namespace_nodes=250000,
                              max_expanded_bytes=4096,
                              max_file_bytes=2048, max_depth=64)
                limits.update(overrides)
                self.manifest['node_archive_limits'] = limits
                with tarfile.open(self.archive, 'w:') as archive:
                    for name, size in entries:
                        info = tarfile.TarInfo(name); info.size = size
                        archive.addfile(info, io.BytesIO(b'x' * size))
                self.manifest['node_archives'][platform.machine()]['sha256'] = managed.digest(self.archive)
                with self.build() as (downloads, runs), patch.object(tarfile.TarFile, 'extractall') as extract:
                    with self.assertRaisesRegex(managed.ManagedRuntimeError, reason):
                        managed.install(self.resources, self.root)
                    downloads.assert_called_once(); extract.assert_not_called(); runs.assert_not_called()
                self.assert_preserved(before)
                self.assertIsNone(self.marker())
                self.assertFalse(list((self.root / 'installations').glob('.stage-*')))

    def test_huge_declared_file_is_rejected_from_tiny_tar_header_before_extraction(self):
        self.root = self.base / 'archive-huge'; self.root.mkdir(mode=0o700)
        (self.root / 'installations').mkdir(mode=0o700)
        before = self.preserve_active()
        self.manifest['node_archive_limits'] = dict(version=1, max_members=20000, max_namespace_nodes=250000,
            max_expanded_bytes=4096, max_file_bytes=2048, max_depth=64)
        # Only a tar header and end markers are written. Validation must reject
        # the declared size without seeking through or extracting a huge body.
        info = tarfile.TarInfo('fixture/huge.bin'); info.size = 1024 * 1024 * 1024
        with self.archive.open('wb') as output:
            output.write(info.tobuf())
            output.write(b'\0' * 1024)
        self.manifest['node_archives'][platform.machine()]['sha256'] = managed.digest(self.archive)
        with self.build() as (downloads, runs), patch.object(tarfile.TarFile, 'extractall') as extract:
            with self.assertRaisesRegex(managed.ManagedRuntimeError, 'individual-file size'):
                managed.install(self.resources, self.root)
            downloads.assert_called_once(); extract.assert_not_called(); runs.assert_not_called()
        self.assert_preserved(before)
        self.assertIsNone(self.marker())
        self.assertFalse(list((self.root / 'installations').glob('.stage-*')))

    def test_unambiguous_archive_with_late_directories_and_internal_link_installs(self):
        with tarfile.open(self.archive, 'w:gz') as archive:
            for name in ('bin/node', 'lib/node_modules/npm/bin/npm-cli.js'):
                info = tarfile.TarInfo('./fixture/' + name); info.size = 7; info.mode = 0o700
                archive.addfile(info, io.BytesIO(b'fixture'))
            link = tarfile.TarInfo('fixture/bin/npm'); link.type = tarfile.SYMTYPE
            link.linkname = '../lib/node_modules/npm/bin/npm-cli.js'; archive.addfile(link)
            for name in ('fixture/', 'fixture/bin/'):
                info = tarfile.TarInfo(name); info.type = tarfile.DIRTYPE; info.mode = 0o700
                archive.addfile(info)
        self.manifest['node_archives'][platform.machine()]['sha256'] = managed.digest(self.archive)
        with self.build() as (downloads, runs):
            target, fingerprint, _ = managed.install(self.resources, self.root)
            downloads.assert_called_once()
            self.assertEqual(runs.call_count, 10)  # Three launch/install commands plus seven contract probes.
        self.assertTrue(managed.validate_install(target, fingerprint, force_full=True))
        self.assertEqual((target / 'node/bin/npm').read_bytes(), b'fixture')
        self.assertTrue((target / 'node/bin/npm').is_symlink())
        self.assertEqual((target / 'node/bin/node').read_bytes(), b'fixture')

    def test_unreadable_capacity_fails_before_download_instead_of_assuming_room(self):
        for free in (None, -1, True, float('inf')):
            with self.subTest(free=free), patch.object(managed.shutil, 'disk_usage', return_value=SimpleNamespace(free=free)):
                with self.assertRaises(managed.ProvisioningResourceError) as caught:
                    managed.require_provisioning_space(self.root, self.manifest, 'download')
                self.assertEqual(caught.exception.code, 'local_resource_disk_space_check')
        before = self.preserve_active()
        with self.build() as (downloads, runs), patch.object(managed.shutil, 'disk_usage', side_effect=OSError('unavailable')):
            with self.assertRaises(managed.ProvisioningResourceError): managed.install(self.resources, self.root)
            downloads.assert_not_called(); runs.assert_not_called()
        self.assert_preserved(before)

    def test_invalid_manifest_estimates_are_not_silently_used(self):
        values = [None, {}, {'version':2}, {**self.manifest['provisioning_space'], 'extra':1}]
        values += [{**self.manifest['provisioning_space'], 'node_archive_bytes':value}
                   for value in (True, 0, -1, '1024', 1.5, 65 * 1024**3)]
        values += [{**self.manifest['provisioning_space'], 'package_expanded_bytes':1}]
        for value in values:
            with self.subTest(value=value), patch.object(managed.shutil, 'disk_usage') as capacity:
                with self.assertRaisesRegex(managed.ManagedRuntimeError, 'space estimates are invalid'):
                    managed.require_provisioning_space(self.root, {**self.manifest, 'provisioning_space':value}, 'download')
                capacity.assert_not_called()

    def test_disk_error_keeps_its_code_and_never_becomes_provider_capacity(self):
        from request_policy import classify_failure
        for available in (429 * 1024**2, 503 * 1024**2):
            error = managed.ProvisioningResourceError('download', 1024**3, available)
            failure = classify_failure(error, 1000)
            self.assertEqual(failure.code, 'local_resource_disk_space')
            self.assertEqual(failure.kind, 'configuration')
            self.assertEqual(failure.retry_at, 0)
            self.assertIsNone(failure.provider)

    def test_private_directory_acl_and_access_flags_fail_closed_without_repair(self):
        with patch.object(managed, '_extended_acl_entry_count', return_value=1):
            with self.assertRaises(managed.PrivateDirectoryError) as caught:
                managed.check_private_directory(self.root, repair=True)
            self.assertEqual(caught.exception.code, 'private_directory_acl')
        with patch.object(managed, '_extended_acl_entry_count', side_effect=OSError('unavailable')):
            with self.assertRaises(managed.PrivateDirectoryError) as caught:
                managed.check_private_directory(self.root, repair=True)
            self.assertEqual(caught.exception.code, 'private_directory_acl')
        with patch.object(managed, '_unexpected_private_directory_flags', return_value=True):
            with self.assertRaises(managed.PrivateDirectoryError) as caught:
                managed.check_private_directory(self.root, repair=True)
            self.assertEqual(caught.exception.code, 'private_directory_flags')
        self.assertEqual(managed._unexpected_private_directory_flags(0), False)

    def test_configuration_delta_only_contains_differing_managed_leaves(self):
        desired = {'gateway': {'mode': 'local', 'port': 12},
                   'agents': {'defaults': {'workspace': '/new', 'models': {'new-model': {}}}},
                   'plugins': {'enabled': True}}
        actual = {'gateway': {'mode': 'local', 'port': 12, 'custom': 'keep'},
                  'agents': {'defaults': {'workspace': '/old', 'models': {'old-model': {}}, 'extra': 3}},
                  'plugins': {'enabled': True, 'custom': 4}, 'unrelated': True}
        self.assertEqual(managed.configuration_delta(actual, desired), {
            'agents': {'defaults': {'workspace': '/new', 'models': {'new-model': {}}}}})
        self.assertEqual(managed.configuration_delta(desired, desired), {})
        self.assertEqual(managed.configuration_patch_arguments('/private/openclaw', {'plugins': {'enabled': True}}),
                         ['/private/openclaw', 'config', 'patch', '--stdin'])
        self.assertEqual(managed.configuration_patch_arguments('/private/openclaw', {'agents': {'defaults': {'models': {'new': {}}}}}),
                         ['/private/openclaw', 'config', 'patch', '--stdin', '--replace-path', 'agents.defaults.models'])

    def test_managed_configuration_replaces_stale_model_policy(self):
        from request_policy import ALL_MODELS

        token = self.root / 'gateway-token'
        token.write_text('fixture-token')
        desired = managed.desired_settings(self.root / 'workspace', token, 24200)
        actual = json.loads(json.dumps(desired))
        actual['agents']['defaults']['modelPolicy'] = {
            'allow': [*ALL_MODELS[:-1], 'google/gemini-3-flash-preview'],
        }
        self.assertFalse(managed.contains_settings(actual, desired))
        self.assertEqual(managed.configuration_delta(actual, desired), {
            'agents': {'defaults': {'modelPolicy': {'allow': list(ALL_MODELS)}}},
        })
        self.assertEqual(managed.merge_settings(actual, desired), desired)

    def test_configuration_path_fence_detects_state_and_config_replacement(self):
        state = self.root / 'state'; state.mkdir(mode=0o700)
        config = state / 'openclaw.json'; config.write_text('{}'); config.chmod(0o600)
        fence = managed.ConfigurationPathFence(state, config)
        snapshot = fence.snapshot()
        replacement = state / 'replacement'; replacement.write_text('{}'); replacement.chmod(0o600)
        os.replace(replacement, config)
        with self.assertRaises(managed.ConfigurationPathError): fence.verify(snapshot)

    def test_configuration_subprocess_cannot_replace_its_bound_file(self):
        state = self.root / 'state'; state.mkdir(mode=0o700)
        config = state / 'openclaw.json'; config.write_text('{}'); config.chmod(0o600)
        replacement = state / 'replacement.json'; replacement.write_text('{"new":true}'); replacement.chmod(0o600)
        fence = managed.ConfigurationPathFence(state, config)
        script = 'import os,sys; os.replace(sys.argv[1], sys.argv[2])'
        with self.assertRaises(managed.ConfigurationPathError):
            managed.bounded_run([sys.executable, '-c', script, str(replacement), str(config)], path_fence=fence)
        self.assertEqual(json.loads(config.read_text()), {'new': True})

    def test_configuration_writer_can_export_only_into_the_bound_private_directory(self):
        state = self.root / 'state'; state.mkdir(mode=0o700)
        config = state / 'openclaw.json'
        managed.atomic_json(config, {'old': True})
        fence = managed.ConfigurationPathFence(state, config)
        command = [sys.executable, '-c', 'import os,sys; os.replace(sys.argv[1], sys.argv[2])']
        replacement = state / 'replacement.json'
        managed.atomic_json(replacement, {'new': True})
        managed.bounded_run(command + [str(replacement), str(config)], path_fence=fence,
                            allow_config_export=True)
        self.assertEqual(json.loads(config.read_text()), {'new': True})
        managed.atomic_json(replacement, {})
        replacement.chmod(0o644)
        with self.assertRaises(managed.ConfigurationPathError):
            managed.bounded_run(command + [str(replacement), str(config)], path_fence=fence,
                                allow_config_export=True)
        before = fence.snapshot()
        state.rename(self.root / 'previous')
        state.mkdir(mode=0o700)
        managed.atomic_json(config, {})
        with self.assertRaises(managed.ConfigurationPathError):
            fence.verify(before, allow_config_export=True)

    def test_read_only_database_health_is_bounded_and_distinguishes_corruption(self):
        import sqlite3
        state = self.root / 'state'; state.mkdir(mode=0o700)
        good = state / 'openclaw.sqlite'
        with closing(sqlite3.connect(good)) as database: database.execute('CREATE TABLE state (value TEXT)')
        self.assertEqual(managed.read_only_database_health(good), 'ok')
        before = good.stat()
        self.assertEqual(managed.read_only_database_health(good), 'ok')
        self.assertEqual(good.stat().st_mtime_ns, before.st_mtime_ns)
        corrupt = state / 'bad.sqlite'; corrupt.write_bytes(b'not a sqlite database')
        self.assertEqual(managed.read_only_database_health(corrupt), 'corrupt')
        self.assertEqual(managed.read_only_database_health(state / 'absent.sqlite'), 'missing')

    def test_read_only_database_locked_or_expired_is_inconclusive(self):
        import sqlite3
        state = self.root / 'state'; state.mkdir(mode=0o700)
        path = state / 'openclaw.sqlite'
        with closing(sqlite3.connect(path)) as database: database.execute('CREATE TABLE state (value TEXT)')
        with patch.object(managed.time, 'monotonic', side_effect=[0.0, 2.0, 2.0]):
            self.assertEqual(managed.read_only_database_health(path, timeout=0.5), 'inconclusive')
        self.assertIn(managed.read_only_database_health(path), {'ok', 'inconclusive'})

    def test_read_only_database_timeout_interrupts_an_inflight_check(self):
        import sqlite3
        state = self.root / 'state'; state.mkdir(mode=0o700)
        path = state / 'openclaw.sqlite'; path.write_bytes(b'fixture')
        interrupted = threading.Event()
        class SlowConnection:
            def execute(self, statement):
                if statement.startswith('PRAGMA busy_timeout='): return self
                if statement == 'PRAGMA quick_check(1)':
                    if not interrupted.wait(1): raise AssertionError('health check was not interrupted')
                    raise sqlite3.OperationalError('interrupted')
                raise AssertionError('unexpected query')
            def set_progress_handler(self, *_): pass
            def interrupt(self): interrupted.set()
            def close(self): pass
        with patch('managed_openclaw.sqlite3.connect', return_value=SlowConnection()):
            self.assertEqual(managed.read_only_database_health(path, timeout=0.02), 'inconclusive')
        self.assertTrue(interrupted.is_set())

    def test_read_only_database_path_replacement_is_inconclusive(self):
        state = self.root / 'state'; state.mkdir(mode=0o700)
        path = state / 'openclaw.sqlite'; path.write_bytes(b'original')
        replacement = state / 'replacement.sqlite'; replacement.write_bytes(b'replacement')
        class ReplacingConnection:
            class Cursor:
                def fetchone(self): return ('ok',)
            def execute(self, statement):
                if statement.startswith('PRAGMA busy_timeout='): return self
                os.replace(replacement, path)
                return self.Cursor()
            def set_progress_handler(self, *_): pass
            def interrupt(self): pass
            def close(self): pass
        with patch('managed_openclaw.sqlite3.connect', return_value=ReplacingConnection()):
            self.assertEqual(managed.read_only_database_health(path), 'inconclusive')
        self.assertEqual(path.read_bytes(), b'replacement')

    def test_database_corruption_and_inconclusive_audits_are_not_repaired_automatically(self):
        for cause in ('database_corrupt', 'database_inconclusive', 'private_configuration_path_changed'):
            with self.subTest(cause=cause), patch.object(managed, 'require_offline'), \
                 patch.object(managed, 'audit', return_value={'ok':False, 'causes':[cause], 'fingerprint':'fixture'}), \
                 patch.object(managed, 'ensure') as provision:
                with self.assertRaises(managed.ManagedRuntimeError):
                    managed.repair(self.root / 'runtime.json', self.resources)
                provision.assert_not_called()

    def test_macho_compatibility_checks_architecture_minimum_os_and_binary_identity(self):
        import struct
        node = self.base / 'node'
        command = struct.pack('<IIIIII', 0x32, 24, 1, (13 << 16) | (5 << 8),
                              (14 << 16), 0)
        header = bytearray(32)
        header[:4] = b'\xcf\xfa\xed\xfe'
        struct.pack_into('<I', header, 4, 0x0100000C)
        struct.pack_into('<II', header, 16, 1, len(command))
        node.write_bytes(header + command)
        manifest = {**self.manifest, 'compatibility': {'version':1, 'architectures':['arm64'], 'minimum_macos':'13.5'}}
        self.assertEqual(managed.inspect_mach_o(node), [('arm64', (13, 5, 0))])
        self.assertTrue(managed.verify_binary_compatibility(node, manifest, process_arch='arm64', macos_version='14.0'))
        with self.assertRaisesRegex(managed.ManagedRuntimeError, 'architecture'):
            managed.verify_binary_compatibility(node, manifest, process_arch='x86_64', macos_version='14.0')
        old_manifest = {**manifest, 'compatibility': {'version':1, 'architectures':['arm64'], 'minimum_macos':'12.0'}}
        with self.assertRaisesRegex(managed.ManagedRuntimeError, 'newer macOS'):
            managed.verify_binary_compatibility(node, old_manifest, process_arch='arm64', macos_version='12.7')

    def test_native_addon_scanner_is_bounded_and_accepts_host_compatible_addon(self):
        import struct
        package = self.base / 'node_modules'; package.mkdir()
        addon = bytearray(32); addon[:4] = b'\xcf\xfa\xed\xfe'
        struct.pack_into('<I', addon, 4, 0x0100000C)
        command = struct.pack('<IIIIII', 0x32, 24, 1, (13 << 16) | (5 << 8), (14 << 16), 0)
        struct.pack_into('<II', addon, 16, 1, len(command))
        (package / 'native.node').write_bytes(addon + command)
        # npm packages may include prebuilds for multiple architectures. The
        # host's package launch check covers the selected module; unrelated
        # architecture variants must not make an otherwise valid install fail.
        alternate = bytearray(32); alternate[:4] = b'\xcf\xfa\xed\xfe'
        struct.pack_into('<I', alternate, 4, 0x01000007)
        struct.pack_into('<II', alternate, 16, 1, len(command))
        (package / 'native-x64-prebuild.node').write_bytes(alternate + command)
        manifest = {**self.manifest, 'compatibility': {'version':1, 'architectures':['arm64'], 'minimum_macos':'13.5'}}
        self.assertEqual(managed.verify_native_addons(package, manifest, process_arch='arm64', macos_version='14.0'), 1)
        # Reproduce the pinned package inventory without creating thousands of fixture files.
        inventory = [(str(package), [], ['resource.js'] * 37261 + ['native.node', 'native-x64-prebuild.node'])]
        with patch.object(managed.os, 'walk', return_value=iter(inventory)):
            self.assertEqual(managed.verify_native_addons(package, manifest, process_arch='arm64', macos_version='14.0'), 1)
        with self.assertRaisesRegex(managed.ManagedRuntimeError, 'bounded work limit'):
            managed.verify_native_addons(package, manifest, maximum_files=0, process_arch='arm64', macos_version='14.0')

    def test_sealed_stage_resumes_with_digest_facts_without_reparsing_native_headers(self):
        with self.native_build() as (downloads, runs):
            with self.crash_at('sealed'), self.assertRaises(Interrupted):
                managed.install(self.resources, self.root)
            record = self.marker()
            stage = self.root / 'installations' / ('.stage-' + record['stage_id'])
            integrity = json.loads((stage / 'integrity.json').read_text())
            value = integrity['files']['package/node_modules/openclaw/native.node']
            self.assertIn(value, integrity['native_addons']['digests'])
            downloads.reset_mock(); runs.reset_mock()
            with patch.object(managed, '_thin_mach_o_slice') as parse:
                target, fingerprint, _ = managed.install(self.resources, self.root)
                parse.assert_not_called()
            downloads.assert_not_called(); runs.assert_not_called()
        self.assertTrue(managed.validate_install(target, fingerprint, force_full=True))
        self.assertEqual(json.loads((target / 'integrity.json').read_text()), integrity)

    def test_legacy_or_corrupt_seal_facts_are_rebuilt_on_stage_recovery(self):
        for legacy in (True, False):
            with self.subTest(legacy=legacy):
                self.root = self.base / ('legacy' if legacy else 'corrupt-facts')
                self.root.mkdir(mode=0o700); (self.root / 'installations').mkdir(mode=0o700)
                with self.native_build() as (downloads, runs):
                    with self.crash_at('sealed'), self.assertRaises(Interrupted):
                        managed.install(self.resources, self.root)
                    stage = self.root / 'installations' / ('.stage-' + self.marker()['stage_id'])
                    integrity = json.loads((stage / 'integrity.json').read_text())
                    if legacy: del integrity['native_addons']
                    else: integrity['native_addons'] = {'version':999, 'digests':'invalid'}
                    managed.atomic_json(stage / 'integrity.json', integrity)
                    downloads.reset_mock(); runs.reset_mock()
                    with patch.object(managed, '_thin_mach_o_slice', wraps=managed._thin_mach_o_slice) as parse:
                        target, fingerprint, _ = managed.install(self.resources, self.root)
                        parse.assert_called_once()
                    downloads.assert_not_called(); runs.assert_not_called()
                refreshed = json.loads((target / 'integrity.json').read_text())
                self.assertEqual(refreshed['files'], integrity['files'])
                self.assertEqual(refreshed['native_addons']['version'], managed.NATIVE_ADDON_FACTS_VERSION)
                self.assertTrue(managed.validate_install(target, fingerprint, force_full=True))

    def test_native_addon_change_between_inspection_and_sealing_prevents_promotion(self):
        before = self.preserve_active()
        original = managed.seal
        def replace(directory):
            (directory / 'package/node_modules/openclaw/native.node').write_bytes(macho(platform.machine(), (15, 0, 0)))
            return original(directory)
        with self.native_build(), patch.object(managed, 'seal', side_effect=replace), \
             self.assertRaisesRegex(managed.ManagedRuntimeError, 'changed while'):
            managed.install(self.resources, self.root)
        self.assert_preserved(before)
        self.assertFalse((self.root / 'installations' / self.fingerprint).exists())
        self.assertEqual(list((self.root / 'installations').glob('.stage-*')), [])

    def test_optional_fact_refresh_write_failure_does_not_change_the_verified_seal(self):
        with self.native_build() as (downloads, runs):
            with self.crash_at('sealed'), self.assertRaises(Interrupted):
                managed.install(self.resources, self.root)
            stage = self.root / 'installations' / ('.stage-' + self.marker()['stage_id'])
            integrity = json.loads((stage / 'integrity.json').read_text())
            del integrity['native_addons']
            managed.atomic_json(stage / 'integrity.json', integrity)
            original = managed.atomic_json
            def fail(path, value, **kwargs):
                if path == stage / 'integrity.json': raise OSError('injected optional cache write failure')
                return original(path, value, **kwargs)
            downloads.reset_mock(); runs.reset_mock()
            with patch.object(managed, 'atomic_json', side_effect=fail):
                target, fingerprint, _ = managed.install(self.resources, self.root)
            downloads.assert_not_called(); runs.assert_not_called()
        self.assertEqual(json.loads((target / 'integrity.json').read_text()), integrity)
        self.assertTrue(managed.validate_install(target, fingerprint, force_full=True))

    def test_live_helper_retains_lease_after_controller_exit(self):
        ready = self.base / 'ready'; release = self.base / 'release'
        helper = """import os,sys,time
from pathlib import Path
os.fstat(int(sys.argv[3]))
Path(sys.argv[1]).write_text(str(os.getpid()))
while not Path(sys.argv[2]).exists(): time.sleep(.01)
"""
        controller = """import sys
from pathlib import Path
import managed_openclaw as managed
root=Path(sys.argv[1])
with managed.locked(root), managed.ProvisioningJournal(root) as journal:
    journal.record('configuration','fixture')
    journal.run([sys.executable,'-c',sys.argv[2],sys.argv[3],sys.argv[4],str(journal.fd)])
"""
        process = subprocess.Popen([sys.executable, '-c', controller, str(self.root), helper, str(ready), str(release)],
                                   env={**os.environ, 'PYTHONPATH':str(Path(managed.__file__).parent)},
                                   stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        helper_pid = None
        try:
            deadline = time.monotonic() + 5
            while not ready.exists() and process.poll() is None and time.monotonic() < deadline: time.sleep(.01)
            self.assertTrue(ready.exists())
            helper_pid = int(ready.read_text())
            process.kill(); process.wait(timeout=5)
            with managed.locked(self.root):
                with self.assertRaisesRegex(managed.ManagedRuntimeError, 'still finishing'):
                    with managed.ProvisioningJournal(self.root): self.fail('orphaned helper lease was lost')
            release.touch()
            deadline = time.monotonic() + 5
            while True:
                try:
                    with managed.ProvisioningJournal(self.root) as journal:
                        self.assertEqual(journal.read()['phase'], 'configuration')
                    break
                except managed.ManagedRuntimeError:
                    if time.monotonic() >= deadline: raise
                    time.sleep(.01)
        finally:
            release.touch()
            if process.poll() is None: process.kill(); process.wait(timeout=5)
            if helper_pid is not None:
                try: os.killpg(helper_pid, signal.SIGKILL)
                except ProcessLookupError: pass
            process.stderr.close()


if __name__ == '__main__':
    unittest.main()
