import Foundation

/// Supplements live lifecycle events with settled per-request usage. Reads only
/// runtime-provided rollout paths, incrementally, with bounded watches/cursors.
enum RequestLogProbe {
    static let library = #"""
    class RequestLogTailer:
        def __init__(self,root=None,publish=None,private_thread=None,open_log=None,seed_header=None):
            self.limit=128 if publish else 512
            self.seed_header=seed_header or (lambda f,tid:header(f))
            self.open_log=open_log or (lambda path:path.open('rb'))
            self.root=root if root is not None else home
            self.publish=publish if publish is not None else lambda frame:emit(frame)
            self.private_thread=private_thread if private_thread is not None else lambda tid:origin_by_thread.get(tid,{}).get('delegated') is True
            self.entries={};self.watches={};self.dirty=set();self.fd=-1;self.next_poll=0;self.due=None
            if sys.platform.startswith('linux'):
                try:
                    import ctypes
                    self.libc=ctypes.CDLL(None,use_errno=True)
                    self.fd=self.libc.inotify_init1(os.O_NONBLOCK|os.O_CLOEXEC)
                except (OSError,AttributeError):pass
        def sync(self,paths,now,interval):
            desired={}
            for tid,(raw,expiry) in list(paths.items())[:64]:
                if expiry<now or not delegation_uuid(tid) or not isinstance(raw,str) or len(raw)>4096:continue
                try:
                    path=pathlib.Path(raw).resolve();path.relative_to((self.root/'sessions').resolve())
                    if path.suffix!='.jsonl' or rollout_thread(path.stem)!=tid.lower():continue
                    desired[tid]=path
                except (ValueError,OSError):continue
            for tid in list(self.entries):
                if tid not in desired or self.entries[tid]['path']!=desired[tid]:
                    self.entries.pop(tid);self.dirty.discard(tid)
                    for wd,value in list(self.watches.items()):
                        if value==tid:
                            self.watches.pop(wd)
                            if self.fd>=0:self.libc.inotify_rm_watch(self.fd,wd)
            for tid,path in desired.items():
                if tid in self.entries:continue
                self.entries[tid]={'path':path,'cursor':None};self.dirty.add(tid)
                if self.fd>=0:
                    wd=self.libc.inotify_add_watch(self.fd,os.fsencode(path),0x2|0x8|0x400|0x800)
                    if wd>=0:self.watches[wd]=tid
            if self.dirty and self.due is None:self.due=now+interval
        def reschedule(self,now,interval,flush=False):
            if flush:self.dirty.update(self.entries)
            if self.dirty:self.due=now if flush else min(self.due if self.due is not None else now+interval,now+interval)
        def drain(self,now,interval):
            for _ in range(8):
                try:data=os.read(self.fd,65536)
                except BlockingIOError:break
                if not data:break
                offset=0
                while offset+16<=len(data):
                    wd,mask,_,length=struct.unpack_from('iIII',data,offset);offset+=16+length
                    if mask&0x4000:self.dirty.update(self.entries)
                    tid=self.watches.get(wd)
                    if tid:
                        self.dirty.add(tid)
                        if mask&(0x400|0x800|0x8000):
                            self.watches.pop(wd,None);self.entries.pop(tid,None)
            if self.dirty and self.due is None:self.due=now+interval
        def read(self,now,interval):
            # Fallback stat checks concern at most 64 known files, never a glob.
            if now>=self.next_poll:
                self.next_poll=now+(30 if self.fd>=0 and len(self.watches)==len(self.entries) else 2)
                for tid,entry in self.entries.items():
                    try:
                        stat=entry['path'].stat();old=entry['cursor']
                        if old is None or old[:2]!=(stat.st_ino,stat.st_size):self.dirty.add(tid)
                    except OSError:pass
                if self.dirty and self.due is None:self.due=now+interval
            if self.due is None or now<self.due:return
            pending=self.dirty;self.dirty=set();self.due=None
            for tid in pending:
                entry=self.entries.get(tid)
                if entry is None:continue
                try:
                    stat=entry['path'].stat();old=entry['cursor'];reset=old is None or old[0]!=stat.st_ino or old[1]>stat.st_size
                    cut=bool(old and reset)
                    previous=entry.pop('verified',None) if reset else None
                    offset=0 if reset else old[1];fragment=b'' if reset else old[2]
                    budget=512*1024 if reset else 128*1024;gap=stat.st_size-offset>budget;records=[]
                    with self.open_log(entry['path']) as f:
                        attrs=os.fstat(f.fileno())
                        if (attrs.st_dev,attrs.st_ino)!=(stat.st_dev,stat.st_ino):continue
                        if gap:
                            meta=self.seed_header(f,tid)
                            if meta:records.append(meta)
                            seed=anchor(f,stat.st_size,tid)
                            if seed:records.append(seed)
                            offset=max(0,stat.st_size-budget);fragment=b'';reset=True
                        prelude=len(records);f.seek(offset);data=f.read(budget);fragment+=data;offset+=len(data)
                    if gap:
                        _,sep,fragment=fragment.partition(b'\n')
                        if not sep:fragment=b''
                    start=offset-len(fragment)
                    fragment=log_lines(records,fragment,offset)
                    end=offset-len(fragment)
                    if any(r['type']=='session_meta' and delegation_uuid(r['payload'].get('id'))==tid for r in records):
                        entry['verified']=True
                    if len(fragment)>1024*1024:fragment=b''
                    entry['cursor']=(stat.st_ino,offset,fragment)
                    if self.private_thread(tid) or any(r['type']=='session_meta' and r['payload'].get('id','').lower()==tid and r['payload'].get('delegated') is True for r in records):
                        entry['delegated']=True
                    if entry.get('delegated'):
                        projected=[delegated_record(r) for r in records]
                        prelude=sum(r is not None for r in projected[:prelude])
                        records=[r for r in projected if r is not None]
                    row=dict(threadId=tid,reset=reset,partial=gap,preludeCount=prelude,records=records)
                    if history_enabled and entry.get('verified'):
                        entry['path'].relative_to(self.root.resolve()/'sessions')
                        log_range(row,tid,attrs,start,end,cut)
                    if history_enabled and previous and not entry.get('verified'):row['lostThread']=tid
                    if records or 'lostThread' in row or 'generation' in row and (end>start or cut):
                        for part in log_parts(row,self.limit):
                            self.publish({'kind':'performance','sessions':[part]})
                    if offset<stat.st_size:self.dirty.add(tid)
                except (OSError,ValueError,RuntimeError,RecursionError):continue
            if self.dirty:self.due=now+interval
        def close(self):
            if self.fd>=0:os.close(self.fd);self.fd=-1
    """#
}
