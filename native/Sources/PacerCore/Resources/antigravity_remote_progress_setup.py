"""Pacer's progress tool for Antigravity on an SSH host (Python 3.6+).

Antigravity's server and agy start a plugin's MCP servers on the host a task
runs on, from the host's ~/.gemini/config/plugins. The caller ships the
reporter, the plugin's rule and its manifest; this program never downloads
packages, reads credentials or touches Antigravity's permission grants.
Pacer owns the codex-pacer plugin folder it wrote, a journal of what it wrote
and the enabled flag the reporter reads, kept apart from the files Pacer uses
for Antigravity on the same computer. A codex-pacer plugin Pacer did not
write, or one of its files someone edited, is left alone and reported as a
conflict. A plugin the user turned off in Antigravity stays installed:
Antigravity starts no server for it, and turning it back on works at once.
Unchanged content is never rewritten. The single stdout response holds only
booleans, a connection word or an allowlisted error code.
"""
import base64
import hashlib
import json
import os
import pathlib
import stat
import sys
import uuid

LIMIT = 2 * 1024 * 1024
FOLDER = 'codex-pacer'
SERVER = 'pacer_progress'
ON = b'on\n'
JOURNAL_VERSION = 1


class Failure(Exception):
    pass


def safe(path, directory=False):
    if not path.is_absolute() or any(ord(char) < 32 or ord(char) == 127 for char in str(path)):
        raise Failure('unsafePath')
    # Ancestor links would let otherwise safe final files escape their folder.
    for parent in (path,) + tuple(path.parents):
        try:
            attrs = os.lstat(str(parent))
        except FileNotFoundError:
            continue
        if stat.S_ISLNK(attrs.st_mode):
            raise Failure('unsafePath')
        if parent == path:
            expected = stat.S_ISDIR(attrs.st_mode) if directory else stat.S_ISREG(attrs.st_mode)
            if attrs.st_uid != os.getuid() or not expected or (not directory and attrs.st_nlink != 1):
                raise Failure('unsafePath')
        elif not stat.S_ISDIR(attrs.st_mode):
            raise Failure('unsafePath')


def read_bytes(path):
    safe(path)
    try:
        fd = os.open(str(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC)
    except FileNotFoundError:
        return None
    with os.fdopen(fd, 'rb') as handle:
        attrs = os.fstat(handle.fileno())
        if attrs.st_uid != os.getuid() or not stat.S_ISREG(attrs.st_mode):
            raise Failure('unsafePath')
        raw = handle.read(LIMIT + 1)
    if len(raw) > LIMIT:
        raise Failure('invalidSettings')
    return raw


def atomic_bytes(path, raw):
    safe(path)
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    fd = os.open(str(temporary), os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(raw)
            handle.flush()
            os.fsync(handle.fileno())
        safe(path)
        os.replace(str(temporary), str(path))
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def remove(path):
    safe(path)
    try:
        path.unlink()
    except FileNotFoundError:
        pass


def folder(path):
    if not os.path.lexists(str(path)):
        os.mkdir(str(path), 0o700)
    safe(path, directory=True)


def remove_folder(path):
    """Only an empty folder goes; anything else in it is someone else's."""
    if os.path.lexists(str(path)):
        safe(path, directory=True)
        try:
            os.rmdir(str(path))
        except OSError:
            raise Failure('conflict')


def names(path):
    if not os.path.lexists(str(path)):
        return set()
    safe(path, directory=True)
    return set(os.listdir(str(path)))


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def connection(home):
    """The plugin switch and the effective grant, from Antigravity's own settings."""
    raw = read_bytes(home / 'config.json')
    if raw is None:
        return None
    try:
        settings = json.loads(raw.decode('utf-8'))
    except (ValueError, UnicodeError):
        raise Failure('invalidSettings')
    if not isinstance(settings, dict):
        raise Failure('invalidSettings')
    plugins = settings.get('plugins')
    entry = plugins.get(FOLDER) if isinstance(plugins, dict) else None
    if isinstance(entry, dict) and 'enabled' in entry:
        if not isinstance(entry['enabled'], bool):
            raise Failure('invalidSettings')
        if not entry['enabled']:
            return 'disabled'
    user = settings.get('userSettings')
    grants = user.get('globalPermissionGrants') if isinstance(user, dict) else None
    if not isinstance(grants, dict):
        return None
    server = FOLDER + '_' + SERVER
    accepted = {'mcp(%s/report_progress)' % server, 'mcp(%s/*)' % server, 'mcp(*)'}

    def matches(values):
        return isinstance(values, list) and any(isinstance(value, str) and value in accepted for value in values)
    if matches(grants.get('deny')):
        return 'needsTrust'
    return 'trusted' if matches(grants.get('allow')) else None


def configuration(python, reporter, flag):
    value = {'mcpServers': {SERVER: {'command': python, 'args': ['-I', '-S', str(reporter), '--pacer-progress-flag', str(flag)]}}}
    return (json.dumps(value, sort_keys=True, separators=(',', ':')) + '\n').encode('utf-8')


def install(payload):
    enabled = payload.get('enabled')
    if not isinstance(enabled, bool):
        raise Failure('invalidPayload')
    shipped = {}
    if enabled:
        for key in ('reporter', 'rule', 'manifest'):
            value = payload.get(key)
            if not isinstance(value, str) or not value or len(value) > LIMIT:
                raise Failure('invalidPayload')
            try:
                shipped[key] = base64.b64decode(value, validate=True)
                shipped[key].decode('utf-8')
            except (ValueError, UnicodeError):
                raise Failure('invalidPayload')
    user = os.path.expanduser('~')
    if not os.path.isabs(user):
        raise Failure('unsafePath')
    # Links above the home folder, such as /home on another disk, are the system's.
    home = pathlib.Path(os.path.realpath(user)) / '.gemini' / 'config'
    # A host without Antigravity's settings folder is skipped rather than given one.
    if not os.path.isdir(str(home)):
        return {'configured': False, 'conflict': False, 'connection': None}
    safe(home, directory=True)
    plugins = home / 'plugins'
    plugin = plugins / FOLDER
    rules = plugin / 'rules'
    state = home / 'pacer-progress'
    remote = state / 'remote'
    flag = remote / 'enabled'
    journal = state / 'remote-plugin.json'
    reporter = remote / 'pacer-progress.py'
    for directory in (plugins, plugin, rules, state, remote):
        if os.path.lexists(str(directory)):
            safe(directory, directory=True)
    raw = read_bytes(journal)
    record = None
    if raw is not None:
        try:
            record = json.loads(raw.decode('utf-8'))
        except (ValueError, UnicodeError):
            raise Failure('invalidSettings')
        if not isinstance(record, dict) or record.get('version') != JOURNAL_VERSION or not isinstance(record.get('files'), list) \
                or not all(isinstance(value, str) for value in record['files']):
            raise Failure('invalidSettings')
    owned = set(record['files']) if record else set()
    managed = {plugin / 'plugin.json': 'manifest', plugin / 'mcp_config.json': 'config', rules / 'AGENTS.md': 'rule'}
    # Another plugin under Pacer's name, or something added to Pacer's, belongs to someone else.
    conflict = (record is None and os.path.lexists(str(plugin))) \
        or not names(plugin) <= {'plugin.json', 'mcp_config.json', 'rules'} or not names(rules) <= {'AGENTS.md'}
    current = {path: read_bytes(path) for path in managed}
    if record is not None:
        conflict = conflict or any(value is not None and digest(value) not in owned for value in current.values())

    if not enabled:
        # Reporting stops at once; then only Pacer's own files go.
        if read_bytes(flag) == ON and record is not None:
            remove(flag)
        if record is None:
            return {'configured': False, 'conflict': False, 'connection': None}
        for path, value in current.items():
            if value is not None and digest(value) in owned:
                remove(path)
        if read_bytes(reporter) is not None:
            remove(reporter)
        try:
            for directory in (rules, plugin, remote):
                remove_folder(directory)
        except Failure:
            conflict = True
        if not conflict:
            remove(journal)
            # Pacer's own folder goes too, unless Pacer on this computer keeps its files there.
            try:
                remove_folder(state)
            except Failure:
                pass
        return {'configured': False, 'conflict': conflict, 'connection': None}

    if conflict:
        # Pacer's reporter stops offering its tool from a plugin that is no longer Pacer's.
        if read_bytes(flag) == ON and record is not None:
            remove(flag)
        return {'configured': False, 'conflict': True, 'connection': None}
    state_of_plugin = connection(home)
    python = sys.executable if sys.executable and os.path.isabs(sys.executable) else 'python3'
    wanted = {plugin / 'plugin.json': shipped['manifest'], plugin / 'mcp_config.json': configuration(python, reporter, flag),
              rules / 'AGENTS.md': shipped['rule']}
    for directory in (plugins, state, remote):
        folder(directory)
    # The journal names every file before it is written, so an interrupted run can be undone.
    files = sorted(owned | {digest(value) for value in wanted.values()})
    entry = (json.dumps({'version': JOURNAL_VERSION, 'files': files}, sort_keys=True) + '\n').encode('utf-8')
    if raw != entry:
        atomic_bytes(journal, entry)
    if read_bytes(reporter) != shipped['reporter']:
        atomic_bytes(reporter, shipped['reporter'])
    for directory in (plugin, rules):
        folder(directory)
    for path, value in wanted.items():
        if read_bytes(path) != value:
            atomic_bytes(path, value)
    # The journal keeps only what is there now.
    final = (json.dumps({'version': JOURNAL_VERSION, 'files': sorted(digest(value) for value in wanted.values())}, sort_keys=True) + '\n').encode('utf-8')
    if final != entry:
        atomic_bytes(journal, final)
    # The flag goes last, so the reporter offers its tool only once registered.
    if read_bytes(flag) != ON:
        atomic_bytes(flag, ON)
    return {'configured': True, 'conflict': False, 'connection': state_of_plugin}


def invalid_constant(value):
    raise ValueError('constant')


def main():
    if sys.version_info < (3, 6):
        raise Failure('unsupportedPython')
    if len(sys.argv) != 2 or len(sys.argv[1]) > 3 * LIMIT:
        raise Failure('invalidPayload')
    try:
        raw = base64.b64decode(sys.argv[1], validate=True)
        payload = json.loads(raw.decode('utf-8'), parse_constant=invalid_constant)
    except (ValueError, UnicodeError):
        raise Failure('invalidPayload')
    if len(raw) > LIMIT or not isinstance(payload, dict):
        raise Failure('invalidPayload')
    return install(payload)


if __name__ == '__main__':
    try:
        result = main()
    except Failure as failure:
        result = {'error': str(failure)}
    except Exception:
        result = {'error': 'setupFailed'}
    sys.stdout.write(json.dumps(result, separators=(',', ':')) + '\n')
    sys.stdout.flush()
    sys.exit(1 if 'error' in result else 0)
