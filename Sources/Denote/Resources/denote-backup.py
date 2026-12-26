#!/usr/bin/env python3
"""Encrypt Denote snapshots locally; Git receives only encrypted archives and public recovery information."""
import argparse
import contextlib
import datetime
import fcntl
import hashlib
import io
import json
import os
import re
import signal
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path.home() / 'Library/Application Support/DenoteBackup'
PART = re.compile(r'part-[0-9a-f]{64}\.age')
INDEX = 'Denote-parts.json'
SPLIT_AT = 64 * 1024
ALLOWED = {'notes.tar.gz.age', 'README.md', 'recipient.txt'}
NETWORK_ATTEMPTS = 3
STALE_AFTER = datetime.timedelta(hours=24)

class BackupError(Exception):
    pass

def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds')

def save_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    temp = path.with_suffix('.tmp')
    fd = os.open(str(temp), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, 'w') as f:
        json.dump(value, f, indent=2)
    os.replace(str(temp), str(path))

def read_json(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}

def run(argv, cwd=None, data=None, timeout=120):
    env = dict(os.environ, GIT_TERMINAL_PROMPT='0', GCM_INTERACTIVE='never',
               GIT_SSH_COMMAND='ssh -oBatchMode=yes -oConnectTimeout=10')
    process = subprocess.Popen(argv, cwd=cwd, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.PIPE, env=env, start_new_session=True)
    try:
        output, _ = process.communicate(data, timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        raise BackupError(Path(argv[0]).name + ' timed out. The encrypted local snapshot is retained.')
    if process.returncode:
        # Commands may contain private paths or remote credential errors. Return only a bounded generic failure.
        raise BackupError(Path(argv[0]).name + ' failed. Check GitHub sign-in, repository access and network availability.')
    return output

def git(repo, args):
    return run(['/usr/bin/git', '-c', 'core.hooksPath=/dev/null', '-c', 'commit.gpgsign=false'] + args, cwd=str(repo))

def git_remote(repo, args):
    """Retry push and remote verification. A dropped connection should not end the backup on the first try."""
    delay = 2
    error = None
    for attempt in range(NETWORK_ATTEMPTS):
        try:
            return git(repo, args)
        except BackupError as e:
            error = e
            if attempt + 1 == NETWORK_ATTEMPTS:
                break
            time.sleep(delay)
            delay *= 2
    raise BackupError(f'{error} Tried {NETWORK_ATTEMPTS} times.')

def freshness_warning(last_success):
    if not last_success:
        return 'Notes have not been backed up yet.'
    try:
        when = datetime.datetime.fromisoformat(last_success)
    except ValueError:
        return 'Notes have not been backed up recently. The recorded backup time is unreadable.'
    if when.tzinfo is None:
        when = when.replace(tzinfo=datetime.timezone.utc)
    when = when.astimezone(datetime.timezone.utc)
    if datetime.datetime.now(datetime.timezone.utc) - when <= STALE_AFTER:
        return None
    return 'Notes have not been backed up since ' + when.strftime('%Y-%m-%d %H:%M UTC') + '.'

def public_state(state):
    visible = {k: v for k, v in state.items() if k != 'lastSnapshotHash'}
    warning = freshness_warning(state.get('lastSuccess'))
    if warning:
        visible['warning'] = warning
    return visible

def collect_notes(notes, app_state=None):
    notes = Path(notes)
    if not notes.is_dir() or notes.is_symlink():
        raise BackupError('The notes directory is missing or is a symbolic link.')
    files = []
    total = 0
    for p in sorted(notes.rglob('*')):
        rel = p.relative_to(notes)
        if any(part in {'.git', '.DS_Store'} for part in rel.parts):
            continue
        if p.is_symlink():
            raise BackupError('A symbolic link was found in the notes folder. Review it before backing up.')
        if p.is_file():
            data = p.read_bytes()
            total += len(data)
            if total > 256 * 1024 * 1024:
                raise BackupError('Notes exceed the 256 MiB snapshot limit. Review attachments before backing up.')
            files.append(('Denote/' + rel.as_posix(), data))
    if app_state and Path(app_state).is_file():
        files.append(('Denote-app-state/state.json', Path(app_state).read_bytes()))
    if not any(name.startswith('Denote/') for name, _ in files):
        raise BackupError('No note files found. Check the notes folder before backing up.')
    if sum(len(data) for _, data in files) > 256 * 1024 * 1024:
        raise BackupError('Snapshot exceeds the restore limit.')
    return files

def pack(files):
    output = io.BytesIO()
    with tarfile.open(fileobj=output, mode='w:gz') as tar:
        for name, data in files:
            info = tarfile.TarInfo(name)
            info.size, info.mode = len(data), 0o600
            tar.addfile(info, io.BytesIO(data))
    return output.getvalue()

def sha(data):
    return hashlib.sha256(data).hexdigest()

def encrypt(config, files):
    data = run([config['age'], '--encrypt', '-r', config['recipient']], data=pack(files))
    if not data.startswith(b'age-encryption.org/v1\n'):
        raise BackupError('Encryption failed.')
    return data

def write_cipher(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        tmp.write(data)
    os.replace(tmp.name, path)

def update_snapshot(config, repo, tracked, state):
    files = collect_notes(config['notes'], config.get('appState'))
    # Local cache contains fingerprints only. Git receives ciphertext and opaque names.
    cache = repo / '.git' / 'denote-parts.json'
    previous = read_json(cache)
    if not isinstance(previous, dict):
        previous = {}
    small, parts, keys = [], {}, []

    def fingerprint(name, data):
        return sha(json.dumps([config['recipient'], name, sha(data)]).encode())

    def valid(name):
        path = repo / name
        return (name in tracked and path.is_file() and not path.is_symlink()
                and sha(path.read_bytes()) == name[5:-4])

    for name, data in files:
        key = fingerprint(name, data)
        keys.append(key)
        if len(data) < SPLIT_AT:
            small.append((name, data))
            continue
        part = previous.get(key, '')
        if not isinstance(part, str) or not PART.fullmatch(part) or not valid(part):
            encrypted = encrypt(config, [(name, data)])
            part = 'part-' + sha(encrypted) + '.age'
            write_cipher(repo / part, encrypted)
        parts[key] = part

    manifest = sorted(parts.values())
    source_hash = sha(json.dumps([keys, manifest]).encode())
    main = 'notes.tar.gz.age'
    target = repo / main
    existing = {n for n in tracked if PART.fullmatch(n)}
    if (state.get('lastSnapshotHash') == source_hash and existing == set(manifest)
            and main in tracked and not target.is_symlink() and target.is_file()
            and sha(target.read_bytes()) == previous.get('main')):
        return

    for name in existing - set(manifest):
        path = repo / name
        if (path.exists() or path.is_symlink()) and not valid(name):
            raise BackupError('Unexpected backup part modification. Review the checkout.')
    if manifest:
        small.append((INDEX, json.dumps(manifest).encode()))
    encrypted = encrypt(config, small)
    write_cipher(target, encrypted)
    paths = [main] + sorted(existing | set(manifest))
    if not tracked:
        paths.extend(['README.md', 'recipient.txt'])
    for name in existing - set(manifest):
        path = repo / name
        if path.exists():
            path.unlink()
    git(repo, ['add', '-A', '--'] + paths)
    staged = set(git(repo, ['diff', '--cached', '--name-only', '-z']).decode().split('\0')) - {''}
    if not staged.issubset(paths):
        raise BackupError('Unexpected staged files were found. Upload was blocked.')
    if staged:
        git(repo, ['commit', '-m', 'Encrypted Denote snapshot'])
    save_json(cache, dict(parts, main=sha(encrypted)))
    state['lastSnapshotHash'] = source_hash
    state['snapshotFiles'] = len(files)

def restore(archive, identity, destination, age):
    destination = Path(destination)
    if destination.exists():
        raise BackupError('Choose a new destination folder. Restore never overwrites existing files.')
    files = {}
    total = 0
    parts = []
    def unpack(data, is_main):
        nonlocal total
        plain = run([str(age), '--decrypt', '-i', str(identity)], data=data)
        with tarfile.open(fileobj=io.BytesIO(plain), mode='r:gz') as tar:
            for m in tar:
                if not m.isfile():
                    raise BackupError('Archive contains unsupported entries.')
                if m.name == INDEX and is_main and not parts and m.size <= 1024 * 1024:
                    refs = json.load(tar.extractfile(m))
                    if not isinstance(refs, list) or not refs or not all(
                            isinstance(n, str) and PART.fullmatch(n) for n in refs):
                        raise BackupError('Invalid backup part list.')
                    parts.extend(refs)
                    continue
                p = Path(m.name)
                if (p.is_absolute() or '..' in p.parts or len(p.parts) < 2
                        or p.parts[0] not in {'Denote', 'Denote-app-state'} or p in files):
                    raise BackupError('Archive contains an unsafe or duplicate path.')
                total += m.size
                if total > 256 * 1024 * 1024:
                    raise BackupError('Archive exceeds the restore size limit.')
                files[p] = tar.extractfile(m).read()

    unpack(Path(archive).read_bytes(), True)
    for name in parts:
        path = Path(archive).parent / name
        if path.is_symlink() or not path.is_file():
            raise BackupError('Missing encrypted part. Restore from a complete checkout of one commit.')
        data = path.read_bytes()
        if sha(data) != name[5:-4]:
            raise BackupError('Encrypted part does not match the snapshot.')
        unpack(data, False)
    destination.mkdir(parents=True, mode=0o700, exist_ok=False)
    for p, data in files.items():
        target = destination / p
        target.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        with target.open('xb') as f:
            f.write(data)
        target.chmod(0o600)
    return {'ok': True, 'message': 'Restored into a separate folder. Originals were left unchanged.', 'files': len(files)}

def snapshot(config_path):
    config_path = Path(config_path)
    config = read_json(config_path)
    state_path = config_path.parent / 'status.json'
    state = read_json(state_path)
    if not config.get('enabled'):
        state.pop('lastSnapshotHash', None)
        visible = {k: v for k, v in state.items() if k not in {'lastSnapshotHash', 'warning'}}
        return {**visible, 'ok': True, 'message': 'Encrypted backup is paused.'}
    state['lastAttempt'] = now()
    state['ok'] = False
    try:
        repo = Path(config['repository'])
        if not (repo / '.git').is_dir():
            raise BackupError('The encrypted backup repository is not configured.')
        expected = config['repositoryURL'].rstrip('/') + '.git'
        remote = git(repo, ['remote', 'get-url', '--push', 'origin']).decode().strip().rstrip('/')
        if remote not in {expected, expected[:-4]}:
            raise BackupError('The backup remote differs from the configured repository. Review it before uploading.')
        tracked = set(git(repo, ['ls-files', '-z']).decode().split('\0')) - {''}
        if any(n not in ALLOWED and not PART.fullmatch(n) for n in tracked):
            raise BackupError('Unexpected files are tracked in the backup repository. Upload was blocked.')
        if git(repo, ['diff', '--cached', '--name-only']):
            raise BackupError('Review staged changes in the backup repository before retrying.')
        update_snapshot(config, repo, tracked, state)
        save_json(state_path, state)
        git_remote(repo, ['push', 'origin', 'HEAD:refs/heads/main'])
        # Check the actual remote branch, rather than assuming a successful local commit is a backup.
        local = git(repo, ['rev-parse', 'HEAD']).decode().strip()
        remote_tip = git_remote(repo, ['ls-remote', '--heads', 'origin', 'refs/heads/main']).decode().split()
        if not remote_tip or remote_tip[0] != local:
            raise BackupError('The remote branch could not be verified. Local encrypted snapshot is retained.')
        state.update(ok=True, lastSuccess=now(), message='Encrypted notes are backed up to your private GitHub repository.', commit=local)
        state.pop('warning', None)
        save_json(state_path, state)
        return public_state(state)
    except Exception as e:
        message = str(e) if isinstance(e, BackupError) else 'Backup failed. The existing remote backup and local notes were left unchanged.'
        state.update(ok=False, message=message)
        state.pop('warning', None)
        save_json(state_path, state)
        return public_state(state)

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('action', choices=['snapshot', 'status', 'restore'])
    parser.add_argument('--config', default=str(ROOT / 'config.json'))
    parser.add_argument('--archive')
    parser.add_argument('--identity')
    parser.add_argument('--destination')
    parser.add_argument('--age', default=str(ROOT / 'bin/age'))
    args = parser.parse_args()
    if args.action == 'status':
        state = read_json(Path(args.config).parent / 'status.json')
        state.pop('lastSnapshotHash', None)
        state.pop('warning', None)
        result = state or {'ok': False, 'message': 'No encrypted backup has completed yet.'}
        if not read_json(args.config).get('enabled'):
            result.update(ok=True, message='Encrypted backup is paused.')
        else:
            result = public_state(result)
    elif args.action == 'restore':
        if not all([args.archive, args.identity, args.destination]):
            parser.error('restore requires --archive, --identity and --destination')
        result = restore(args.archive, args.identity, args.destination, args.age)
    else:
        root = Path(args.config).parent
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        with (root / 'backup.lock').open('a') as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                print(json.dumps({'ok': False, 'message': 'A backup is already running.'}))
                return 1
            result = snapshot(args.config)
    print(json.dumps(result))
    return 0 if result.get('ok') else 1

if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception:
        print(json.dumps({'ok': False, 'message': 'Backup operation failed; no existing notes were overwritten.'}))
        sys.exit(1)
