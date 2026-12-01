"""Deliver a Stop request to one running Codex for Claude runner over SSH."""
import base64
import contextlib
import itertools
import json
import pathlib
import secrets
import stat
import sys


@contextlib.contextmanager
def directory(name, parent=None, ancestor=False):
    fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        owner = os.fstat(fd).st_uid
        if owner != os.getuid() and not (ancestor and owner == 0):
            raise ValueError('owner')
        yield fd
    finally:
        os.close(fd)


def read_owned(folder, name, limit):
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    with os.fdopen(os.open(name, flags, dir_fd=folder), 'rb') as file:
        info = os.fstat(file.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_size >= limit:
            raise ValueError('file')
        data = file.read(limit)
        if len(data) >= limit:
            raise ValueError('size')
        return data


def running(folder, session, mode):
    meta = json.loads(read_owned(folder, 'meta.json', 1 << 20))
    if not isinstance(meta, dict) or meta.get('status') != 'running' or meta.get('session') != session:
        return False
    runner = meta.get('runner')
    return (mode == meta.get('mode') and bool(run_time(meta.get('created'))) and
            not runner_exited(runner.get('pid') if isinstance(runner, dict) else None))


def mark(folder, session, mode):
    if not running(folder, session, mode): return False
    try:
        return read_owned(folder, 'stop', 6) == b'pacer'
    except FileNotFoundError:
        pass
    # Publish complete bytes without replacing a marker from another caller.
    temp = '.stop-' + secrets.token_hex(12)
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=folder)
    try:
        with os.fdopen(fd, 'wb') as file:
            file.write(b'pacer')
        if not running(folder, session, mode): return False
        try:
            os.link(temp, 'stop', src_dir_fd=folder, dst_dir_fd=folder, follow_symlinks=False)
        except FileExistsError:
            return read_owned(folder, 'stop', 6) == b'pacer'
        return True
    finally:
        os.unlink(temp, dir_fd=folder)


def deliver(session, identifier):
    if not SESSION_NAME.fullmatch(session) or not re.fullmatch(r'[0-9a-f]{64}', identifier):
        return False
    # SSH Claude setup and activity both bind ~/.claude for the connected user.
    home = pathlib.Path.home()
    if home.anchor != '/' or '..' in home.parts: return False
    with contextlib.ExitStack() as stack:
        folder = stack.enter_context(directory('/', ancestor=True))
        for index, part in enumerate(home.parts[1:], start=1):
            folder = stack.enter_context(directory(part, folder, ancestor=index < len(home.parts)-1))
        for part in ('.claude', 'pacer', 'codex', 'runs', session):
            folder = stack.enter_context(directory(part, folder))
        scan = folder
        if os.scandir not in os.supports_fd:
            # Python 3.6 scans by path. Keep it anchored to the open directory.
            cwd = os.open('.', os.O_RDONLY | os.O_DIRECTORY)
            stack.callback(os.close, cwd)
            os.fchdir(folder)
            stack.callback(os.fchdir, cwd)
            scan = '.'
        with os.scandir(scan) as entries:
            for entry in itertools.islice(entries, 256):
                match = RUN_NAME.fullmatch(entry.name)
                if match and run_identifier(session, entry.name) == identifier:
                    with directory(entry.name, folder) as run:
                        return mark(run, session, match.group(1))
    return False


if __name__ == '__main__':
    try:
        session, identifier = json.loads(base64.b64decode(sys.argv[1], validate=True))
        delivered = deliver(session, identifier)
    except (OSError, ValueError, TypeError, IndexError, RecursionError, RuntimeError):
        delivered = False
    print(json.dumps({'delivered': delivered}))
