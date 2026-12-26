import datetime
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import unittest
sys.dont_write_bytecode = True
root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('backup', root / 'Sources/Denote/Resources/denote-backup.py')
backup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(backup)
age_bin = Path.home() / 'Library/Application Support/DenoteBackup/bin'

class BackupTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.notes = self.root / 'notes'
        self.notes.mkdir()
        (self.notes / 'Sensitive title.note.json').write_text('{"plainText":"confidential note contents"}')
        self.repo = self.root / 'repository'
        self.repo.mkdir()
        self.remote = self.root / 'remote.git'
        self.git(['init', '--bare', str(self.remote)])
        self.git(['init', '-b', 'main'], self.repo)
        self.git(['config', 'user.name', 'Test'], self.repo)
        self.git(['config', 'user.email', 'test@example.invalid'], self.repo)
        self.git(['remote', 'add', 'origin', str(self.remote)], self.repo)
        self.identity = self.root / 'key.txt'
        subprocess.run([str(age_bin / 'age-keygen'), '-o', str(self.identity)], check=True, capture_output=True)
        recipient = subprocess.check_output([str(age_bin / 'age-keygen'), '-y', str(self.identity)]).decode().strip()
        (self.repo / 'README.md').write_text('Encrypted backup')
        (self.repo / 'recipient.txt').write_text(recipient)
        self.config = self.root / 'config.json'
        self.config.write_text(json.dumps(dict(enabled=True, repository=str(self.repo), repositoryURL=str(self.remote)[:-4], notes=str(self.notes), recipient=recipient, age=str(age_bin / 'age'))))

    def tearDown(self):
        self.temp.cleanup()

    def git(self, args, cwd=None):
        return subprocess.check_output(['/usr/bin/git', '-c', 'core.hooksPath=/dev/null'] + args, cwd=cwd, stderr=subprocess.DEVNULL)

    def test_encrypted_roundtrip_and_deduplication(self):
        result = backup.snapshot(self.config)
        self.assertTrue(result['ok'], result)
        encrypted = (self.repo / 'notes.tar.gz.age').read_bytes()
        self.assertNotIn(b'confidential note contents', encrypted)
        self.assertNotIn(b'Sensitive title', encrypted)
        files = set(self.git(['ls-tree', '-r', '--name-only', 'HEAD'], self.repo).decode().splitlines())
        self.assertEqual(files, backup.ALLOWED)
        first = self.git(['rev-parse', 'HEAD'], self.repo)
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertEqual(first, self.git(['rev-parse', 'HEAD'], self.repo))
        dest = self.root / 'restored'
        self.assertTrue(backup.restore(self.repo / 'notes.tar.gz.age', self.identity, dest, age_bin / 'age')['ok'])
        self.assertEqual((dest / 'Denote/Sensitive title.note.json').read_bytes(), (self.notes / 'Sensitive title.note.json').read_bytes())
        with self.assertRaises(backup.BackupError):
            backup.restore(self.repo / 'notes.tar.gz.age', self.identity, dest, age_bin / 'age')

    def test_incremental_history_and_restore(self):
        big = self.notes / 'Archive' / 'Large private note.json'
        big.parent.mkdir()
        original = os.urandom(128 * 1024)
        big.write_bytes(original)
        self.assertTrue(backup.snapshot(self.config)['ok'])
        first = self.git(['rev-parse', 'HEAD'], self.repo).decode().strip()
        part, = self.repo.glob('part-*.age')
        self.assertNotIn(b'Large private note', part.read_bytes())
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertEqual(first, self.git(['rev-parse', 'HEAD'], self.repo).decode().strip())
        (self.notes / 'small.json').write_text('small edit')
        self.assertTrue(backup.snapshot(self.config)['ok'])
        changed = self.git(['diff', '--name-only', first, 'HEAD'], self.repo)
        self.assertEqual(changed, b'notes.tar.gz.age\n')
        archive = self.repo / 'notes.tar.gz.age'
        dest = self.root / 'complete'
        backup.restore(archive, self.identity, dest, age_bin / 'age')
        self.assertEqual((dest / 'Denote/Archive' / big.name).read_bytes(), original)
        self.assertEqual((dest / 'Denote/small.json').read_text(), 'small edit')
        # Missing or corrupt parts must fail before writing a single restored note.
        data = part.read_bytes()
        part.unlink()
        for damaged in (None, b'corrupt'):
            if damaged:
                part.write_bytes(damaged)
            with self.assertRaises(backup.BackupError):
                backup.restore(archive, self.identity, self.root / 'incomplete', age_bin / 'age')
            self.assertFalse((self.root / 'incomplete').exists())
        part.write_bytes(data)
        big.write_bytes(os.urandom(128 * 1024))
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertFalse(part.exists())
        big.unlink()
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertFalse(list(self.repo.glob('part-*.age')))
        self.git(['checkout', '--detach', first], self.repo)
        old = self.root / 'old'
        backup.restore(archive, self.identity, old, age_bin / 'age')
        self.assertEqual((old / 'Denote/Archive' / big.name).read_bytes(), original)
        self.assertFalse((old / 'Denote/small.json').exists())

    def test_restore_original_single_archive(self):
        raw = backup.pack([('Denote/old.json', b'old contents')])
        cfg = json.loads(self.config.read_text())
        archive = self.root / 'old.age'
        archive.write_bytes(backup.run([cfg['age'], '-r', cfg['recipient']], data=raw))
        dest = self.root / 'legacy'
        backup.restore(archive, self.identity, dest, age_bin / 'age')
        self.assertEqual((dest / 'Denote/old.json').read_bytes(), b'old contents')

    def test_part_cache_loss_and_public_key_only(self):
        self.identity.unlink()
        (self.notes / 'big').write_bytes(os.urandom(70000))
        self.assertTrue(backup.snapshot(self.config)['ok'])
        (self.repo / '.git/denote-parts.json').unlink()
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertEqual(len(list(self.repo.glob('part-*.age'))), 1)

    def test_paused_backup_is_explicit(self):
        self.assertTrue(backup.snapshot(self.config)['ok'])
        cfg = json.loads(self.config.read_text())
        cfg['enabled'] = False
        self.config.write_text(json.dumps(cfg))
        result = backup.snapshot(self.config)
        self.assertIn('paused', result['message'])
        self.assertNotIn('lastSnapshotHash', result)

    def test_readme_changes_are_not_automatically_published(self):
        self.assertTrue(backup.snapshot(self.config)['ok'])
        (self.repo / 'README.md').write_text('unreviewed edit')
        (self.notes / 'second.note.json').write_text('a changed note')
        self.assertTrue(backup.snapshot(self.config)['ok'])
        self.assertEqual(self.git(['show', 'HEAD:README.md'], self.repo), b'Encrypted backup')

    def test_backup_works_after_private_key_is_removed(self):
        self.identity.unlink()
        result = backup.snapshot(self.config)
        self.assertTrue(result['ok'], result)

    def test_symlink_blocks_upload(self):
        (self.notes / 'link').symlink_to(self.root / 'key.txt')
        result = backup.snapshot(self.config)
        self.assertFalse(result['ok'])
        self.assertFalse((self.repo / 'notes.tar.gz.age').exists())

    def test_unexpected_tracked_plaintext_blocks_upload(self):
        (self.repo / 'plain.txt').write_text('must not upload')
        self.git(['add', 'plain.txt'], self.repo)
        self.assertFalse(backup.snapshot(self.config)['ok'])

    def test_push_retries_then_succeeds(self):
        calls = {'push': 0}
        slept = []
        real = backup.git
        def flaky(repo, args):
            if args[:1] == ['push']:
                calls['push'] += 1
                if calls['push'] < backup.NETWORK_ATTEMPTS:
                    raise backup.BackupError('git failed. Check GitHub sign-in, repository access and network availability.')
            return real(repo, args)
        backup.git = flaky
        backup.time.sleep = lambda delay: slept.append(delay)
        try:
            result = backup.snapshot(self.config)
        finally:
            backup.git = real
            backup.time.sleep = __import__('time').sleep
        self.assertTrue(result['ok'], result)
        self.assertEqual(calls['push'], backup.NETWORK_ATTEMPTS)
        self.assertEqual(slept, [2, 4])
        self.assertNotIn('warning', result)

    def test_failed_remote_warns_when_last_success_is_old(self):
        self.assertTrue(backup.snapshot(self.config)['ok'])
        state_path = self.config.parent / 'status.json'
        state = json.loads(state_path.read_text())
        state['lastSuccess'] = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(hours=30)).isoformat()
        state_path.write_text(json.dumps(state))
        before = self.git(['rev-parse', 'HEAD'], self.repo)
        real = backup.git
        def fail_remote(repo, args):
            if args[:1] == ['push'] or args[:1] == ['ls-remote']:
                raise backup.BackupError('git failed. Check GitHub sign-in, repository access and network availability.')
            return real(repo, args)
        backup.git = fail_remote
        backup.time.sleep = lambda delay: None
        try:
            result = backup.snapshot(self.config)
        finally:
            backup.git = real
            backup.time.sleep = __import__('time').sleep
        self.assertFalse(result['ok'])
        self.assertIn('Tried 3 times.', result['message'])
        self.assertIn('Notes have not been backed up since', result['warning'])
        self.assertEqual(before, self.git(['rev-parse', 'HEAD'], self.repo))
        saved = json.loads(state_path.read_text())
        self.assertNotIn('warning', saved)

    def test_recent_backup_has_no_warning_after_a_failed_push(self):
        self.assertTrue(backup.snapshot(self.config)['ok'])
        real = backup.git
        def fail_push(repo, args):
            if args[:1] == ['push']:
                raise backup.BackupError('git failed. Check GitHub sign-in, repository access and network availability.')
            return real(repo, args)
        backup.git = fail_push
        backup.time.sleep = lambda delay: None
        try:
            result = backup.snapshot(self.config)
        finally:
            backup.git = real
            backup.time.sleep = __import__('time').sleep
        self.assertFalse(result['ok'])
        self.assertNotIn('warning', result)

    def test_restore_blocks_traversal(self):
        output = io.BytesIO()
        with tarfile.open(fileobj=output, mode='w:gz') as tar:
            item = tarfile.TarInfo('../escape')
            item.size = 1
            tar.addfile(item, io.BytesIO(b'x'))
        cfg = json.loads(self.config.read_text())
        encrypted = backup.run([str(age_bin / 'age'), '-r', cfg['recipient']], data=output.getvalue())
        file = self.root / 'unsafe.age'
        file.write_bytes(encrypted)
        dest = self.root / 'restore'
        with self.assertRaises(backup.BackupError):
            backup.restore(file, self.identity, dest, age_bin / 'age')
        self.assertFalse(dest.exists())

if __name__ == '__main__':
    unittest.main()
