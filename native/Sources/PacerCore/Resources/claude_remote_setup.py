"""Private Claude monitoring installation (Python 3.6+).

The caller ships the Pacer emitter; this program never downloads packages or
reads credentials. Its single stdout response contains only setup booleans or
an allowlisted error code. Automatic runs require an existing Claude home and
write nothing when the installation is already current.
"""
import base64
import contextlib
import itertools
import json
import os
import pathlib
import re
import shlex
import shutil
import stat
import subprocess
import sys
import time
import uuid

LIMIT = 2 * 1024 * 1024
SNAPSHOT_LIMIT = 256 * 1024
EVENTS = ('SessionStart', 'UserPromptSubmit', 'PreCompact', 'PostCompact', 'PreToolUse', 'PostToolUse',
          'PostToolUseFailure', 'PermissionRequest', 'PermissionDenied', 'Stop',
          'StopFailure', 'SessionEnd', 'Notification', 'SubagentStart',
          'SubagentStop', 'Elicitation', 'ElicitationResult')
# Claude holds each displayed batch until its hooks return; numeric telemetry
# already reports TTFT, so this observer runs only without it, in background.
DISPLAY_EVENT = 'MessageDisplay'
# Pacer's trace keys, as ClaudeTelemetryRules defines them: required values,
# and an interval added only when absent.
REQUIRED = {
    'CLAUDE_CODE_ENABLE_TELEMETRY': '1',
    'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA': '1',
    'OTEL_TRACES_EXPORTER': 'otlp',
    'OTEL_EXPORTER_OTLP_TRACES_PROTOCOL': 'http/json',
    'OTEL_EXPORTER_OTLP_TRACES_ENDPOINT': 'http://127.0.0.1:4319/v1/traces'
}
OPTIONAL = {'OTEL_TRACES_EXPORT_INTERVAL': '1000'}
ENVIRONMENT = dict(REQUIRED, **OPTIONAL)
FLAGS = ('CLAUDE_CODE_ENABLE_TELEMETRY', 'CLAUDE_CODE_ENHANCED_TELEMETRY_BETA')
OTLP = 'OTEL_EXPORTER_OTLP_'
CREDENTIALS = ('HEADERS', 'CLIENT_KEY', 'CLIENT_CERTIFICATE')
ENABLE = 'CLAUDE_CODE_ENABLE_TELEMETRY'
ENDPOINT = OTLP + 'TRACES_ENDPOINT'
OTHER_EXPORTERS = ('OTEL_METRICS_EXPORTER', 'OTEL_LOGS_EXPORTER')
# Where Claude Code reads settings an organization manages on this host.
MANAGED_FOLDERS = {'darwin': ('/Library/Application Support/ClaudeCode',)}
MANAGED_PLIST = 'com.anthropic.claudecode.plist'
# The progress ring, as ClaudeHookInstaller manages it locally: a switch file,
# Pacer's Claude Code plugin in a local marketplace and the entries that list,
# enable and pre-approve its one tool. Turning it off removes exactly those.
PROGRESS_TOOL = 'mcp__plugin_pacer_pacer__report_progress'
PLUGIN_KEY = 'pacer@pacer'
PLUGIN_DESCRIPTION = "Codex Pacer's progress ring and Codex for Claude."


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
            if attrs.st_uid != os.getuid() or not expected:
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


def object_bytes(raw):
    if raw is None:
        return {}
    try:
        value = json.loads(raw.decode('utf-8'), parse_constant=invalid_constant, object_pairs_hook=unique_object)
    except (ValueError, UnicodeError):
        raise Failure('invalidSettings')
    if not isinstance(value, dict):
        raise Failure('invalidSettings')
    return value


def invalid_constant(value):
    raise ValueError('constant')


def unique_object(pairs):
    value = {}
    for key, item in pairs:
        if key in value:
            raise ValueError('duplicate')
        value[key] = item
    return value


def atomic_bytes(path, raw, permissions=0o600):
    safe(path)
    temporary = path.with_name(path.name + '.' + uuid.uuid4().hex + '.tmp')
    fd = os.open(str(temporary), os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        with os.fdopen(fd, 'wb') as handle:
            handle.write(raw)
            handle.flush()
            os.fchmod(handle.fileno(), permissions)
            os.fsync(handle.fileno())
        safe(path)
        os.replace(str(temporary), str(path))
    finally:
        try:
            temporary.unlink()
        except FileNotFoundError:
            pass


def encoded(value):
    return (json.dumps(value, ensure_ascii=True, sort_keys=True, indent=2) + '\n').encode('utf-8')


def quote(value):
    return "'" + value.replace("'", "'\\''") + "'"


def matches(key, value):
    # Switches are truthy words and the exporter is a comma-separated list.
    if not isinstance(value, str):
        return False
    if key in FLAGS:
        return value.strip().lower() in ('1', 'true', 'yes', 'on')
    if key == 'OTEL_TRACES_EXPORTER':
        return [part.strip() for part in value.split(',') if part.strip()] == ['otlp']
    return value.strip() == ENVIRONMENT.get(key)


def configured(env):
    return all(key in env and matches(key, env[key]) for key in REQUIRED)


def read_managed(path, managed):
    # Managed files are read-only input; unreadable or malformed ones are skipped.
    try:
        if os.path.getsize(path) > LIMIT:
            return
        with open(path, 'rb') as handle:
            raw = handle.read(LIMIT + 1)
        if path.endswith('.plist'):
            import plistlib
            value = plistlib.loads(raw)
        else:
            value = json.loads(raw.decode('utf-8'))
    except Exception:
        return
    merge_managed(value, managed)


def merge_managed(value, managed):
    if not isinstance(value, dict):
        return
    for document in (value, value.get('settings')):
        if not isinstance(document, dict):
            continue
        env = document.get('env')
        if isinstance(env, dict):
            for key, item in list(env.items())[:512]:
                if isinstance(key, str) and isinstance(item, (str, int, float)) and not isinstance(item, bool):
                    managed['env'][key] = str(item)
        helper = document.get('otelHeadersHelper')
        if isinstance(helper, str) and helper.strip():
            managed['helper'] = True


OTLP_FAMILY = ('OTEL_LOG_RAW_API_BODIES', 'OTEL_LOG_USER_PROMPTS', 'OTEL_LOG_ASSISTANT_RESPONSES', 'OTEL_LOG_TOOL_CONTENT',
               'OTEL_LOG_TOOL_DETAILS', 'OTEL_LOG_MANAGED_SETTINGS', 'OTEL_LOGS_EXPORTER', 'ENABLE_BETA_TRACING_DETAILED',
               'BETA_TRACING_ENDPOINT', 'ANT_OTEL_LOGS_EXPORTER')


def otlp_family(key):
    key = key.upper()
    return key.startswith(OTLP) or key.startswith('ANT_' + OTLP) or key in OTLP_FAMILY


def fill_managed(managed, lower):
    # A lower-priority source supplies only variables no higher one set, and
    # no OTLP family key once a higher source set one or a headers helper.
    claimed = managed['helper'] or any(otlp_family(key) and value.strip() for key, value in managed['env'].items())
    for key, value in lower['env'].items():
        if key in managed['env'] or (otlp_family(key) and (claimed or not value.strip())):
            continue
        managed['env'][key] = value
    managed['helper'] = managed['helper'] or lower['helper']


def managed_telemetry(home):
    # Claude Code takes each env variable from the highest-priority managed
    # source that sets it: server-managed settings, then MDM policy, then the
    # managed files (drop-ins after managed-settings.json, later names winning).
    managed = {'env': {}, 'helper': False}
    server = {'env': {}, 'helper': False}
    try:
        merge_managed(object_bytes(read_bytes(home / 'remote-settings.json')), server)
    except Failure:
        pass
    fill_managed(managed, server)
    if sys.platform == 'darwin':
        folders = MANAGED_FOLDERS['darwin']
        user = os.environ.get('USER') or ''
        plists = ['/Library/Managed Preferences/' + MANAGED_PLIST]
        if user and '/' not in user:
            plists.insert(0, '/Library/Managed Preferences/' + user + '/' + MANAGED_PLIST)
        for path in plists:
            source = {'env': {}, 'helper': False}
            read_managed(path, source)
            fill_managed(managed, source)
    else:
        folders = ('/etc/claude-code',)
        try:
            with open('/proc/version') as handle:
                if 'microsoft' in handle.read(512).lower():
                    folders += ('/mnt/c/Program Files/ClaudeCode',)
        except OSError:
            pass
    for folder in folders:
        source = {'env': {}, 'helper': False}
        read_managed(os.path.join(folder, 'managed-settings.json'), source)
        try:
            names = sorted(name for name in os.listdir(os.path.join(folder, 'managed-settings.d'))
                           if name.endswith('.json') and not name.startswith('.'))[:64]
        except OSError:
            names = []
        for name in names:
            read_managed(os.path.join(folder, 'managed-settings.d', name), source)
        fill_managed(managed, source)
    return managed


def exports_other_signals(env):
    # A metrics or logs exporter that the telemetry switch would also start.
    for key in OTHER_EXPORTERS:
        names = [name.strip().lower() for name in str(env.get(key) or '').split(',')]
        if any(name and name != 'none' for name in names):
            return True
    return False


def managed_claims(managed):
    if managed['helper']:
        return True
    for raw, value in managed['env'].items():
        key = raw.upper()
        if key in REQUIRED:
            if not matches(key, value):
                return True
            continue
        if not key.startswith(OTLP) or not value.strip():
            continue
        rest = key[len(OTLP):]
        if rest in ('ENDPOINT', 'PROTOCOL') + CREDENTIALS:
            return True
        if rest.startswith('TRACES_') and rest[len('TRACES_'):] in CREDENTIALS:
            return True
    return False


def user_claims(env, helper, owned):
    if helper:
        return True
    if any((env.get(key) or '').strip() for key in (OTLP + 'HEADERS', OTLP + 'TRACES_HEADERS')):
        return True
    if any(key in env and not matches(key, env[key]) for key in REQUIRED):
        return True
    # An exporter Pacer did not add, without Pacer's trace endpoint, already
    # sends traces to a generic or default endpoint.
    exporter = env.get('OTEL_TRACES_EXPORTER')
    return exporter is not None and owned.get('OTEL_TRACES_EXPORTER') != exporter and OTLP + 'TRACES_ENDPOINT' not in env


def telemetry_conflict(env, helper, managed, owned, process):
    if managed_claims(managed):
        return 'managed'
    if user_claims(env, helper, owned) or user_claims(process, False, {}):
        return 'existing'
    # Pacer's switch would also start metrics or logs exporters that sit
    # configured but off; whoever configured them decides.
    if all(ENABLE not in source for source in (env, managed['env'], process)):
        if exports_other_signals(managed['env']):
            return 'managed'
        if exports_other_signals(env) or exports_other_signals(process):
            return 'existing'
    return 'none'


def reconcile_environment(env, added, conflict, automatic=False):
    # Pacer's trace keys follow the conflict state. While a conflict lasts, or
    # after the user removed Pacer's endpoint, keys Pacer added that still
    # hold its values are withdrawn; edited keys stay, keys the user removed
    # stay recorded, and a user who repointed the endpoint owns the whole set.
    # The switch stays while it runs the user's metrics or logs exporters.
    # Without a conflict, missing keys are added; automatic runs skip that
    # while a key the user removed is recorded.
    # Without Pacer's endpoint, its other keys would send traces elsewhere.
    endpoint_removed = ENDPOINT in added and ENDPOINT not in env
    if conflict != 'none' or (automatic and endpoint_removed):
        if ENDPOINT not in added or env.get(ENDPOINT, added[ENDPOINT]) != added[ENDPOINT]:
            return added
        keep_switch = exports_other_signals(env)
        removed = {}
        for key, value in added.items():
            if key not in env:
                removed[key] = value
            elif env[key] == value and not (keep_switch and key == ENABLE):
                del env[key]
        return removed
    if automatic and any(key not in env and key in added for key in ENVIRONMENT):
        return added
    for key, setting in ENVIRONMENT.items():
        if key not in env:
            env[key] = setting
            added[key] = setting
    return added


def ensure_owned(groups, owned, entry):
    placed = False
    result = []
    for group in groups:
        entries = group['hooks']
        if not any(owned(item) for item in entries):
            result.append(group)
            continue
        kept = []
        for item in entries:
            if not owned(item):
                kept.append(item)
            elif not placed:
                kept.append(dict(entry))
                placed = True
        if kept:
            group = dict(group)
            group['hooks'] = kept
            result.append(group)
    if not placed:
        result.append({'hooks': [dict(entry)]})
    return result


def removing_owned(groups, owned):
    result = []
    for group in groups:
        kept = [item for item in group['hooks'] if not owned(item)]
        if kept:
            group = dict(group)
            group['hooks'] = kept
            result.append(group)
    return result


def set_plugin(value, manifest, wanted, root, progress_tool):
    # Leaves settings whose shapes Pacer does not expect untouched, as locally.
    markets = value.get('extraKnownMarketplaces', {})
    enabled = value.get('enabledPlugins', {})
    permissions = value.get('permissions', {})
    if not isinstance(markets, dict) or not isinstance(enabled, dict) or not isinstance(permissions, dict):
        if wanted:
            raise Failure('invalidSettings')
        return
    allow = permissions.get('allow', [])
    if not isinstance(allow, list) or any(not isinstance(item, str) for item in allow):
        if wanted:
            raise Failure('invalidSettings')
        return
    source = {'source': {'source': 'directory', 'path': str(root)}}
    ours = markets.get('pacer') == source
    owned = manifest.get('progressPlugin')
    owned = dict(owned) if isinstance(owned, dict) else {}
    if wanted:
        if ('pacer' in markets and not ours) or (PLUGIN_KEY in enabled and type(enabled[PLUGIN_KEY]) is not bool):
            raise Failure('invalidSettings')
        if 'pacer' not in markets and 'marketplaceAdded' not in owned:
            markets['pacer'] = source
            owned['marketplaceAdded'] = True
        if enabled.get(PLUGIN_KEY) is not True and 'enabledPrevious' not in owned:
            owned['enabledPrevious'] = enabled.get(PLUGIN_KEY)
            enabled[PLUGIN_KEY] = True
        if progress_tool and PROGRESS_TOOL not in allow and 'permissionAdded' not in owned:
            allow = allow + [PROGRESS_TOOL]
            owned['permissionAdded'] = True
        elif not progress_tool and owned.pop('permissionAdded', False) and PROGRESS_TOOL in allow:
            allow = list(allow)
            allow.remove(PROGRESS_TOOL)
        if owned:
            manifest['progressPlugin'] = owned
        else:
            manifest.pop('progressPlugin', None)
    else:
        if not owned:
            return
        if 'pacer' not in markets or ours:
            if ours and owned.get('marketplaceAdded') is True:
                markets.pop('pacer', None)
            if 'enabledPrevious' in owned and enabled.get(PLUGIN_KEY) is True:
                if owned['enabledPrevious'] is None:
                    enabled.pop(PLUGIN_KEY, None)
                else:
                    enabled[PLUGIN_KEY] = owned['enabledPrevious']
            if owned.get('permissionAdded') is True and PROGRESS_TOOL in allow:
                allow = list(allow)
                allow.remove(PROGRESS_TOOL)
        manifest.pop('progressPlugin', None)
    for key, item in (('extraKnownMarketplaces', markets), ('enabledPlugins', enabled)):
        if item:
            value[key] = item
        else:
            value.pop(key, None)
    if allow:
        permissions['allow'] = allow
    else:
        permissions.pop('allow', None)
    if permissions:
        value['permissions'] = permissions
    else:
        value.pop('permissions', None)


def plugin_files(home, root, server_bytes):
    plugin = root / 'pacer'
    script = plugin / 'progress_mcp.py'
    catalog = {'name': 'pacer', 'owner': {'name': 'Codex Pacer'},
               'plugins': [{'name': 'pacer', 'source': './pacer', 'description': PLUGIN_DESCRIPTION}]}
    manifest = {'name': 'pacer', 'version': '1.0.0', 'description': PLUGIN_DESCRIPTION}
    if server_bytes:
        manifest['mcpServers'] = {'pacer': {'command': 'python3', 'args': ['-S', str(script), '--home', str(home)]}}
    files = [(root / '.claude-plugin' / 'marketplace.json', encoded(catalog)),
             (plugin / '.claude-plugin' / 'plugin.json', encoded(manifest))]
    return files + ([(script, server_bytes)] if server_bytes else [])


def ensure_folder(path):
    safe(path, directory=True)
    path.mkdir(mode=0o700, exist_ok=True)
    safe(path, directory=True)


def write_changed(path, raw):
    if read_bytes(path) != raw:
        atomic_bytes(path, raw)


def remove_file(path):
    safe(path)
    try:
        path.unlink()
    except FileNotFoundError:
        pass


def valid_installation_id(value):
    return isinstance(value, str) and re.fullmatch(r'[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}', value) is not None


def delegation_owners(manifest, installation):
    if 'sshDelegationOwners' not in manifest:
        # An SSH setup can claim or disable an unassigned legacy pairing.
        legacy = manifest.get('sshDelegationOwned', bool(manifest.get('delegationCodexHome')))
        return {installation} if legacy is True else set()
    owners = manifest['sshDelegationOwners']
    if not isinstance(owners, list) or not all(valid_installation_id(item) for item in owners):
        raise Failure('invalidSettings')
    return set(owners)


def record_owners(manifest, owners):
    manifest['sshDelegationOwners'] = sorted(owners)
    manifest.pop('sshDelegationOwned', None)


def release_delegation(directory, manifest, owners, installation):
    if installation not in owners:
        return
    owners.remove(installation)
    record_owners(manifest, owners)
    if not owners:
        remove_file(directory / 'codex/config.json')
        remove_file(directory / 'plugin/pacer/skills/codex/SKILL.md')
        remove_file(directory / 'codex/quota.json')


def snapshot_path(home):
    """Literal PATH directories from the newest snapshot of this Claude home."""
    folder = home / 'shell-snapshots'
    if not os.path.isdir(str(folder)):
        return []
    try:
        safe(folder, directory=True)
        directory = os.open(str(folder), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            if os.fstat(directory).st_uid != os.getuid(): return []
            newest = None
            with contextlib.ExitStack() as stack:
                scan = directory
                if os.scandir not in os.supports_fd:
                    # Python 3.6 scans by path. Use the verified directory as cwd during the scan.
                    cwd = os.open('.', os.O_RDONLY | os.O_DIRECTORY)
                    stack.callback(os.close, cwd)
                    os.fchdir(directory)
                    stack.callback(os.fchdir, cwd)
                    scan = '.'
                entries = stack.enter_context(os.scandir(scan))
                for entry in entries:
                    if not (entry.name.startswith('snapshot-') and entry.name.endswith('.sh')): continue
                    try:
                        stamp = entry.stat(follow_symlinks=False).st_mtime_ns
                    except FileNotFoundError:
                        continue
                    if newest is None or (stamp, entry.name) > newest:
                        newest = (stamp, entry.name)
            if newest is None: return []
            safe(folder / newest[1])
            flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
            with os.fdopen(os.open(newest[1], flags, dir_fd=directory), 'rb') as handle:
                attrs = os.fstat(handle.fileno())
                if attrs.st_uid != os.getuid() or not stat.S_ISREG(attrs.st_mode): return []
                raw = handle.read(SNAPSHOT_LIMIT)
        finally:
            os.close(directory)
    except (Failure, OSError, AttributeError, NotImplementedError):
        # A platform without these POSIX calls has no snapshot to read.
        return []
    # A later byte might close a quote or continue the last directory name.
    if len(raw) == SNAPSHOT_LIMIT and attrs.st_size > SNAPSHOT_LIMIT:
        raw = raw.rpartition(b'\n')[0]
    for line in reversed(raw.split(b'\n')):
        match = re.fullmatch(rb'''[ \t]*export[ \t]+PATH=(?:'([^']*)'|"([^"\\]*)"|([^ '"\\\t;&|<>()]*))[ ]*''', line)
        if match:
            value = next(part for part in match.groups() if part is not None)
            if match.group(1) is None:
                # An expansion may itself contain colons. Discard it as a unit;
                # skip assignments that would need shell parsing to find its end.
                value = re.sub(rb"""\$\([^()'"`\\]*\)|\$\{[^{}'"`\\]*\}|`[^`\\]*`""", b'$', value)
                if any(op in value for op in (b'$(', b'${', b'`')): continue
            return [part for part in os.fsdecode(value).split(':') if part.startswith('/') and part.isprintable()
                    and '$' not in part and '`' not in part]
    return []


def codex_paths(shell_path, system_bins):
    override = os.environ.get('CODEX_BIN')
    if override:
        path = shutil.which(override)
        if path: yield path
    for folder in itertools.chain(shell_path, os.get_exec_path()):
        yield os.path.join(folder, 'codex')
    user_home = pathlib.Path.home()
    for part in ('.local/bin', '.npm-global/bin', '.bun/bin', '.volta/bin'):
        yield user_home / part / 'codex'
    for folder in system_bins:
        yield pathlib.Path(folder) / 'codex'
    versions = []
    try:
        with os.scandir(str(user_home / '.nvm/versions/node')) as entries:
            for entry in itertools.islice(entries, 256):
                match = re.fullmatch(r'v?(\d{1,6})\.(\d{1,6})\.(\d{1,6})', entry.name)
                if match:
                    versions.append((tuple(map(int, match.groups())), pathlib.Path(entry.path) / 'bin/codex'))
    except OSError:
        pass
    for _, path in sorted(versions, reverse=True):
        if os.path.isfile(path) and os.access(path, os.X_OK):
            yield path
            break


def codex_candidates(shell_path, system_bins=('/opt/homebrew/bin', '/usr/local/bin')):
    seen = set()
    for path in codex_paths(shell_path, system_bins):
        if not os.path.isfile(path) or not os.access(path, os.X_OK): continue
        real = os.path.realpath(path)
        if real in seen: continue
        seen.add(real)
        yield os.path.abspath(path)  # Keep the launcher's bin directory, including for npm symlinks.
        if len(seen) == 4: return


def signed_in_codex(home, codex_home):
    status = 'codexMissing'
    shell_path = snapshot_path(home)
    ssh_path = os.get_exec_path()
    # All probes share one budget well inside the app's 15-second setup deadline.
    deadline = time.monotonic() + 8
    for codex in codex_candidates(shell_path):
        remaining = deadline - time.monotonic()
        if remaining < 0.5:
            if status == 'codexMissing': status = 'probeFailed'
            break
        path = os.pathsep.join(dict.fromkeys([os.path.dirname(codex)] + shell_path + ssh_path))
        env = dict(os.environ, CODEX_HOME=str(codex_home), PATH=path)
        try:
            login = subprocess.run([codex, 'login', 'status'], env=env, timeout=min(4, remaining),
                                   stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            if login.returncode == 0:
                node = shutil.which('node', path=path)
                return 'ready', codex, os.path.dirname(node) if node else None
            if login.returncode == 1: status = 'signedOut'
        except (OSError, subprocess.TimeoutExpired):
            pass
        if status == 'codexMissing': status = 'probeFailed'
    return status, None, None


def delegation_files(request, home):
    if request is None:
        return 'off', None
    if not isinstance(request, dict) or not isinstance(request.get('settings'), dict):
        raise Failure('invalidPayload')
    settings = dict(request['settings'])
    for key in ('command', 'codex', 'codexNodeBinDirectory', 'quotaFloor'):
        settings.pop(key, None)
    hint = settings.get('codexHome') or os.environ.get('CODEX_HOME') or '~/.codex'
    if not isinstance(hint, str) or len(hint) > 4096 or any(ord(c) < 32 or ord(c) == 127 for c in hint):
        return 'probeFailed', None
    try:
        codex_home = pathlib.Path(hint).expanduser()
    except (RuntimeError, OSError):
        return 'probeFailed', None
    if not codex_home.is_absolute() or '..' in codex_home.parts:
        return 'probeFailed', None
    status, codex, node_bin = signed_in_codex(home, codex_home)
    if codex is None: return status, None
    try:
        runner = base64.b64decode(request['runner'], validate=True)
        template = base64.b64decode(request['skill'], validate=True).decode('utf-8').replace('\r\n', '\n')
    except (KeyError, ValueError, TypeError):
        raise Failure('invalidPayload')
    command = shlex.quote(sys.executable) + ' -S ' + shlex.quote(str(home / 'pacer/codex/runner.py'))
    settings.update(command=command, codex=codex, codexBinDirectory=os.path.dirname(codex), codexHome=str(codex_home))
    if node_bin and os.path.isabs(node_bin) and node_bin != settings['codexBinDirectory']:
        settings['codexNodeBinDirectory'] = node_bin
    invocation = 'disable-model-invocation: true\n' if settings.get('trigger') == 'command' else ''
    skill = template.replace('{{INVOCATION}}', invocation).replace('{{RUN}}', command).encode('utf-8')
    return 'ready', (settings, runner, skill)


def apply_plugin(home, directory, ring, server_bytes, delegation, pairing_enabled):
    flag = directory / 'progress-ring'
    root = directory / 'plugin'
    plugin = root / 'pacer'
    codex = directory / 'codex'
    skill = plugin / 'skills/codex/SKILL.md'
    if ring or pairing_enabled:
        for folder in (root, root / '.claude-plugin', plugin, plugin / '.claude-plugin'):
            ensure_folder(folder)
        for path, raw in plugin_files(home, root, server_bytes):
            write_changed(path, raw)
    if delegation:
        for folder in (codex, plugin / 'skills', skill.parent):
            ensure_folder(folder)
        write_changed(codex / 'runner.py', delegation[1])
        write_changed(skill, delegation[2])
    if ring:
        write_changed(flag, b'tool\n')
    else:
        remove_file(flag)


def install(payload):
    path = payload.get('home')
    emitter = payload.get('hook')
    require_home = payload.get('requireHome', False)
    progress_ring = payload.get('progressRing', False)
    automatic = payload.get('automatic', False) is True
    server = payload.get('progressServer')
    if not isinstance(path, str) or len(path) > 4096 or not isinstance(emitter, str) or len(emitter) > LIMIT or not isinstance(require_home, bool):
        raise Failure('invalidPayload')
    if not isinstance(progress_ring, bool) or (progress_ring and (not isinstance(server, str) or len(server) > LIMIT)):
        raise Failure('invalidPayload')
    if 'delegation' in payload and not valid_installation_id(payload.get('installationID')):
        raise Failure('invalidPayload')
    server_bytes = b''
    if progress_ring:
        try:
            server_bytes = base64.b64decode(server, validate=True)
            server_bytes.decode('utf-8')
        except (ValueError, UnicodeError):
            raise Failure('invalidPayload')
        if not server_bytes:
            raise Failure('invalidPayload')
    try:
        hook_bytes = base64.b64decode(emitter, validate=True)
        hook_bytes.decode('utf-8')
    except (ValueError, UnicodeError):
        raise Failure('invalidPayload')
    if not hook_bytes or len(hook_bytes) > LIMIT:
        raise Failure('invalidPayload')
    home = pathlib.Path(path).expanduser()
    # A host without Claude is skipped rather than given a new Claude home.
    if require_home and not home.is_dir():
        raise Failure('missingHome')
    safe(home.parent, directory=True)
    ensure_folder(home)
    # Two SSH clients can update the same owner set. Lock the directory since
    # atomic replacement gives the manifest itself a new inode on each write.
    import fcntl
    fd = os.open(str(home), os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        return install_in_home(payload, home, progress_ring, server_bytes, hook_bytes, automatic)
    finally:
        os.close(fd)


def install_in_home(payload, home, progress_ring, server_bytes, hook_bytes, automatic):
    directory = home / 'pacer'
    settings_path = home / 'settings.json'
    manifest_path = directory / 'installation.json'
    script_path = directory / 'hook.py'
    safe(directory, directory=True)
    safe(script_path)
    original_manifest = read_bytes(manifest_path)
    manifest = object_bytes(original_manifest)
    manage_delegation = 'delegation' in payload
    installation = payload.get('installationID')
    config_path = directory / 'codex/config.json'
    owners = delegation_owners(manifest, installation)
    foreign_delegation = not owners and os.path.lexists(str(config_path))
    delegation_status, delegation = ('off', None) if foreign_delegation else delegation_files(payload.get('delegation'), home)
    if manage_delegation and delegation is None:
        # A cached skill must stop admitting work even if the ring or hooks cannot be repaired.
        release_delegation(directory, manifest, owners, installation)
    original_settings = read_bytes(settings_path)
    value = object_bytes(original_settings)
    hooks = value.get('hooks', {})
    env = value.get('env', {})
    if not isinstance(hooks, dict) or not isinstance(env, dict) or any(not isinstance(k, str) or not isinstance(v, str) for k, v in env.items()):
        raise Failure('invalidSettings')
    # The adapter uses only the standard library, so -S skips site-packages
    # startup on every hook call.
    command = 'python3 -S ' + quote(str(script_path)) + ' hook ' + quote(str(home))
    legacy_command = 'python3 ' + quote(str(script_path)) + ' hook ' + quote(str(home))
    line_command = 'python3 -S ' + quote(str(script_path)) + ' statusline ' + quote(str(home))
    legacy_line_command = 'python3 ' + quote(str(script_path)) + ' statusline ' + quote(str(home))

    def owned(entry):
        return entry.get('type') == 'command' and entry.get('command') in (command, legacy_command)
    entry = {'type': 'command', 'command': command, 'timeout': 5}
    for event in EVENTS + (DISPLAY_EVENT,):
        groups = hooks.get(event, [])
        if not isinstance(groups, list) or any(not isinstance(group, dict) or not isinstance(group.get('hooks'), list) or
                any(not isinstance(item, dict) for item in group['hooks']) for group in groups):
            raise Failure('invalidSettings')
        if event != DISPLAY_EVENT:
            hooks[event] = ensure_owned(groups, owned, entry)
    added = manifest.get('addedEnvironment', {})
    if not isinstance(added, dict) or any(not isinstance(k, str) or not isinstance(v, str) for k, v in added.items()):
        raise Failure('invalidSettings')
    helper = value.get('otelHeadersHelper')
    helper = isinstance(helper, str) and bool(helper.strip())
    conflict = telemetry_conflict(env, helper, managed_telemetry(home), added, os.environ)
    before = dict(env)
    added = reconcile_environment(env, added, conflict, automatic)
    if env != before:
        if env:
            value['env'] = env
        else:
            value.pop('env', None)
    manifest['addedEnvironment'] = added
    display = hooks.get(DISPLAY_EVENT, [])
    if configured(env) and conflict == 'none':
        display = removing_owned(display, owned)
    else:
        display = ensure_owned(display, owned, dict(entry, **{'async': True}))
    if display:
        hooks[DISPLAY_EVENT] = display
    else:
        hooks.pop(DISPLAY_EVENT, None)
    value['hooks'] = hooks
    pairing_enabled = bool(owners or delegation)
    try:
        set_plugin(value, manifest, progress_ring or pairing_enabled or foreign_delegation, directory / 'plugin', progress_ring)
    except Failure:
        if payload.get('delegation') is None and not (foreign_delegation or pairing_enabled):
            raise
        # A requested skill and ring share this namespace. A collision blocks
        # both plugin features, but leaves the independent Claude hooks usable.
        if delegation is not None:
            delegation_status = 'pluginConflict'
            release_delegation(directory, manifest, owners, installation)
        progress_ring, delegation = False, None
        pairing_enabled = False
        if not (foreign_delegation or owners):
            set_plugin(value, manifest, False, directory / 'plugin', False)
    if delegation is not None:
        # The activity helper and reporter setup can use this exact home.
        owners.add(installation)
        record_owners(manifest, owners)
        manifest['delegationCodexHome'] = delegation[0]['codexHome']
    previous_line = value.get('statusLine')
    if 'statusLine' in value and (not isinstance(previous_line, dict) or previous_line.get('type') != 'command' or not isinstance(previous_line.get('command'), str)):
        raise Failure('invalidSettings')
    if previous_line is not None and previous_line.get('command') == legacy_line_command:
        value['statusLine'] = dict(previous_line, command=line_command)
    elif previous_line is None or previous_line.get('command') != line_command:
        manifest['previousStatusLine'] = previous_line
        wrapper = dict(previous_line or {})
        wrapper.update(type='command', command=line_command)
        value['statusLine'] = wrapper
    manifest['version'] = 1
    if not directory.exists():
        os.mkdir(str(directory), 0o700)
    safe(directory, directory=True)
    if read_bytes(settings_path) != original_settings or read_bytes(manifest_path) != original_manifest:
        raise Failure('changedSettings')
    # Unchanged content is never rewritten, so repeated automatic checks leave
    # the user's files, their formatting and modification times alone.
    if read_bytes(script_path) != hook_bytes:
        atomic_bytes(script_path, hook_bytes, 0o700)
    apply_plugin(home, directory, progress_ring, server_bytes, delegation, pairing_enabled)
    if read_bytes(settings_path) != original_settings or read_bytes(manifest_path) != original_manifest:
        raise Failure('changedSettings')
    manifest_changed = original_manifest is None or manifest != object_bytes(original_manifest)
    if manifest_changed:
        atomic_bytes(manifest_path, encoded(manifest))
    try:
        if read_bytes(settings_path) != original_settings:
            raise Failure('changedSettings')
        if original_settings is None or value != object_bytes(original_settings):
            atomic_bytes(settings_path, encoded(value))
    except Exception:
        if manifest_changed:
            if original_manifest is None:
                manifest_path.unlink()
            else:
                atomic_bytes(manifest_path, original_manifest)
        raise
    if delegation is not None:
        write_changed(config_path, encoded(delegation[0]))
    result = {'hooksConfigured': True,
              'telemetryConfigured': configured(env) and conflict == 'none',
              'statusLineConfigured': True, 'telemetryConflict': conflict != 'none', 'telemetryConflictReason': conflict}
    if manage_delegation:
        result['delegation'] = delegation_status
    return result


def main():
    if sys.version_info < (3, 6):
        raise Failure('unsupportedPython')
    if len(sys.argv) != 2 or len(sys.argv[1]) > 3 * LIMIT:
        raise Failure('invalidPayload')
    try:
        raw = base64.b64decode(sys.argv[1], validate=True)
        payload = json.loads(raw.decode('utf-8'), parse_constant=invalid_constant, object_pairs_hook=unique_object)
    except (ValueError, UnicodeError):
        raise Failure('invalidPayload')
    if len(raw) > LIMIT or not isinstance(payload, dict):
        raise Failure('invalidPayload')
    if payload.get('delegationOnStdin') is True:
        stream = sys.stdin.buffer
        header = stream.readline(9)
        if not header.endswith(b'\n') or not header[:-1].isdigit():
            raise Failure('invalidPayload')
        size = int(header[:-1])
        if not 0 < size <= 1024 * 1024 - len(header):
            raise Failure('invalidPayload')
        private = stream.read(size)
        if len(private) != size or stream.read(1):
            raise Failure('invalidPayload')
        try:
            envelope = json.loads(private.decode('utf-8'), parse_constant=invalid_constant, object_pairs_hook=unique_object)
        except (ValueError, UnicodeError):
            raise Failure('invalidPayload')
        if not isinstance(envelope, dict) or set(envelope) != {'installationID', 'delegation'}:
            raise Failure('invalidPayload')
        payload.update(envelope)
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
