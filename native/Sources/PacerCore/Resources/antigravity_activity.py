"""Pacer-owned, read-only Antigravity activity reader for an SSH host (Python 3.6+).

Reads what the Antigravity App's server (~/.gemini/antigravity) and the agy CLI
(~/.gemini/antigravity-cli) keep on this host, in the shapes PacerCore's own
reader returns. Emitted: conversation and step identifiers, step kinds and
statuses, times, titles, model names, token counts, the progress tool's
arguments and subagent roles. For Pacer's task records, once it asks for them:
the steps' times, tool names and token counts and the workspace folder's name.
Prompts, replies, other tools' arguments and results, question text and
permission descriptions are never decoded.
Databases open read-only and create no files. The owner's stdin EOF stops it.
"""
import base64, hashlib, json, os, re, select, sqlite3, stat, sys, time
from urllib.parse import quote, unquote, urlparse

ROOTS = (('app', '.gemini/antigravity'), ('cli', '.gemini/antigravity-cli'))
# Step statuses that end a step, as PacerCore's AntigravityStore.Owner.
SETTLED = {'app': (3, 6, 7), 'cli': (3, 4, 5, 6, 7, 12)}
UUID = re.compile(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
MAX_ROWS = 128
RECENT = 48 * 3600
EVIDENCE_ROWS = 16
METADATA_LIMIT = 256 * 1024
PAYLOAD_LIMIT = 4 << 20
RECORD_LIMIT = 32 << 20
PAYLOAD_READS = 32
HISTORY_STEPS = 512
HISTORY_WORK = 0.4
TRANSCRIPT_LIMIT = 512 * 1024
INT32 = 2 ** 31 - 1
CONFIG = {'server': '', 'tool': '', 'target': ''}


class Malformed(Exception):
    pass


class Failure(Exception):
    """missing, unavailable, incompatible or retry, as AntigravityStore.Failure."""
    def __init__(self, kind):
        Exception.__init__(self, kind)
        self.kind = kind


def uuid_(value):
    return value.lower() if isinstance(value, str) and UUID.match(value) else None


def varint(data, offset, end):
    value = shift = 0
    while shift < 70:
        if offset >= end:
            raise Malformed()
        byte = data[offset]
        offset += 1
        if shift >= 63 and byte > 1:
            raise Malformed()
        value |= (byte & 0x7f) << shift
        if not byte & 0x80:
            return value, offset
        shift += 7
    raise Malformed()


class Wire(object):
    """One level of a protobuf message: field headers only, as AntigravityWire."""
    __slots__ = ('data', 'fields', 'depth')

    def __init__(self, data, start=0, end=None, depth=0):
        if depth > 8:
            raise Malformed()
        end = len(data) if end is None else end
        fields = []
        offset = start
        while offset < end:
            key, offset = varint(data, offset, end)
            number, kind = key >> 3, key & 7
            if number <= 0 or number > 536870911 or len(fields) >= 4096:
                raise Malformed()
            if kind == 0:
                value, offset = varint(data, offset, end)
                fields.append((number, 0, value, offset, offset))
            elif kind in (1, 5):
                width = 8 if kind == 1 else 4
                if end - offset < width:
                    raise Malformed()
                fields.append((number, kind, 0, offset, offset + width))
                offset += width
            elif kind == 2:
                length, offset = varint(data, offset, end)
                if length > end - offset:
                    raise Malformed()
                fields.append((number, 2, 0, offset, offset + length))
                offset += length
            else:
                raise Malformed()
        self.data, self.fields, self.depth = data, fields, depth

    def field(self, number):
        found = None
        for field in self.fields:
            if field[0] == number:
                if found is not None:
                    raise Malformed()
                found = field
        return found

    def all(self, number, maximum):
        values = [field for field in self.fields if field[0] == number]
        if len(values) > maximum:
            raise Malformed()
        return values

    def unsigned(self, number):
        field = self.field(number)
        if field is None:
            return None
        if field[1] != 0:
            raise Malformed()
        return field[2]

    def integer(self, number):
        value = self.unsigned(number)
        if value is not None and value > INT32:
            raise Malformed()
        return value

    def message(self, number):
        field = self.field(number)
        return None if field is None else self.message_of(field)

    def message_of(self, field):
        if field[1] != 2:
            raise Malformed()
        return Wire(self.data, field[3], field[4], self.depth + 1)

    def messages(self, number, maximum):
        return [self.message_of(field) for field in self.all(number, maximum)]

    def string(self, number, limit):
        field = self.field(number)
        return None if field is None else self.string_of(field, limit)

    def string_of(self, field, limit):
        if field[1] != 2:
            raise Malformed()
        if field[4] - field[3] > limit:
            return None
        try:
            return bytes(self.data[field[3]:field[4]]).decode('utf-8')
        except UnicodeDecodeError:
            return None

    def matches(self, number, literal):
        field = self.field(number)
        if field is None or field[1] != 2:
            return False
        return bytes(self.data[field[3]:field[4]]) == literal.encode('utf-8')

    def _seconds(self, number, low, high):
        value = self.message(number)
        if value is None:
            return None
        seconds, nanos = value.unsigned(1) or 0, value.unsigned(2) or 0
        if seconds >= 2 ** 63:
            seconds -= 2 ** 64
        if not low <= seconds <= high or nanos >= 1000000000:
            return None
        return seconds + nanos / 1e9

    def timestamp(self, number):
        return self._seconds(number, 946684800, 4102444800)

    def duration(self, number):
        return self._seconds(number, 0, 86400)

    def unsigned_list(self, number, maximum):
        values = []
        for field in self.fields:
            if field[0] != number:
                continue
            if field[1] == 0:
                values.append(field[2])
            elif field[1] == 2:
                offset = field[3]
                while offset < field[4]:
                    value, offset = varint(self.data, offset, field[4])
                    values.append(value)
                    if len(values) > maximum:
                        raise Malformed()
            else:
                raise Malformed()
            if len(values) > maximum:
                raise Malformed()
        return values


def date(value):
    """SQLite text times, as AntigravityStore.date: the zero date is no date."""
    if not isinstance(value, str) or len(value) > 48 or value.startswith('0001-'):
        return None
    text = value.replace(' ', 'T').replace('Z', '+00:00')
    zone = 0.0
    match = re.search(r'([+-])(\d\d):?(\d\d)$', text)
    if match:
        zone = (int(match.group(2)) * 3600 + int(match.group(3)) * 60) * (1 if match.group(1) == '+' else -1)
        text = text[:match.start()]
    fraction = 0.0
    if '.' in text:
        text, digits = text.split('.', 1)
        if not digits.isdigit():
            return None
        fraction = float('0.' + digits)
    try:
        parts = time.strptime(text, '%Y-%m-%dT%H:%M:%S')
    except ValueError:
        return None
    import calendar
    seconds = calendar.timegm(parts) - zone + fraction
    return seconds if seconds > 0 else None


def lstat(path):
    try:
        return os.lstat(path)
    except OSError:
        return None


def stamp(info):
    return None if info is None else (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns if hasattr(info, 'st_mtime_ns') else info.st_mtime)


def snapshot(path, body, limit=0.5):
    """One consistent read-only read, as AntigravityStore.snapshot."""
    parent = lstat(os.path.dirname(path))
    before = lstat(path)
    if parent is None or not stat.S_ISDIR(parent.st_mode) or before is None or not stat.S_ISREG(before.st_mode):
        raise Failure('missing')
    wal, shm, journal = path + '-wal', path + '-shm', path + '-journal'
    wal_info, shm_info = lstat(wal), lstat(shm)
    if wal_info is None and shm_info is None:
        if lstat(journal) is not None:
            raise Failure('retry')
        result = read('file:%s?mode=ro&immutable=1' % quote(path), body, limit)
        if stamp(lstat(path)) != stamp(before) or lstat(wal) or lstat(shm) or lstat(journal):
            raise Failure('retry')
        return result
    if wal_info is not None and shm_info is not None and stat.S_ISREG(wal_info.st_mode) and stat.S_ISREG(shm_info.st_mode):
        result = read('file:%s?mode=ro&readonly_shm=1' % quote(path), body, limit)
        for name, info in ((path, before), (wal, wal_info), (shm, shm_info)):
            now = lstat(name)
            if now is None or (now.st_dev, now.st_ino) != (info.st_dev, info.st_ino):
                raise Failure('retry')
        return result
    raise Failure('retry')


def read(uri, body, limit):
    try:
        connection = sqlite3.connect(uri, uri=True, timeout=0.05, isolation_level=None, check_same_thread=False)
    except sqlite3.Error:
        raise Failure('unavailable')
    deadline = time.monotonic() + limit
    try:
        connection.set_progress_handler(lambda: 1 if time.monotonic() > deadline else 0, 1000)
        connection.execute('PRAGMA query_only=ON')
        connection.execute('BEGIN')
        return body(connection)
    except sqlite3.OperationalError as error:
        text = str(error).lower()
        raise Failure('retry' if 'locked' in text or 'busy' in text or 'interrupt' in text else 'unavailable')
    except sqlite3.DatabaseError:
        raise Failure('incompatible')
    finally:
        connection.close()


def require_tables(db, tables):
    for table in tables:
        kinds = [row[0] for row in db.execute("SELECT type FROM sqlite_master WHERE name=?", (table,))]
        if kinds != ['table']:
            raise Failure('incompatible')


def is_table(db, name):
    return [row[0] for row in db.execute("SELECT type FROM sqlite_master WHERE name=?", (name,))] == ['table']


def number(value, default=0):
    return value if isinstance(value, int) and not isinstance(value, bool) else default


def summaries(root):
    def body(db):
        require_tables(db, ['conversation_summaries'])
        columns = [row[1] for row in db.execute('PRAGMA table_info(conversation_summaries)')]
        optional = [name if name in columns else default for name, default in (('not_fully_idle', '0'), ('last_user_input_step_index', '-1'))]
        if root.owner == 'app':
            owned = "WHERE app_data_dir IS NULL OR app_data_dir IN ('', 'antigravity')" if 'app_data_dir' in columns else ''
        else:
            if 'app_data_dir' not in columns:
                raise Failure('incompatible')
            owned = "WHERE app_data_dir = 'antigravity-cli'"
        rows = []
        for value in db.execute(
                'SELECT conversation_id, substr(title,1,240), step_count, last_modified_time, status, parent_conversation_id, '
                'nesting_depth, last_user_input_time, %s FROM conversation_summaries %s '
                "ORDER BY status != 'CASCADE_RUN_STATUS_IDLE' DESC, last_modified_time DESC, conversation_id LIMIT 512"
                % (', '.join(optional), owned)):
            identifier, count, status = uuid_(value[0]), value[2], value[4]
            if identifier is None or not isinstance(status, str) or not isinstance(count, int) or not 0 <= count <= INT32:
                continue
            parent = value[5]
            if parent not in (None, '') and uuid_(parent) is None:
                continue
            title = value[1] if isinstance(value[1], str) and len(value[1].encode('utf-8')) <= 960 else None
            rows.append({'id': identifier, 'title': title, 'count': count, 'modified': date(value[3]), 'status': status,
                         'parent': uuid_(parent), 'depth': number(value[6]), 'background': bool(number(value[8])),
                         'inputTime': date(value[7]), 'inputIndex': number(value[9], -1)})
        return rows
    return snapshot(root.summaries, body)


def trajectory(root, row):
    def body(db):
        require_tables(db, ['trajectory_meta', 'steps'])
        identities = db.execute('SELECT trajectory_id, cascade_id FROM trajectory_meta LIMIT 2').fetchall()
        if len(identities) != 1 or uuid_(identities[0][1]) != row['id'] or uuid_(identities[0][0]) is None:
            raise Failure('incompatible')
        if root.owner == 'cli':
            kinds = db.execute('SELECT trajectory_type, source FROM trajectory_meta LIMIT 2').fetchall()
            if len(kinds) != 1 or tuple(kinds[0]) != (4, 17):
                raise Failure('incompatible')

        def steps(clause):
            result = []
            for index, kind, status in db.execute('SELECT idx, step_type, status FROM steps ' + clause):
                index = number(index)
                if not 0 <= index < INT32:
                    raise Failure('incompatible')
                result.append([index, number(kind), number(status)])
            return result
        anchor = steps('WHERE step_type=14 ORDER BY idx DESC LIMIT 1')
        if not anchor and row['parent']:
            anchor = steps('WHERE idx=0 AND step_type=101')
        start = anchor[0][0] if anchor else 0
        first = steps('WHERE idx>=%d AND step_type=15 ORDER BY idx LIMIT 1' % start)
        unresolved = steps('WHERE idx>=%d AND status NOT IN (%s) ORDER BY idx LIMIT 129' % (start, ','.join(map(str, SETTLED[root.owner]))))
        if len(unresolved) > 128:
            raise Failure('unavailable')
        last = steps('ORDER BY idx DESC LIMIT 1')
        if not last:
            raise Failure('unavailable')
        last = last[0][0]
        offset = max(start, last - 127, min(last - 15, unresolved[0][0] if unresolved else last))
        return {'id': uuid_(identities[0][0]), 'anchor': anchor[0] if anchor else None, 'first': first[0][0] if first else None,
                'tail': steps('WHERE idx>=%d ORDER BY idx LIMIT 128' % offset), 'open': unresolved}
    return snapshot(root.conversation(row['id']), body)


def step_metadata(wire, index, status, cascade, trajectory_id):
    """CortexStepMetadata, as AntigravityStore.cliStepMetadata."""
    owner = wire.message(20)
    if owner is None or uuid_(owner.string(4, 64)) != cascade or uuid_(owner.string(1, 64)) != trajectory_id or (owner.integer(2) or 0) != index:
        raise Malformed()
    transition = None
    changes = wire.message(26)
    if changes is not None:
        entries = changes.all(1, 1024)
        if entries:
            change = changes.message_of(entries[-1])
            if change.integer(1) == status:
                transition = change.timestamp(2)
    tool = wire.message(4)
    return {'created': wire.timestamp(1), 'viewable': wire.timestamp(6), 'finished': wire.timestamp(7),
            'completed': wire.timestamp(8), 'transition': transition, 'execution': wire.string(12, 128),
            'generator': owner.integer(3) or 0, 'tool': tool.string(2, 64) if tool is not None else None}


def step_payload(wire, kind, status):
    """Step, as AntigravityStore.cliStepPayload."""
    if wire.integer(1) != kind or (wire.integer(4) or 0) != status:
        raise Malformed()
    result = {'wait': None, 'asks': False, 'server': False, 'unidentified': False, 'args': None}
    interaction = wire.message(56)
    if interaction is not None:
        arms = set(field[0] for field in interaction.fields)
        if arms == {21}:
            result['wait'] = 'approval'
            permission = interaction.message(21)
            resource = permission.message(1) if permission is not None else None
            if resource is not None:
                result['asks'] = resource.string(1, 4) == 'mcp' and resource.matches(2, CONFIG['target'])
        elif arms == {22}:
            result['wait'] = 'input'
    generic = wire.message(140)
    if generic is not None:
        server = tool = arguments = None
        for entry in generic.messages(1, 256):
            key, value = entry.string(1, 32), entry.field(2)
            if key is None or value is None:
                continue
            if key == 'ServerName':
                server = value
            elif key == 'ToolName':
                tool = value
            elif key == 'Arguments':
                arguments = value
        result['unidentified'] = server is None
        if server is not None and generic.string_of(server, 128) == CONFIG['server']:
            result['server'] = True
            if tool is not None and generic.string_of(tool, 64) == CONFIG['tool'] and arguments is not None:
                result['args'] = generic.string_of(arguments, 128)
    else:
        mcp = wire.message(47)
        if mcp is not None:
            name = mcp.string(1, 128)
            result['unidentified'] = not name
            if name == CONFIG['server']:
                result['server'] = True
                call = mcp.message(2)
                if call is not None and call.matches(2, CONFIG['tool']):
                    result['args'] = call.string(3, 128)
    return result


def blob(db, table, column, rowid, limit):
    value = db.execute('SELECT CASE WHEN length(%s) <= %d THEN %s END FROM %s WHERE rowid=?' % (column, limit, column, table), (rowid,)).fetchone()
    return value[0] if value and isinstance(value[0], bytes) else None


def calls(db, planners, generators):
    """CortexStepGeneratorMetadata for the newest settled planners; PacerCore matches them."""
    wanted = sorted(set(generators[index] for index in planners[-8:] if index in generators))
    if not wanted or not is_table(db, 'gen_metadata'):
        return []
    result = []
    for (rowid,) in db.execute('SELECT rowid FROM gen_metadata WHERE idx IN (%s) LIMIT 9' % ','.join(map(str, wanted))).fetchall():
        data = blob(db, 'gen_metadata', 'data', rowid, RECORD_LIMIT)
        if data is None:
            continue
        try:
            record = Wire(data)
            indices = [value for value in record.unsigned_list(2, 128) if value <= INT32]
            execution = record.string(4, 128)
            model = record.message(1)
            if model is None:
                continue
            usage = model.message(4)

            def count(field):
                value = usage.unsigned(field) if usage is not None else None
                return value if value is not None and value <= INT32 else None
            tokens = count(3)
            if (usage is None or usage.unsigned(3) is None) and count(9) is not None and count(10) is not None:
                tokens = count(9) + count(10)
            first, streaming = model.duration(11), model.duration(12)
            holder = model.message(9)
            window = holder.message(10) if holder is not None else None
            used = window.unsigned(1) if window is not None else None
            capacity = window.unsigned(4) if window is not None else None
            result.append({'indices': indices, 'execution': execution, 'model': model.string(19, 128), 'display': model.string(21, 120),
                           'tokens': tokens, 'duration': first + streaming if first is not None and streaming is not None else None,
                           'used': used if used is not None and used <= INT32 else None,
                           'capacity': capacity if capacity is not None and capacity <= INT32 else None})
        except Malformed:
            continue
    return result


def child(db, parent, root_id):
    """CortexTrajectoryMetadata: parent, root and the subagent's role and type."""
    if not is_table(db, 'trajectory_metadata_blob'):
        return None, False
    rowids = db.execute('SELECT rowid FROM trajectory_metadata_blob LIMIT 2').fetchall()
    data = blob(db, 'trajectory_metadata_blob', 'data', rowids[0][0], RECORD_LIMIT) if len(rowids) == 1 else None
    if data is None:
        return None, False
    metadata = Wire(data)
    if uuid_(metadata.string(5, 64)) != parent or uuid_(metadata.string(6, 64)) != root_id:
        return None, True
    spec = metadata.message(8)
    if spec is None:
        return {'role': None, 'type': None}, False
    role = None
    field = spec.field(2)
    if field is not None and field[1] == 2:
        # A long role's first 480 bytes, cut at a character boundary.
        chunk = bytes(data[field[3]:min(field[4], field[3] + 480)])
        while chunk and field[4] - field[3] > len(chunk):
            try:
                chunk.decode('utf-8')
                break
            except UnicodeDecodeError:
                chunk = chunk[:-1]
        try:
            role = chunk.decode('utf-8')
        except UnicodeDecodeError:
            role = None
    return {'role': role, 'type': spec.string(1, 48)}, False


def evidence(root, row, value, root_id):
    """The step, call and family records PacerCore's CLI evidence reads."""
    settled = SETTLED[root.owner]

    def body(db):
        require_tables(db, ['steps'])
        offset = value['tail'][0][0]
        anchor = value['anchor'][0] if value['anchor'] else None
        extra = set(index for index in (anchor, value['first']) if index is not None and index < offset)
        extra.discard(offset)
        clause = 'WHERE idx >= %d' % offset + (' OR idx IN (%s)' % ','.join(map(str, sorted(extra))) if extra else '')
        columns = [col[1] for col in db.execute('PRAGMA table_info(steps)')]
        metadata_column = ('CASE WHEN length(metadata) <= %d THEN metadata END' % METADATA_LIMIT) if 'metadata' in columns else 'NULL'
        rows = []
        for rowid, index, kind, status, metadata in db.execute(
                'SELECT rowid, idx, step_type, status, %s FROM steps %s ORDER BY idx LIMIT 131'
                % (metadata_column, clause)):
            index = number(index)
            if not 0 <= index < INT32:
                raise Failure('incompatible')
            rows.append((rowid, index, number(kind), number(status), metadata if isinstance(metadata, bytes) else None))
        tail = [(index, kind) for _, index, kind, _, _ in rows if index >= offset]
        if tail != [(step[0], step[1]) for step in value['tail']]:
            raise Failure('retry')
        steps, generators, payloads = [], {}, 0
        for rowid, index, kind, status, metadata in reversed(rows):
            meta = step_metadata(Wire(metadata), index, status, row['id'], value['id']) if metadata is not None else None
            after = anchor is not None and index > anchor
            candidate = status == 9 or (status == 3 and kind not in (14, 15, 101) and meta is not None and meta['tool'] == 'call_mcp_tool')
            payload = None
            if after and candidate and payloads < PAYLOAD_READS:
                data = blob(db, 'steps', 'step_payload', rowid, PAYLOAD_LIMIT)
                if data is not None:
                    payloads += 1
                    payload = step_payload(Wire(data), kind, status)
            steps.append({'i': index, 't': kind, 's': status, 'm': meta, 'p': payload})
            if kind == 15 and status in settled and meta is not None:
                generators[index] = meta['generator']
        steps.reverse()
        planners = [step['i'] for step in steps if step['t'] == 15 and step['s'] in settled]
        result = {'steps': steps, 'calls': calls(db, planners, generators), 'child': None, 'conflictingFamily': False}
        if row['parent']:
            result['child'], result['conflictingFamily'] = child(db, row['parent'], root_id)
        return result
    return snapshot(root.conversation(row['id']), body)


def milliseconds(seconds):
    return None if seconds is None else int(seconds * 1000 + 0.5)


def folder_name(folder, home):
    """A workspace's own name, without its path. A folder Antigravity made for itself has none."""
    try:
        url = urlparse(folder) if folder else None
        if url is None or url.scheme != 'file':
            return None
        path = os.path.normpath(unquote(url.path))
    except ValueError:
        return None
    return None if (path + '/').startswith(home + '/') else os.path.basename(path) or None


def mcp_tool(wire):
    server = tool = None
    generic = wire.message(140)
    if generic is not None:
        for entry in generic.messages(1, 256):
            key = entry.string(1, 32)
            if key == 'ServerName':
                server = entry.string(2, 128)
            elif key == 'ToolName':
                tool = entry.string(2, 128)
    else:
        call = wire.message(47)
        if call is not None:
            server, inner = call.string(1, 128), call.message(2)
            tool = inner.string(2, 128) if inner is not None else None
    return 'mcp__%s__%s' % (server, tool) if server is not None and tool is not None else None


def generator_call(db, generator, step):
    """[model, input, cache read, cache write, output, thinking, context, its limit, first token, streaming]"""
    row = db.execute('SELECT rowid FROM gen_metadata WHERE idx=?', (generator,)).fetchone()
    data = blob(db, 'gen_metadata', 'data', row[0], RECORD_LIMIT) if row else None
    if data is None:
        return None
    record = Wire(data)
    model = record.message(1)
    if model is None or step not in record.unsigned_list(2, 128):
        return None
    usage, holder = model.message(4), model.message(9)
    window = holder.message(10) if holder is not None else None

    def count(wire, number):
        value = wire.unsigned(number) if wire is not None else None
        return value if value is not None and value <= INT32 else None
    thinking, output = count(usage, 9), count(usage, 3)
    if usage is not None and output is None:
        output = (count(usage, 10) or 0) + (thinking or 0)
    return [model.string(19, 128), count(usage, 2), count(usage, 5), count(usage, 4), output, thinking,
            count(window, 1), count(window, 4), model.duration(11), model.duration(12)]


class History(object):
    """The conversations' steps for Pacer's task records, as AntigravityStore.history
    reads them: once from `since` on, then what is new after each change."""

    def __init__(self, request, since, roots):
        self.request, self.since = request, since
        self.cursors, self.failures = {}, {}
        self.queue, self.behind, self.complete = [], True, True
        for root in roots:
            for row in root.rows:
                if self.updated(root, row) * 1000 >= since:
                    self.queue.append((root, row))
        self.queue.sort(key=lambda item: self.updated(*item))

    @staticmethod
    def updated(root, row):
        if 'updated' in row:
            return row['updated']
        info = lstat(root.conversation(row['id']))
        return max(row['modified'] or 0.0, row['inputTime'] or 0.0, info.st_mtime if info is not None else 0.0)

    def step(self, roots, emit):
        """Sends what there is for a moment. Whether more waits."""
        until = time.monotonic() + HISTORY_WORK
        while self.queue and time.monotonic() < until:
            root, row = self.queue[0]
            more = self.send(root, row, (root.records.get(row['id']) or {}).get('_stamps'), emit)
            if more is None:
                self.failures[row['id']] = self.failures.get(row['id'], 0) + 1
                if self.failures[row['id']] < 5:
                    return True
                self.complete = False
            if not more:
                self.queue.pop(0)
        if self.queue:
            return True
        if self.behind:
            self.behind = False
            emit({'kind': 'historyRead', 'request': self.request, 'complete': self.complete})
        for root in roots:
            for row in root.selected:
                key = (root.owner, row['id'])
                cursor, stamps = self.cursors.get(key), (root.records.get(row['id']) or {}).get('_stamps')
                if stamps is None or stamps[0] is None or (cursor['stamps'] == stamps if cursor else self.updated(root, row) * 1000 < self.since):
                    continue
                if time.monotonic() >= until:
                    return True
                if self.send(root, row, stamps, emit):
                    return True
        return False

    def send(self, root, row, stamps, emit):
        """One part of a conversation. True: more of it waits; None: it could not be read now."""
        key = (root.owner, row['id'])
        cursor = self.cursors.get(key)
        try:
            frame, cursor, more = snapshot(root.conversation(row['id']), lambda db: self.read(db, root, row, cursor), 2.0)
        except Failure as failure:
            if failure.kind == 'retry':
                return None
            frame, cursor, more = None, cursor or {'step': 0, 'run': 0, 'open': {}}, False
        except Malformed:
            frame, cursor, more = None, cursor or {'step': 0, 'run': 0, 'open': {}}, False
        cursor['stamps'] = None if more else stamps
        self.cursors[key] = cursor
        if frame is not None and (frame['steps'] or frame['runs']):
            frame['more'] = more
            emit(frame)
        return more

    def read(self, db, root, row, cursor):
        require_tables(db, ['trajectory_meta', 'steps'])
        if [uuid_(value[0]) for value in db.execute('SELECT cascade_id FROM trajectory_meta LIMIT 2')] != [row['id']]:
            raise Failure('incompatible')
        settled, until = SETTLED[root.owner], time.monotonic() + HISTORY_WORK / 2
        frame = {'kind': 'history', 'request': self.request, 'owner': root.owner, 'id': row['id'], 'background': row['background'],
                 'steps': [], 'runs': []}
        if cursor is None:
            cursor = self.start(db)
            parent = project = None
            if is_table(db, 'trajectory_metadata_blob'):
                found = db.execute('SELECT rowid FROM trajectory_metadata_blob LIMIT 1').fetchone()
                data = blob(db, 'trajectory_metadata_blob', 'data', found[0], RECORD_LIMIT) if found else None
                if data is not None:
                    wire = Wire(data)
                    parent = uuid_(wire.string(5, 64))
                    folder = next((field for field in wire.fields if field[0] == 7 and field[1] == 2), None)
                    project = folder_name(wire.string_of(folder, 4096), root.home) if folder is not None else None
            cursor['parent'], cursor['project'] = parent or row['parent'], project
        else:
            cursor = dict(cursor, open=dict(cursor['open']), executions=list(cursor.get('executions', [])))
        frame['parent'], frame['project'] = cursor.get('parent'), cursor.get('project')
        # A rewind can replace the entire tail between reads. Compare executions
        # and bisect the changed suffix, as in AntigravityStore.history.
        last = db.execute('SELECT MAX(idx) FROM steps').fetchone()[0]
        count = number(last, -1) + 1
        old_run, executions = cursor['run'], cursor['executions']

        def unchanged(index):
            wire = self.metadata(db, index)
            return wire is not None and wire.string(12, 128) == next(run for first, run in reversed(executions) if first <= index)

        if executions and not unchanged(cursor['step'] - 1):
            lo, hi = executions[0][0], cursor['step'] - 1
            while lo < hi:
                mid = (lo + hi) // 2
                if unchanged(mid):
                    lo = mid + 1
                else:
                    hi = mid
            if lo == executions[0][0]:
                cursor.update(self.start(db))
            else:
                cursor['step'], cursor['run'] = lo, 0
                cursor['open'] = dict((index, tries) for index, tries in cursor['open'].items() if index < lo)
                cursor['executions'] = [item for item in executions if item[0] < lo]
        start = cursor['step']
        calls, more = is_table(db, 'gen_metadata'), False
        again = ','.join(map(str, sorted(cursor['open'])[:HISTORY_STEPS]))
        steps = db.execute('SELECT rowid, idx, step_type, status, CASE WHEN length(metadata) <= %d THEN metadata END FROM steps '
                           'WHERE idx >= %d%s ORDER BY idx LIMIT %d'
                           % (RECORD_LIMIT, cursor['step'], ' OR idx IN (%s)' % again if again else '', 2 * HISTORY_STEPS)).fetchall()
        for rowid, index, kind, status, metadata in steps:
            index, kind, status = number(index, -1), number(kind), number(status)
            if not 0 <= index < INT32:
                raise Failure('incompatible')
            if index >= cursor['step'] and (len(frame['steps']) >= HISTORY_STEPS or time.monotonic() > until):
                more = True
                break
            if not isinstance(metadata, bytes):
                continue
            wire = Wire(metadata)
            changes, holder = [], wire.message(26)
            if holder is not None:
                for change in holder.messages(1, 1024):
                    state, at = change.integer(1), change.timestamp(2)
                    if state is not None and at is not None:
                        changes.append([state, milliseconds(at)])
            tool, call, missing = None, None, False
            if kind == 15:
                if status in settled and calls:
                    owner = wire.message(20)
                    call = generator_call(db, (owner.integer(3) if owner is not None else None) or 0, index)
                    missing = call is None and status not in (6, 12)
            elif kind not in (14, 17, 23, 101):
                named = wire.message(4)
                tool = named.string(2, 128) if named is not None else None
                if tool == 'call_mcp_tool':
                    data = blob(db, 'steps', 'step_payload', rowid, RECORD_LIMIT)
                    tool = (mcp_tool(Wire(data)) if data is not None else None) or tool
            execution = wire.string(12, 128)
            if index >= cursor['step'] and (not cursor['executions'] or cursor['executions'][-1][1] != execution):
                cursor['executions'].append((index, execution))
            cursor['step'] = max(cursor['step'], index + 1)
            tries = cursor['open'].pop(index, 0)
            if status not in settled:
                cursor['open'][index] = 0
            elif missing and tries < 3 and (wire.timestamp(7) or 0) > time.time() - 60:
                # The record of a call can come a moment after its reply.
                cursor['open'][index] = tries + 1
                continue
            frame['steps'].append([index, kind, status, execution, milliseconds(wire.timestamp(1)), milliseconds(wire.timestamp(7)),
                                   milliseconds(wire.timestamp(8)), changes, tool, call])
        if not more and count > cursor['step'] and len(steps) == 2 * HISTORY_STEPS:
            more = True
        if is_table(db, 'executor_metadata'):
            for index, data in db.execute('SELECT idx, data FROM executor_metadata WHERE idx >= %d AND length(data) <= 65536 ORDER BY idx' % cursor['run']):
                wire = Wire(data) if isinstance(data, bytes) else None
                end, reason = (wire.integer(3), wire.integer(1)) if wire is not None else (None, None)
                if end is None:
                    break
                execution = wire.string(9, 128)
                # A run can survive a rewind that removed or replaced its steps.
                if wire.field(9) is not None:
                    step = self.metadata(db, end)
                    if execution is None or step is None or step.string(12, 128) != execution:
                        if end < cursor['step']:
                            cursor['run'] = index + 1
                        continue
                # Its last step comes first.
                if not reason or end >= cursor['step'] or end in cursor['open']:
                    break
                if index >= old_run or end >= start:
                    frame['runs'].append([end, reason, execution] if execution is not None else [end, reason])
                cursor['run'] = index + 1
        return frame, cursor, more

    @staticmethod
    def metadata(db, index):
        found = db.execute('SELECT CASE WHEN length(metadata) <= %d THEN metadata END FROM steps WHERE idx=?' % RECORD_LIMIT,
                           (index,)).fetchone()
        return Wire(found[0]) if found and isinstance(found[0], bytes) else None

    def start(self, db):
        """Before the first run that ended after `since`."""
        if is_table(db, 'executor_metadata'):
            for index, data in db.execute('SELECT idx, data FROM executor_metadata WHERE length(data) <= 65536 ORDER BY idx DESC LIMIT 512').fetchall():
                run = Wire(data) if isinstance(data, bytes) else None
                last = run.integer(3) if run is not None else None
                wire = self.metadata(db, last) if last is not None else None
                if wire is None:
                    continue
                end = wire.timestamp(8) or wire.timestamp(7)
                if end is not None and milliseconds(end) < self.since:
                    execution = wire.string(12, 128)
                    if run.field(9) is not None and (execution is None or run.string(9, 128) != execution):
                        continue
                    return {'step': last + 1, 'run': index + 1, 'open': {}, 'executions': [(last, execution)]}
        return {'step': 0, 'run': 0, 'open': {}, 'executions': []}


class Writers(object):
    """Files a running agy or Antigravity server holds open for writing, from /proc."""

    def __init__(self):
        self.available = os.path.isdir('/proc/self/fd')

    def scan(self, names):
        if not self.available:
            return None
        found = {}
        uid = os.getuid()
        for pid in os.listdir('/proc'):
            if not pid.isdigit():
                continue
            base = '/proc/' + pid
            try:
                if os.stat(base).st_uid != uid:
                    continue
                program = os.path.basename(os.readlink(base + '/exe'))
            except OSError:
                continue
            if program not in names and not any(program.startswith(name[:-1]) for name in names if name.endswith('*')):
                continue
            try:
                descriptors = os.listdir(base + '/fd')
            except OSError:
                continue
            for descriptor in descriptors:
                try:
                    target = os.readlink(base + '/fd/' + descriptor)
                    if not (target.endswith('.db') or target.endswith('.lock')):
                        continue
                    with open(base + '/fdinfo/' + descriptor) as info:
                        flags = next((int(line.split()[1], 8) for line in info if line.startswith('flags:')), 0)
                except (OSError, ValueError, IndexError):
                    continue
                if flags & 3:
                    found[target] = int(pid)
        return found


def public(record):
    return None if record is None else dict((key, value) for key, value in record.items() if not key.startswith('_'))


class Root(object):
    def __init__(self, owner, home):
        self.owner, self.home = owner, home
        self.summaries = os.path.join(home, 'conversation_summaries.db')
        self.files = [self.summaries + suffix for suffix in ('', '-wal', '-shm', '-journal')]
        self.summary_stamp, self.rows, self.status = None, [], None
        self.records, self.sent, self.inspected, self.transcripts, self.selected = {}, {}, {}, {}, []
        self.started, self.passes = time.time(), 0
        self.last_frame = None

    def conversation(self, identifier):
        return os.path.join(self.home, 'conversations', identifier + '.db')

    def presence(self, identifier):
        return os.path.join(self.home, 'presence', identifier + '.lock')

    def transcript_path(self, identifier):
        return os.path.join(self.home, 'brain', identifier, '.system_generated', 'logs', 'transcript_full.jsonl')

    def read_transcript(self, identifier):
        """Bounded tail of transcript_full.jsonl: latest input and newest planners only."""
        ancestors = (
            os.path.join(self.home, 'brain'),
            os.path.join(self.home, 'brain', identifier),
            os.path.join(self.home, 'brain', identifier, '.system_generated'),
            os.path.join(self.home, 'brain', identifier, '.system_generated', 'logs'),
        )
        for directory in ancestors:
            info = lstat(directory)
            if info is None or not stat.S_ISDIR(info.st_mode):
                self.transcripts[identifier] = (None, None)
                return None
        path = self.transcript_path(identifier)
        file_info = lstat(path)
        if file_info is None or not stat.S_ISREG(file_info.st_mode):
            self.transcripts[identifier] = (None, None)
            return None
        current = stamp(file_info)
        cached = self.transcripts.get(identifier)
        if cached is not None and cached[0] == current:
            return cached[1]
        offset = max(0, file_info.st_size - TRANSCRIPT_LIMIT)
        length = file_info.st_size - offset
        try:
            with open(path, 'rb') as handle:
                if offset > 0:
                    handle.seek(offset)
                data = handle.read(length)
        except OSError:
            return cached[1] if cached is not None else None
        if len(data) != length or stamp(lstat(path)) != current:
            return cached[1] if cached is not None else None
        if offset > 0:
            newline = data.find(b'\n')
            if newline < 0:
                self.transcripts[identifier] = (current, None)
                return None
            data = data[newline + 1:]
        last_newline = data.rfind(b'\n')
        if last_newline < 0:
            self.transcripts[identifier] = (current, None)
            return None
        data = data[:last_newline]
        records = {}
        latest_input = None
        for raw_line in data.split(b'\n'):
            if not raw_line:
                continue
            try:
                obj = json.loads(raw_line.decode('utf-8'))
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(obj, dict) or obj.get('status') != 'DONE':
                continue
            index = obj.get('step_index')
            kind = obj.get('type')
            if not isinstance(index, int) or isinstance(index, bool) or not 0 <= index <= INT32:
                continue
            if not isinstance(kind, str) or len(kind.encode('utf-8')) > 64:
                continue
            created = date(obj.get('created_at'))
            if created is None:
                continue
            model = None
            if kind == 'PLANNER_RESPONSE':
                raw_model = obj.get('model')
                if isinstance(raw_model, str) and 0 < len(raw_model.encode('utf-8')) <= 128:
                    model = raw_model
            entry = [index, kind, created, model]
            records[index] = entry
            if kind == 'USER_INPUT' or (index == 0 and kind == 'SYSTEM_MESSAGE'):
                latest_input = entry
            if len(records) > 256:
                for old in sorted(records)[:128]:
                    records.pop(old, None)
        planners = [records[idx] for idx in sorted(records) if records[idx][1] == 'PLANNER_RESPONSE'][-32:]
        by_index = dict((item[0], item) for item in planners)
        if latest_input is not None:
            by_index[latest_input[0]] = latest_input
        projected = [by_index[idx] for idx in sorted(by_index)] or None
        self.transcripts[identifier] = (current, projected)
        return projected

    def exists(self):
        info = lstat(self.home)
        return info is not None and stat.S_ISDIR(info.st_mode)

    def poll(self, writers):
        """One pass: the frame to send, or None when nothing changed."""
        self.passes += 1
        stamps = [stamp(lstat(name)) for name in self.files]
        if stamps != self.summary_stamp or self.status != 'ready':
            try:
                self.rows, self.status = summaries(self), 'ready'
                self.summary_stamp = stamps
            except Failure as failure:
                # A write in progress keeps the last rows until the next pass reads again.
                if failure.kind != 'retry' or self.status != 'ready':
                    self.rows, self.status, self.records, self.sent, self.inspected, self.transcripts = [], failure.kind, {}, {}, {}, {}
                    self.summary_stamp = stamps
        now = time.time()
        rows = []
        for row in self.rows:
            db = lstat(self.conversation(row['id']))
            updated = max([value for value in (row['modified'], row['inputTime'], db.st_mtime if db is not None and stat.S_ISREG(db.st_mode) else None)
                           if value is not None] or [0.0])
            running = row['status'] == 'CASCADE_RUN_STATUS_RUNNING' or row['status'].endswith('CANCELLING') or row['status'].endswith('CANCELING')
            if updated >= now - RECENT or running or row['background']:
                rows.append(dict(row, updated=updated, running=running))
        # Keep each kept row's parents so its family resolves; drop the rest past the limit.
        by_id = dict((row['id'], row) for row in self.rows)
        kept, order = set(), []
        for row in sorted(rows, key=lambda value: (not value['running'], -value['updated']))[:MAX_ROWS]:
            item, depth = row, 0
            while item is not None and item['id'] not in kept and depth < 64:
                kept.add(item['id'])
                order.append(item)
                item = by_id.get(item['parent']) if item['parent'] else None
                depth += 1
        by_kept = dict((row['id'], row) for row in rows)
        selected = []
        for row in order:
            row = by_kept.get(row['id']) or dict(row, updated=row['modified'] or 0.0, running=False)
            selected.append(row)
        self.selected = selected
        self.read_records(selected, writers, now)
        frame_rows = []
        for row in selected:
            value = dict((key, row[key]) for key in ('id', 'title', 'count', 'updated', 'status', 'parent', 'depth', 'background', 'inputTime', 'inputIndex'))
            record = public(self.records.get(row['id']))
            encoded = json.dumps(record, sort_keys=True, separators=(',', ':'))
            if self.sent.get(row['id']) != encoded:
                value['record'] = record
                self.sent[row['id']] = encoded
            frame_rows.append(value)
        kept_ids = set(row['id'] for row in selected)
        for identifier in list(self.sent):
            if identifier not in kept_ids:
                self.sent.pop(identifier, None)
                self.records.pop(identifier, None)
                self.inspected.pop(identifier, None)
                self.transcripts.pop(identifier, None)
        # Rows are sent again whenever any changed; unchanged records only by reference.
        summary = json.dumps([self.status, [dict((key, value) for key, value in row.items() if key != 'record') for row in frame_rows]],
                             sort_keys=True, separators=(',', ':'))
        if summary == self.last_frame and not any('record' in row for row in frame_rows):
            return None
        self.last_frame = summary
        # Times are this host's; PacerCore compares them with its clock, not the Mac's.
        return {'kind': 'root', 'owner': self.owner, 'status': self.status, 'now': time.time(), 'rows': frame_rows}

    def read_records(self, rows, writers, now):
        by_id = dict((row['id'], row) for row in rows)
        hot = []
        for row in rows:
            identifier = row['id']
            files = [lstat(self.conversation(identifier) + suffix) for suffix in ('', '-wal', '-shm')]
            stamps = [stamp(info) for info in files]
            previous = self.records.get(identifier)
            record = previous if previous is not None and previous.get('_stamps') == stamps else None
            changed = record is None
            if changed:
                record = {'identity': '%d:%d' % (files[0].st_dev, files[0].st_ino) if files[0] is not None else None,
                          'trajectory': None, 'error': None, 'evidence': None, 'evidenceError': None, 'live': None,
                          'transcript': None, '_stamps': stamps}
                try:
                    record['trajectory'] = trajectory(self, row)
                except Failure as failure:
                    record['error'] = failure.kind
                except Malformed:
                    record['error'] = 'incompatible'
                if record['error'] == 'retry' and previous is not None:
                    # Mid-write: keep the last record; its old stamps make the next pass read again.
                    record, changed = previous, False
            record['transcript'] = self.read_transcript(identifier)
            value = record['trajectory']
            settled = SETTLED[self.owner]
            if value is not None and value['tail']:
                last = value['tail'][-1]
                canceled, done = ((6, 12), (3, 5)) if self.owner == 'cli' else ((6,), (3,))
                lacks_ending = last[2] not in canceled and not (last[1] == 15 and last[2] in done)
                planner = next((step[0] for step in reversed(value['tail']) if step[1] == 15 and step[2] in settled), None)
                inspected = self.inspected.get(identifier)
                needs_calls = row['updated'] > self.started and planner is not None and inspected is not None and inspected[1] != planner
                pending = record['evidence'] is None and record.get('evidenceError') in (None, 'retry')
                active = bool(value['open'] or lacks_ending or row['running'] or row['background'])
                has_transcript_model = planner is not None and any(entry[0] == planner and entry[3] for entry in (record.get('transcript') or ()))
                # Keep recent rows eligible until inspected, even when active tasks
                # used up the first pass's budget. Successful evidence is cached.
                recent_unmodeled = planner is not None and not has_transcript_model and row['updated'] >= now - 3600
                if ((active or (changed and self.passes > 1) or recent_unmodeled) and pending) or needs_calls:
                    hot.append((active, row, record, planner))
            self.records[identifier] = record
        hot.sort(key=lambda item: (not item[0], (self.inspected.get(item[1]['id']) or (0, None))[0], -item[1]['updated']))
        for _, row, record, planner in hot[:EVIDENCE_ROWS]:
            root_id = row['id']
            item, depth = row, 0
            while item['parent'] and item['parent'] in by_id and depth < 64:
                item, depth = by_id[item['parent']], depth + 1
            root_id = item['id']
            try:
                record['evidence'] = evidence(self, row, record['trajectory'], root_id)
                record['evidenceError'] = None
            except Failure as failure:
                record['evidence'], record['evidenceError'] = None, failure.kind
            except Malformed:
                record['evidence'], record['evidenceError'] = None, 'malformed'
            self.inspected[row['id']] = (self.passes, planner)
        # A row counts as running only while its program holds its files open for writing.
        opened = {}
        for row in rows:
            record = self.records[row['id']]
            value = record['trajectory']
            if value is None:
                record['live'] = None
                continue
            unsettled = any(step[2] not in SETTLED[self.owner] for step in value['tail'])
            if value['open'] or unsettled or row['running'] or row['background']:
                root_id, item, depth = row['id'], row, 0
                while item['parent'] and item['parent'] in by_id and depth < 64:
                    item, depth = by_id[item['parent']], depth + 1
                root_id = item['id']
                # agy and the App's server both keep the root's presence lock while a turn
                # is open; waiting for approval, the server holds nothing else.
                opened[row['id']] = [self.presence(root_id), self.conversation(row['id'])]
            else:
                record['live'] = None
        if opened:
            held = writers.scan(('agy',) if self.owner == 'cli' else ('language_server*',))
            for identifier, names in opened.items():
                self.records[identifier]['live'] = None if held is None else any(name in held for name in names)


def fingerprint(folder):
    """Names the user's data on this host, as the Claude and Codex readers do theirs."""
    try:
        info = os.stat(folder)
        if stat.S_ISDIR(info.st_mode) and info.st_uid == os.getuid():
            return hashlib.sha256(os.fsencode(folder) + b'\0' + str((info.st_dev, info.st_ino)).encode()).hexdigest()
    except OSError:
        pass
    return None


def main():
    try:
        interval = min(5.0, max(0.5, float(sys.argv[1])))
    except (IndexError, ValueError):
        interval = 5.0
    try:
        CONFIG.update(json.loads(base64.b64decode(sys.argv[2]).decode('utf-8')))
    except (IndexError, ValueError, TypeError):
        pass
    # /proc names real paths, so the folders are compared resolved.
    home = os.path.expanduser('~')
    roots = [Root(owner, os.path.realpath(os.path.join(home, relative))) for owner, relative in ROOTS]
    writers = Writers()
    folder, identity, history = os.path.realpath(os.path.join(home, '.gemini')), None, None

    def emit(value):
        try:
            sys.stdout.write(json.dumps(value, separators=(',', ':'), ensure_ascii=True) + '\n')
            sys.stdout.flush()
        except (BrokenPipeError, OSError):
            raise SystemExit(0)

    heartbeat, loops, buffer = 0.0, 0, b''
    while True:
        loops += 1
        present = {}
        for root in roots:
            present[root.owner] = root.exists()
            if not present[root.owner]:
                if root.status != 'missing':
                    root.status, root.rows, root.records, root.sent, root.summary_stamp = 'missing', [], {}, {}, None
                    root.transcripts, root.selected = {}, []
                    root.last_frame = None
                    emit({'kind': 'root', 'owner': root.owner, 'status': 'missing', 'rows': []})
                continue
            frame = root.poll(writers)
            if frame is not None:
                emit(frame)
        now = time.monotonic()
        if now >= heartbeat:
            heartbeat = now + 15
            current = fingerprint(folder) if any(present.values()) else None
            if current is not None and current != identity:
                identity, history = current, None
                emit({'kind': 'historyHello', 'version': 1, 'root': identity, 'at': int(time.time() * 1000)})
            emit({'kind': 'status', 'roots': present, 'now': time.time(), 'cpuSeconds': time.process_time(), 'loopIterations': loops})
        waits = history is not None and history.step(roots, emit)
        ready, _, _ = select.select([sys.stdin.fileno()], [], [], min(interval, HISTORY_WORK) if waits else interval)
        if ready:
            data = os.read(sys.stdin.fileno(), 65536)
            if not data:
                return
            buffer += data
            if len(buffer) > 65536:
                buffer = b''
            while b'\n' in buffer:
                line, buffer = buffer.split(b'\n', 1)
                try:
                    settings = json.loads(line.decode('utf-8'))
                except ValueError:
                    continue
                if isinstance(settings, dict) and isinstance(settings.get('interval'), (int, float)) and not isinstance(settings.get('interval'), bool):
                    interval = min(5.0, max(0.5, float(settings['interval'])))
                request = settings.get('history') if isinstance(settings, dict) else None
                if isinstance(request, dict) and type(request.get('id')) is int and type(request.get('since')) is int:
                    history = History(request['id'], request['since'], roots)


if __name__ == '__main__':
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt, OSError):
        pass
