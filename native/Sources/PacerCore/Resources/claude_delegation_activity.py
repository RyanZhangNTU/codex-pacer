"""SSH-only ownership and rollout discovery for Codex runs started by Claude.
Composed with SessionLogProbe's projection and RequestLogTailer on the client.
"""
from collections import deque
import contextlib
import itertools
import stat
try:
    import sqlite3
except ImportError:
    sqlite3 = None

def owned_directory(path):
    try:
        attrs = path.lstat()
        return stat.S_ISDIR(attrs.st_mode) and attrs.st_uid == os.getuid()
    except OSError:
        return False


@contextlib.contextmanager
def owned_file(root, path):
    # Pin each directory while opening the next. A link or replacement during
    # a scan cannot redirect a read to a different tree or a device.
    parts = path.relative_to(root).parts
    if not parts or '..' in parts: raise ValueError('path')
    flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_CLOEXEC | os.O_NONBLOCK
    parent = os.open(str(root), flags | os.O_DIRECTORY)
    try:
        for part in parts[:-1]:
            if os.fstat(parent).st_uid != os.getuid(): raise ValueError('owner')
            child = os.open(part, flags | os.O_DIRECTORY, dir_fd=parent)
            os.close(parent); parent = child
        if os.fstat(parent).st_uid != os.getuid(): raise ValueError('owner')
        with os.fdopen(os.open(parts[-1], flags, dir_fd=parent), 'rb') as handle:
            attrs = os.fstat(handle.fileno())
            if not stat.S_ISREG(attrs.st_mode) or attrs.st_uid != os.getuid(): raise ValueError('file')
            yield handle
    finally: os.close(parent)


def private_json(root, path):
    with owned_file(root, path) as handle:
        if os.fstat(handle.fileno()).st_size >= 1 << 20: raise ValueError('metadata')
        raw = handle.read(1 << 20)
        if len(raw) >= 1 << 20: raise ValueError('metadata')
        value = json.loads(raw.decode('utf-8'))
        if not isinstance(value, dict):
            raise ValueError('metadata')
        return value


def run_count(value):
    return value if type(value) is int and 0 <= value <= 2**63-1 else None


def run_label(value):
    # Claude's few words for the run, on one line, as the local reader shows it.
    if not isinstance(value, str): return None
    text = ' '.join(''.join(c if c.isprintable() else ' ' for c in value[:1024]).split())[:60]
    return text or None


def project_run(meta, folder):
    session, name = folder.parent.name, folder.name
    created, ended = run_time(meta.get('created')), run_time(meta.get('ended'))
    mode, status = meta.get('mode'), meta.get('status')
    if (meta.get('session') != session or not created or mode not in ('task','review','resume') or
            status not in ('running','ok','failed','stopped','timedOut') or RUN_NAME.fullmatch(name).group(1) != mode):
        raise ValueError('run')
    children = meta.get('childThreads')
    row = dict(session=session, run=run_identifier(session,name), created=created, mode=mode, status=status, write=meta.get('write') is True,
               worktree=isinstance(meta.get('worktree'), str), childThreads=[])
    if isinstance(children, list):
        row['childThreads'] = [tid for tid in map(delegation_uuid, children[:32]) if tid]
    thread = delegation_uuid(meta.get('thread'))
    if thread: row['thread'] = thread
    if ended: row['ended'] = ended
    if type(meta.get('fast')) is bool: row['fast'] = meta['fast']
    label = run_label(meta.get('label'))
    if label: row['label'] = label
    if meta.get('reason') in ('login','quota','model','timeout','stopped','other'): row['reason'] = meta['reason']
    for key in ('commands','changedFiles'):
        if run_count(meta.get(key)) is not None: row[key] = meta[key]
    usage = meta.get('usage')
    if isinstance(usage, dict) and all(run_count(usage.get(k)) is not None for k in ('input_tokens','output_tokens')):
        row['usage'] = {k: usage[k] for k in ('input_tokens','cached_input_tokens','output_tokens') if run_count(usage.get(k)) is not None}
    return row


class DelegationActivity:
    def __init__(self, claude, emit):
        self.claude = claude
        self.root = claude / 'pacer/codex'
        self.runs = self.root / 'runs'
        self.emit = emit
        self.cache = {}  # (session, basename) -> (file identity, projected row, live PID)
        self.wire = {}
        self.next_scan = self.next_files = self.next_paths = self.next_verify = 0
        self.scan = None
        self.verify = deque()
        self.awaiting = {}
        self.session_stamps = {}
        self.rescan = False
        self.home = self.tail = self.identity = self.again = None
        self.threads = set()
        self.headers = {}
        self.arrivals = {}
        self.dirs = {}
        self.fd = -1
        if sys.platform.startswith('linux'):
            try:
                import ctypes
                self.libc = ctypes.CDLL(None)
                self.fd = self.libc.inotify_init1(os.O_CLOEXEC | os.O_NONBLOCK)
            except (AttributeError, OSError):
                pass

    def watch(self, path):
        if self.fd < 0 or path in self.dirs or len(self.dirs) >= 600 or not owned_directory(path):
            return
        wd = self.libc.inotify_add_watch(self.fd, os.fsencode(str(path)), 0x8|0x40|0x80|0x100|0x200|0x400|0x800)
        if wd >= 0: self.dirs[path] = wd

    def inventory(self, sessions):
        for parent in (self.claude, self.root.parent, self.root, self.runs):
            if not owned_directory(parent): return
            self.watch(parent)
        try:
            with os.scandir(str(self.runs)) as items:
                names = [e.name for e in itertools.islice(items, 256) if SESSION_NAME.fullmatch(e.name)]
        except OSError:
            return
        names = list(dict.fromkeys([s for s in sorted(sessions) if SESSION_NAME.fullmatch(s)] + names))[:256]
        selected=set(names)
        for key in list(self.cache):
            if key[0] not in selected:yield key
        for path in list(self.dirs):
            if path.parent==self.runs and path.name not in selected:
                self.libc.inotify_rm_watch(self.fd,self.dirs.pop(path))
        self.session_stamps = {k:v for k,v in self.session_stamps.items() if k in names}
        for session in names:
            parent = self.runs / session
            if not owned_directory(parent): continue
            self.watch(parent)
            yield None
            try:
                attrs=parent.lstat();stamp=(attrs.st_dev,attrs.st_ino,attrs.st_mtime_ns)
                if self.session_stamps.get(session)==stamp:continue
                observed=set()
                with os.scandir(str(parent)) as entries:
                    for item in itertools.islice(entries, 256):
                        if RUN_NAME.fullmatch(item.name):
                            observed.add(item.name)
                            yield (session, item.name)
                for key in list(self.cache):
                    if key[0]==session and key[1] not in observed:yield key
                self.session_stamps[session]=stamp
            except OSError:
                continue

    def read_run(self, key):
        folder = self.runs / key[0] / key[1]
        path = folder / 'meta.json'
        try:
            if any(not owned_directory(p) for p in (self.root.parent, self.root, self.runs, folder.parent, folder)):
                self.cache.pop(key, None)
                return
            attrs = path.lstat()
            if not stat.S_ISREG(attrs.st_mode) or attrs.st_uid != os.getuid():
                self.cache.pop(key, None)
                return
            stamp = (attrs.st_dev, attrs.st_ino, attrs.st_mtime_ns, attrs.st_size)
            cached = self.cache.get(key)
            if not cached or cached[0] != stamp:
                meta = private_json(self.claude,path)
                row = project_run(meta, folder)
                runner = meta.get('runner')
                pid = runner.get('pid') if isinstance(runner, dict) else None
            else:
                _, row, pid = cached
            if row['status'] == 'running' and runner_exited(pid):
                # Atomic replacement may already hold the runner's actual result.
                current = path.lstat()
                if (current.st_ino, current.st_mtime_ns) != (attrs.st_ino, attrs.st_mtime_ns): return
                end = attrs.st_mtime
                try:
                    events = (folder / 'events.jsonl').lstat()
                    if stat.S_ISREG(events.st_mode): end = events.st_mtime
                except OSError: pass
                row = dict(row, status='stopped', ended=end)
            if key not in self.cache and len(self.cache) >= 256:
                ended = [k for k,v in self.cache.items() if v[1]['status'] != 'running']
                if not ended: return
                oldest = min(ended, key=lambda k:self.cache[k][1]['created'])
                if row['status'] != 'running' and row['created'] <= self.cache[oldest][1]['created']: return
                self.cache.pop(oldest)
            self.cache[key] = (stamp, row, pid)
            self.awaiting.pop(key,None)
            if row['status'] == 'running':
                self.watch(folder)
                if not cached:self.next_files=0
            elif folder in self.dirs:
                self.libc.inotify_rm_watch(self.fd,self.dirs.pop(folder))
        except FileNotFoundError:
            self.cache.pop(key, None)
            if owned_directory(folder) and len(self.awaiting)<64:
                # mkdir precedes the first atomic meta.json on admission.
                if key not in self.awaiting:
                    self.awaiting[key]=time.monotonic()+30;self.next_files=0
                self.watch(folder)
            else:self.awaiting.pop(key,None)
        except OSError as error:
            if error.errno in (errno.ELOOP, errno.ENOTDIR): self.cache.pop(key, None)
        except (ValueError, TypeError, OverflowError, RecursionError):
            pass

    def publish_runs(self):
        rows = {k:v[1] for k,v in self.cache.items()}
        changed = [row for k,row in rows.items() if self.wire.get(k) != row]
        removed = [[k[0],self.wire[k]['run']] for k in self.wire.keys() - rows.keys()]
        if changed or removed:
            for i in range(0, max(len(changed),len(removed)), 32):
                self.emit({'kind':'delegationLedger','runs':changed[i:i+32],'removed':removed[i:i+32]})
            self.wire = rows
            self.next_paths = 0

    def set_history(self, enabled):
        global history_enabled
        # A new recorder on the same pipe also needs a handshake.
        if not history_enabled and not enabled: return
        history_enabled = enabled
        self.again = None
        self.identity = history_root(self.home)
        self.emit(dict(kind='delegationHistory',version=1,root=self.identity,at=int(time.time()*1000)))
        if self.identity:self.emit(dict(kind='delegationThreads',threads=sorted(self.threads)))

    def set_home(self, selected):
        identity=history_root(selected)
        if self.home == selected and self.identity == identity: return
        self.identity=identity
        self.again=None
        if history_enabled:self.emit(dict(kind='delegationHistory',version=1,root=identity,at=int(time.time()*1000)))
        if self.tail: self.tail.close()
        if self.home:
            for path in list(self.dirs):
                if self.home / 'sessions' in path.parents:
                    self.libc.inotify_rm_watch(self.fd,self.dirs.pop(path))
        self.home = selected
        self.headers = {}; self.arrivals = {}
        self.tail = RequestLogTailer(selected, self.publish_rollout, lambda _:True, lambda p:owned_file(selected,p), self.seed_header) if selected else None
        self.set_threads(set())

    def catch_up(self, request, since):
        def whose(chain):
            runs = {tid for _,row,_ in self.cache.values() for tid in [row.get('thread')]+row['childThreads'] if tid}
            return True if any(head['payload'].get(key) in runs for head in chain for key in ('id','parent_thread_id')) else None
        if self.identity:
            # Like the live reader, this one follows no links.
            folders = [f for f in (self.home/'sessions', self.home/'archived_sessions') if owned_directory(f)]
            self.again = RolloutCatchUp('delegationCatchUp', request, since, folders, lambda p:owned_file(self.home,p), whose)

    @staticmethod
    def seed_header(handle, tid):
        meta = matching_meta(handle,tid)
        if meta:
            return delegated_record({'type':'session_meta','timestamp':meta.pop('_originTimestamp'),'payload':meta})
        return None

    def publish_rollout(self, frame):
        for row in frame['sessions']:
            row['thread']=row.pop('threadId')
            row['prelude']=row.pop('preludeCount')
            self.emit(dict(row,kind='delegationActivity'))

    def set_threads(self, threads):
        if threads != self.threads:
            self.emit({'kind':'delegationThreads','threads':sorted(threads)})
            self.threads = threads

    def locate(self, now, interval):
        rows = sorted((v[1] for v in self.cache.values() if v[1].get('thread')),
                      key=lambda r:(r['status'] == 'running',r['created']), reverse=True)
        configured = selected = None
        if rows and owned_directory(self.root.parent) and owned_directory(self.root):
            try:
                try:
                    raw = private_json(self.claude,self.root/'config.json').get('codexHome')
                except FileNotFoundError:
                    raw = private_json(self.claude,self.root.parent/'installation.json').get('delegationCodexHome')
                if isinstance(raw,str) and len(raw)<=4096 and raw.startswith('/'):
                    configured = pathlib.Path(raw)
                    resolved = configured.resolve()
                    if owned_directory(resolved): selected=resolved
            except (ValueError, OSError, RuntimeError): pass
        self.set_home(selected)
        if not self.tail: return
        # Root threads take the first cursor slots, ahead of optional descendants.
        roots = list(dict.fromkeys(row['thread'] for row in rows))[:64]
        wanted = set(roots)
        for row in rows:
            if len(wanted) >= 64: break
            wanted.update(row['childThreads'][:64-len(wanted)])
        sessions = selected/'sessions'
        candidates = dict.fromkeys(reversed(list(self.arrivals)))
        candidates.update((entry['path'],None) for entry in self.tail.entries.values())
        try:
            with os.scandir(str(selected)) as entries:
                dbs=[(int(m.group(1)),e.path) for e in itertools.islice(entries,256)
                     for m in [re.fullmatch(r'state_(\d{1,8})\.sqlite',e.name)] if m and e.is_file(follow_symlinks=False)]
            if dbs and sqlite3 is not None:
                db=sqlite3.connect(pathlib.Path(max(dbs)[1]).as_uri()+'?mode=ro',uri=True,timeout=.05)
                try:
                    # Bound work even on an old database with no usable index.
                    steps=iter(range(50));db.set_progress_handler(lambda: next(steps,None) is None,1000)
                    query='SELECT rollout_path FROM threads WHERE id IN ('+','.join('?' for _ in wanted)+') LIMIT 64'
                    for (path,) in db.execute(query,list(wanted)):
                        if isinstance(path,str) and len(path)<=4096:candidates[pathlib.Path(path)]=None
                    # Review children enter the ledger only at the end. Recent
                    # index paths also cover a busy day directory on initial attach.
                    cols={c[1] for c in db.execute('PRAGMA table_info(threads)')}
                    order=next((c for c in ('recency_at_ms','updated_at_ms','updated_at','created_at') if c in cols),'rowid')
                    for (path,) in db.execute('SELECT rollout_path FROM threads ORDER BY '+order+' DESC LIMIT 128'):
                        if isinstance(path,str) and len(path)<=4096:candidates[pathlib.Path(path)]=None
                finally: db.close()
        except (OSError,ValueError): pass
        except sqlite3.Error: pass
        dates = [time.time(),time.time()-86400] + [r['created'] for r in rows[:16]]
        days = list(dict.fromkeys(time.strftime('%Y/%m/%d',zone(t)) for t in dates for zone in (time.localtime,time.gmtime)))[:12]
        for path in list(self.dirs):
            if (path not in (self.claude,self.root.parent,self.root,self.runs) and path.parent!=self.runs and
                    path.parent.parent!=self.runs and path not in (sessions/day for day in days)):
                self.libc.inotify_rm_watch(self.fd,self.dirs.pop(path))
        for day in days:
            folder = sessions/day
            if not owned_directory(folder): continue
            self.watch(folder)
            try:
                with os.scandir(str(folder)) as entries:
                    for e in itertools.islice(entries,256):
                        if e.name.startswith('rollout-') and e.name.endswith('.jsonl'): candidates[pathlib.Path(e.path)]=None
            except OSError: pass
        parents={}; paths={}; headers={}; reviews=set(); self.pending_header=False
        # A busy directory can contain hundreds of unrelated conversations.
        # Reuse checked headers and spread first reads across helper iterations.
        header_budget=16
        ordered=sorted(candidates,key=lambda p:rollout_thread(p.stem) not in wanted)
        for path in ordered[:256]:
            try:
                # The SQLite index can name the same rollout via the configured home link.
                if configured != selected and configured in path.parents:
                    path = selected / path.relative_to(configured)
                path.relative_to(sessions)
                if path.resolve()!=path or path.suffix!='.jsonl':continue
                tid=delegation_uuid(rollout_thread(path.stem));attrs=path.lstat()
                if not tid or attrs.st_uid!=os.getuid() or not stat.S_ISREG(attrs.st_mode):continue
                cached=self.headers.get(path)
                identity=(attrs.st_dev,attrs.st_ino)
                if cached and cached[:2]==identity and (cached[3] or cached[2]==attrs.st_size):
                    meta=cached[3]
                else:
                    if header_budget==0:
                        self.pending_header=True
                        continue
                    header_budget-=1
                    with owned_file(selected,path) as handle:
                        first=delegated_record(header(handle))
                        if not first or first['payload']['id']!=tid:
                            handle.seek(0);first=self.seed_header(handle,tid)
                    meta=(first or {}).get('payload',{})
                    if delegation_uuid(meta.get('id'))!=tid:meta={}
                headers[path]=(*identity,attrs.st_size,meta)
                if not meta:
                    if attrs.st_size < 1 << 20:self.pending_header=True
                    continue
                if meta.get('source')=={'subagent':'review'}:reviews.add(tid)
                parent=meta.get('parent_thread_id')
                if parent:parents[tid]=parent
                if tid not in paths or attrs.st_mtime_ns>paths[tid][0]:paths[tid]=(attrs.st_mtime_ns,path)
            except (OSError,ValueError,RuntimeError,RecursionError): continue
        self.headers=headers
        # Reserve room for a running reviewer's own rollout even with many
        # retained runs. At most 64 verified paths enter the cursor budget.
        priority={}
        for row in rows:
            if row['thread'] not in wanted:continue
            rank=0 if row['status']=='running' else 3
            for tid in [row['thread']]+row['childThreads']:
                priority[tid]=min(priority.get(tid,6),rank+(0 if tid==row['thread'] else 1))
        for tid in paths:
            current=tid
            for _ in range(32):
                current=parents.get(current)
                if not current:break
                if current in roots:
                    priority[tid]=min(priority.get(tid,6),priority[current]+(1 if tid in reviews else 2))
                    break
        ids=sorted((tid for tid in priority if tid in paths),key=lambda tid:(priority[tid],-paths[tid][0],tid))[:64]
        followed={tid:(str(paths[tid][1]),float('inf')) for tid in ids}
        self.set_threads(set(followed))
        self.tail.sync(followed,now,interval)

    def tick(self, now, interval, sessions):
        if now>=self.next_scan and self.scan is None:
            self.scan=self.inventory(sessions);self.next_scan=now+(60 if self.fd>=0 else 2)
        if now>=self.next_files and not self.verify:
            self.awaiting={k:end for k,end in self.awaiting.items() if time.monotonic()<end}
            self.verify.extend(self.awaiting)
            verify_all=now>=self.next_verify
            self.verify.extend(k for k,v in self.cache.items() if verify_all or v[1]['status']=='running')
            if verify_all:self.next_verify=now+30
            self.next_files=now+(2 if self.awaiting or any(v[1]['status']=='running' for v in self.cache.values()) else 30)
        for _ in range(32):
            if self.verify:
                self.read_run(self.verify.popleft())
            elif self.scan is not None:
                try:key=next(self.scan)
                except StopIteration:
                    self.scan=None
                    if self.rescan:self.next_scan=0;self.rescan=False
                    break
                if key:self.read_run(key)
            else:break
        self.publish_runs()
        if now>=self.next_paths:
            self.locate(now,interval)
            active=any(v[1]['status']=='running' for v in self.cache.values())
            self.next_paths=now+(2 if active and (self.fd<0 or not self.threads or self.pending_header) else 30)
        if self.tail and history_enabled and self.tail.due is not None and now>=self.tail.due and history_root(self.home)!=self.identity:
            self.set_home(None);self.next_paths=now
        if self.tail:self.tail.read(now,interval)
        # Only the ledger knows which logs belong to runs.
        ready=self.again and (self.again.begun or self.scan is None and not self.verify)
        if ready and not self.again.step(time.monotonic()+.1,self.emit):self.again=ready=None
        due=[now+.1 if self.scan is not None or self.verify else self.next_scan,self.next_paths,self.next_files]
        if ready:due.append(now)
        if self.tail:
            due.append(self.tail.next_poll)
            if self.tail.due is not None:due.append(self.tail.due)
        return min(due)

    def ready(self, stream, now, interval):
        if self.tail and self.tail.fd==stream:
            self.tail.drain(now,interval);return
        try:data=os.read(self.fd,65536)
        except OSError:return
        paths={wd:p for p,wd in self.dirs.items()};offset=0
        while offset+16<=len(data):
            wd,mask,_,length=struct.unpack_from('iIII',data,offset);offset+=16
            name=os.fsdecode(data[offset:offset+length].split(b'\0',1)[0]);offset+=length
            path=paths.get(wd)
            if mask&0x8000 and path:self.dirs.pop(path,None)
            if path and path.parent.parent==self.runs and name=='meta.json':
                self.read_run((path.parent.name,path.name));continue
            if mask&(0x100|0x80|0x40|0x200) and name.endswith('.jsonl') and name.startswith('rollout-'):
                if path and self.home and name not in ('.','..') and '/' not in name:
                    self.arrivals[path/name]=None
                    if len(self.arrivals)>64:self.arrivals.pop(next(iter(self.arrivals)))
                self.next_paths=0
            elif mask&0x4000 or name in ('runs','codex','pacer','config.json') or mask&0x40000000 or mask&(0x400|0x800):
                self.next_scan=self.next_paths=self.next_files=self.next_verify=0
                if mask&0x4000:self.session_stamps.clear()
                if path and path.parent==self.runs:self.session_stamps.pop(path.name,None)
                if self.scan is not None:self.rescan=True

    def descriptors(self):
        return [fd for fd in (self.fd,self.tail.fd if self.tail else -1) if fd>=0]

    def close(self):
        if self.scan:self.scan.close()
        if self.tail:self.tail.close()
        if self.fd>=0:os.close(self.fd)
