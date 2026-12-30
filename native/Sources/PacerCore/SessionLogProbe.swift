import Foundation

enum SessionLogProbe {
    // Only sanitized lifecycle and counters leave the remote host.
    // Included in the WSL Claude helper as well as both SSH programs.
    static let historyFields = #"""
    import hashlib, os, re, stat
    def owned_root(root):
        if root:
            try:
                real=root.resolve();a=real.stat()
                if stat.S_ISDIR(a.st_mode) and a.st_uid==os.getuid():
                    return hashlib.sha256(os.fsencode(real)+b'\0'+str((a.st_dev,a.st_ino)).encode()).hexdigest()
            except (ValueError,OSError,RuntimeError):pass
    def tool_name(raw):
        if isinstance(raw,str) and re.fullmatch(r'[A-Za-z0-9_.:\[\]-]{1,128}',raw):return raw
    class SecondRead:
        # Reads again what this host wrote since a moment: the time in which
        # nobody listened. Only History takes it, in turns with the live reader.
        BLOCK=512*1024;LINE=8*1024*1024;TOTAL=2*1024*1024*1024
        def __init__(self,kind,request,since):
            self.since=since;self.complete=True;self.begun=False
            self.prefix='{"kind":"%s","id":%d,"final":'%(kind,request)
            self.frames=self.read()
        def step(self,until,send):
            # Sends what is ready until then. False once the last frame is out.
            self.begun=True
            try:
                for frame in self.frames:
                    if frame:send(frame)
                    if time.monotonic()>=until:return True
            except Exception:self.complete=False
            send(self.prefix+'true,"complete":%s,"records":[]}'%('true' if self.complete else 'false'))
            return False
        def window(self,handle,limit):
            # Records are appended in time order. Starts a block before the last
            # one that begins earlier, for the turn and the parents of its records.
            low=0;high=limit//self.BLOCK
            while low<high:
                middle=(low+high+1)//2;at=self.time_after(handle,middle*self.BLOCK,limit)
                if at is not None and at<self.since:low=middle
                else:high=middle-1
            start=max(0,low-1)*self.BLOCK;first=self.time_after(handle,start,limit)
            return None if first is None else (start,limit,first)
        def time_after(self,handle,offset,limit):
            handle.seek(offset)
            if offset:handle.readline(self.LINE)
            while handle.tell()<limit:
                try:value=json.loads(handle.readline(self.LINE))
                except (ValueError,UnicodeError):continue
                at=self.time(value.get('timestamp')) if isinstance(value,dict) else None
                if at is not None:return at
            return None
    """#
    static let projection = historyFields + "\n" + CodexSessionOrigin.python + "\n" + #"""
    import base64, datetime, hashlib, json, math, os, pathlib, re, stat, sys, time, unicodedata, uuid
    history_enabled=sys.argv[-1:] == ['history-v1']
    def history_root(root):
        if history_enabled:return owned_root(root)
    def folder_leaf(raw):
        if not isinstance(raw,str) or not raw.startswith('/'):return None
        leaf=raw.rstrip('/').rsplit('/',1)[-1]
        if leaf not in ('','.','..') and len(leaf.encode())<=240 and not any(c in '@\\' or unicodedata.category(c) in ('Cc','Cf') for c in leaf):return leaf
    def usage_fields(usage,fields):
        if history_enabled:fields+=('input_tokens','cached_input_tokens','cache_write_input_tokens','total_tokens')
        return {k:usage[k] for k in fields if type(usage.get(k)) is int and 0<=usage[k]<=10**12}
    # datetime.fromisoformat is unavailable on Python 3.6 SSH hosts. Parse
    # the log's ISO timestamp identically on every supported interpreter.
    timestamp_pattern=re.compile(r'^(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:?\d{2})?$')
    def timestamp_ms(value):
        if not isinstance(value,str) or len(value)>80:return None
        match=timestamp_pattern.fullmatch(value)
        if not match:return None
        try:
            parts=match.groups();zone=parts[7];tz=None
            if zone=='Z':tz=datetime.timezone.utc
            elif zone:
                offset=zone[1:].replace(':','');hours=int(offset[:2]);minutes=int(offset[2:])
                if hours>23 or minutes>59:return None
                tz=datetime.timezone(datetime.timedelta(minutes=(hours*60+minutes)*(1 if zone[0]=='+' else -1)))
            micros=int(((parts[6] or '')+'000000')[:6])
            return datetime.datetime(*(int(part) for part in parts[:6]),microsecond=micros,tzinfo=tz).timestamp()*1000
        except (ValueError,TypeError,OverflowError,OSError):return None
    def parent_thread(meta):
        source=meta.get('source');sub=(source.get('subAgent',source.get('subagent')) if isinstance(source,dict) else None)
        spawn=sub.get('thread_spawn',sub.get('threadSpawn')) if isinstance(sub,dict) else None
        raw=meta.get('parentThreadId',meta.get('parent_thread_id'))
        if raw is None and isinstance(spawn,dict):raw=spawn.get('parent_thread_id',spawn.get('parentThreadId'))
        try:
            return str(uuid.UUID(raw)) if isinstance(raw,str) and len(raw)==36 else None
        except (ValueError,AttributeError):return None
    def progress_id(value):
        return value if isinstance(value,str) and re.fullmatch(r'[A-Za-z0-9_.:-]{1,256}',value) else None
    def progress_arguments(value):
        if isinstance(value,str) and len(value)<=128:
            try:value=json.loads(value)
            except (ValueError,TypeError):return None
        if not isinstance(value,dict) or set(value)!={'percent'}:return None
        percent=value['percent']
        return percent if type(percent) is int and 0<=percent<=100 else None
    def progress_tool(name,namespace):
        return name=='mcp__pacer_progress__report_progress' and namespace in (None,'') or name=='report_progress' and namespace in ('mcp__pacer_progress','pacer_progress')
    def progress_item(item):
        return isinstance(item,dict) and item.get('type') in ('McpToolCall','mcpToolCall','mcp_tool_call') and item.get('server')=='pacer_progress' and item.get('tool')=='report_progress'
    # The bare receipt, and the current reply that also asks for the next report (ProgressPrompt.acknowledgement).
    ACKS=('pacer-progress:accepted','pacer-progress:accepted. Report again as soon as you make more progress.')
    def progress_ack(value):
        if isinstance(value,str):return value in ACKS
        if not isinstance(value,list) or len(value) not in (1,2) or not isinstance(value[-1],dict):return False
        if len(value)==2:
            first=value[0];prefix=first.get('text') if isinstance(first,dict) and first.get('type')=='input_text' else None
            if not isinstance(prefix,str) or len(prefix)>128 or not prefix.startswith('Wall time: ') or not prefix.endswith('\nOutput:'):return False
        return value[-1].get('type') in ('input_text','text') and value[-1].get('text') in ACKS
    def progress_item_value(item):
        if not progress_item(item) or item.get('status') not in ('completed','Completed'):return None
        result=item.get('result')
        if not isinstance(result,dict) or result.get('isError') is True or result.get('is_error') is True or not progress_ack(result.get('content')):return None
        return progress_arguments(item.get('arguments'))
    def goal_fields(goal):
        if not isinstance(goal,dict) or goal.get('status') not in ('active','paused','blocked','usageLimited','budgetLimited','complete'):return None
        created=goal.get('createdAt');updated=goal.get('updatedAt')
        if type(created) not in (int,float) or type(updated) not in (int,float) or not 0<=created<=updated<=10000000000:return None
        return {'status':goal['status'],'createdAt':created,'updatedAt':updated}
    def service_tier(settings):
        tier=settings.get('service_tier') if isinstance(settings,dict) else None
        if history_enabled and tier in ('default','priority','fast','ultrafast'):return tier
    def sanitize(o):
        outer, p = o.get('type'), o.get('payload', {})
        if not isinstance(p, dict): return None
        if history_enabled and (not isinstance(o.get('timestamp'),str) or not timestamp_pattern.fullmatch(o['timestamp'])):return None
        kind = p.get('type'); q = {}
        if outer == 'session_meta':
            classification=codex_origin(p.get('originator'),p.get('cwd'))
            if classification:q.update(classification)
            parent=parent_thread(p)
            if parent and parent!=p.get('id'):q['parent_thread_id']=parent
            leaf=folder_leaf(p.get('cwd'))
            if leaf:q['project']=leaf
            for k in ('id','thread_source'):
                if isinstance(p.get(k),str): q[k] = p[k][:2048]
            source = p.get('source')
            if isinstance(source,str): q['source'] = source[:80]
            elif isinstance(source,dict):
                sub=source.get('subagent',source.get('subAgent'))
                role=sub.get('other') if isinstance(sub,dict) else None
                if sub=='review' or isinstance(sub,dict) and 'review' in sub:q['source']={'subagent':'review'}
                elif isinstance(role,str):q['source']={'subagent':{'other':role[:80]}}
                elif q.get('parent_thread_id') and isinstance(sub,dict):
                    spawn=sub.get('thread_spawn',sub.get('threadSpawn'))
                    if isinstance(spawn,dict):
                        display={}
                        for key in ('agent_role',):
                            word=spawn.get(key,p.get(key))
                            if isinstance(word,str) and len(word.encode('utf-8','replace'))<=48 and re.fullmatch(r'[\w-]+',word):display[key]=word
                        path=spawn.get('agent_path',p.get('agent_path'))
                        leaf=path.rsplit('/',1)[-1] if isinstance(path,str) else None
                        if leaf and re.fullmatch(r'[a-z0-9_]{1,64}',leaf):display['agent_path']=leaf
                        q['source']={'subagent':{'thread_spawn':display}}
        elif outer == 'compacted':
            if 'turn_id' in p:
                turn=progress_id(p['turn_id'])
                if not turn:return None
                q['turn_id']=turn
        elif outer == 'turn_context':
            for k in ('turn_id','model'):
                if isinstance(p.get(k),str): q[k] = p[k][:256]
            if 'effort' in p: q['effort'] = p['effort'][:32] if isinstance(p['effort'],str) else None
            root=progress_id(p.get('root_turn_id'))
            if root:q['root_turn_id']=root
        elif outer == 'event_msg' and kind == 'item_completed':
            item=p.get('item') or {}
            if isinstance(item,dict) and item.get('type') == 'ContextCompaction':
                turn=progress_id(p.get('turn_id'));thread=progress_id(p.get('thread_id'))
                if not turn or not thread:return None
                q={'type':kind,'thread_id':thread,'turn_id':turn,'item':{'type':'ContextCompaction'}}
                start=p.get('started_at_ms')
                if type(start) is int and 0<start<=2**63-1:q['started_at_ms']=start
                return {'timestamp':str(o.get('timestamp',''))[:80], 'type':outer,'payload':q}
            if progress_item(item):
                percent=progress_item_value(item);tid=progress_id(p.get('thread_id'));turn=progress_id(p.get('turn_id'))
                if percent is None or not tid or not turn:return None
                return {'timestamp':str(o.get('timestamp',''))[:80], 'type':outer,
                        'payload':{'type':'pacer_progress','thread_id':tid,'turn_id':turn,'percent':percent}}
            if not isinstance(item,dict) or item.get('type') not in ('AgentMessage','Reasoning','agentMessage','reasoning'):return None
            present=False
            for k in ('text','summary_text','summary','content'):
                value=item.get(k)
                if isinstance(value,str) and value:present=True
                if isinstance(value,list):
                    present=present or any((isinstance(x,str) and bool(x)) or (isinstance(x,dict) and isinstance(x.get('text'),str) and bool(x['text'])) for x in value[:64])
            stamp=p.get('completed_at_ms' if item['type'].lower()=='reasoning' else 'started_at_ms')
            if not present or not isinstance(stamp,(int,float)) or isinstance(stamp,bool) or not math.isfinite(stamp) or stamp<=0:return None
            q={'type':kind,'first_output_at_ms':stamp}
            for k in ('thread_id','turn_id'):
                if not isinstance(p.get(k),str) or not p[k] or len(p[k])>256:return None
                q[k]=p[k]
        elif outer == 'event_msg' and kind in ('task_started','task_complete','turn_aborted','token_count','thread_settings_applied'):
            q['type'] = kind
            if isinstance(p.get('turn_id'),str): q['turn_id'] = p['turn_id'][:256]
            if kind == 'task_started':
                attribution=p.get('turn_attribution');root=progress_id(p.get('root_turn_id'))
                if not root and isinstance(attribution,dict):root=progress_id(attribution.get('root_turn_id'))
                if root:q['root_turn_id']=root
            if kind == 'thread_settings_applied':
                if 'thread_id' not in p:return None
                tier=service_tier(p.get('thread_settings'))
                if tier:q['thread_settings']={'service_tier':tier}
            if kind == 'task_complete':
                error=p.get('error')
                if isinstance(error,dict) and isinstance(error.get('message'),str):q['hasTerminalError']=True
                for k in ('time_to_first_token_ms','duration_ms'):
                    value=p.get(k)
                    if isinstance(value,(int,float)) and not isinstance(value,bool) and 0<=value<=3600000:q[k]=value
            if kind == 'token_count':
                info=p.get('info')
                if isinstance(info,dict):
                    clean={}
                    for key,fields in [('total_token_usage',('output_tokens',)),('last_token_usage',('total_tokens','output_tokens','reasoning_output_tokens'))]:
                        usage=info.get(key)
                        if isinstance(usage,dict):
                            counts=usage_fields(usage,fields)
                            if counts:clean[key]=counts
                    window=info.get('model_context_window')
                    if type(window) is int and 0<window<=10**15:clean['model_context_window']=window
                    if clean:q['info']=clean
        elif outer == 'event_msg' and kind == 'thread_goal_updated':
            goal=goal_fields(p.get('goal'));tid=progress_id(p.get('threadId'))
            if not goal or not tid:return None
            q={'type':kind,'threadId':tid,'goal':goal}
            if p.get('turnId') is not None:
                turn=progress_id(p['turnId'])
                if not turn:return None
                q['turnId']=turn
        elif outer == 'token_usage_record':
            usage=p.get('usage') or {}
            if not isinstance(usage,dict) or type(usage.get('output_tokens')) is not int or not 0<=usage['output_tokens']<=10**12:return None
            for k in ('response_id','thread_id','turn_id'):
                if not isinstance(p.get(k),str) or not p[k] or len(p[k])>256:return None
                q[k]=p[k]
            q['usage']=usage_fields(usage,('output_tokens','reasoning_output_tokens'))
        elif outer == 'response_item' and kind in ('function_call','custom_tool_call','function_call_output','custom_tool_call_output','reasoning','message'):
            if kind == 'message' and p.get('role') != 'assistant': return None
            q['type'] = kind
            name=tool_name(p.get('name'))
            if name and kind in ('function_call','custom_tool_call'):q['name']=name
            for k in ('call_id','role','phase','namespace'):
                if progress_id(p.get(k)):q[k]=p[k]
            if kind=='function_call' and progress_tool(p.get('name'),p.get('namespace')):
                percent=progress_arguments(p.get('arguments'))
                if percent is None and not history_enabled:return None
                q={'type':'pacer_progress_call','call_id':progress_id(p.get('call_id'))}
                if percent is not None:q['percent']=percent
                if history_enabled:q['name']=name
            elif kind=='function_call_output' and progress_ack(p.get('output')):
                q={'type':'pacer_progress_result','call_id':progress_id(p.get('call_id')),'accepted':True}
            if kind in ('function_call','custom_tool_call','function_call_output','custom_tool_call_output'):
                if not progress_id(p.get('call_id')):return None
                metadata=p.get('internal_chat_message_metadata_passthrough')
                for key in ('turn_id','thread_id'):
                    owner=p.get(key,metadata.get(key) if isinstance(metadata,dict) else None)
                    if owner is not None:
                        if not progress_id(owner):return None
                        q[key]=owner
        else: return None
        if 'thread_id' in p and outer in ('turn_context','compacted','event_msg','response_item'):
            try:q['thread_id']=str(uuid.UUID(p['thread_id']))
            except (ValueError,TypeError,AttributeError):return None
        return {'timestamp':str(o.get('timestamp',''))[:80], 'type':outer, 'payload':q}
    def delegation_uuid(v):
        try:return str(uuid.UUID(v)) if isinstance(v,str) and len(v)==36 else None
        except ValueError:return None
    DELEGATION_EFFORTS=('none','minimal','low','medium','high','xhigh','max','ultra')
    def delegation_model(value):
        return isinstance(value,str) and re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,79}(?:/[A-Za-z0-9][A-Za-z0-9_.-]{0,79})?',value)
    def delegated_record(record):
        # Executor rows gain only a folder leaf, tool identifier, compaction
        # discriminator and usage fields when the History consumer is present.
        if not record or timestamp_ms(record.get('timestamp')) is None:return None
        outer=record['type'];p=record['payload'];q={}
        if outer=='session_meta':
            tid=delegation_uuid(p.get('id'))
            if not tid:return None
            q={'id':tid,'embedded':True,'ignoredSession':bool(p.get('ignoredSession')),'delegated':True}
            if history_enabled and p.get('project'):q['project']=p['project']
            parent=delegation_uuid(p.get('parent_thread_id'))
            if parent:q['parent_thread_id']=parent
            sub=p.get('source')
            sub=sub.get('subagent') if isinstance(sub,dict) else None
            if sub=='review':q['source']={'subagent':'review'}
            if p.get('thread_source') in ('auto_review','guardian_review','autoreview') or isinstance(sub,dict) and sub.get('other') in ('guardian','autoreview','auto_review'):
                q['thread_source']='auto_review'
        else:
            if history_enabled:
                tier=service_tier(p.get('thread_settings'))
                if tier:q['thread_settings']={'service_tier':tier}
                for k in ('_service_tier','_next_service_tier'):
                    if k in p:q[k]=p[k]
                if tool_name(p.get('name')):q['name']=p['name']
                if p.get('item')=={'type':'ContextCompaction'}:q['item']=p['item']
            # All nested numeric objects below have already passed sanitize().
            for k in ('type','percent','accepted','usage','info','first_output_at_ms','duration_ms','time_to_first_token_ms',
                      'hasTerminalError','first_output_latency_ms'):
                if k in p:q[k]=p[k]
            for k in ('turn_id','root_turn_id','thread_id','response_id','call_id'):
                if k in p:
                    if not progress_id(p[k]):return None
                    q[k]=p[k]
            if outer=='turn_context' or '_model_context' in p:
                ctx=p.get('_model_context',p); model=ctx.get('model');effort=ctx.get('effort')
                display={}
                if delegation_model(model):display['model']=model
                if effort in DELEGATION_EFFORTS:display['effort']=effort
                if '_model_context' in p:q['_model_context']=display
                else:q.update(display)
            if p.get('role')=='assistant':q['role']='assistant'
        value={'timestamp':record['timestamp'],'type':outer,'payload':q}
        if history_enabled and 'pos' in record:value['pos']=record['pos']
        return value
    def parse(line):
        try: return sanitize(json.loads(line))
        except (ValueError,TypeError,AttributeError,OverflowError,RecursionError): return None
    def log_lines(records,fragment,offset):
        pos=offset-len(fragment);lines=fragment.split(b'\n');rest=lines.pop()
        for line in lines:
            pos+=len(line)+1
            value=parse(line) if len(line)<=1<<20 else None
            if value:
                if history_enabled:value['pos']=pos
                records.append(value)
        # No record Pacer reads is this long; what remains of the line parses as nothing.
        return rest if len(rest)<=1<<20 else b''
    def log_range(row,tid,attrs,start,end,cut):
        if history_enabled and delegation_uuid(tid) and attrs.st_uid==os.getuid() and stat.S_ISREG(attrs.st_mode):
            generation=hashlib.sha256(str((attrs.st_dev,attrs.st_ino)).encode()).hexdigest()[:32]
            row.update(threadId=tid,generation=generation,start=start,end=end,cut=cut)
        return row
    def log_parts(row,limit):
        # Keep byte offsets on complete lines, even when projection drops a line.
        records=row['records'];start=row.get('start')
        i=0
        while True:
            j=min(len(records),i+limit)
            while True:
                part=dict(row,records=records[i:j],preludeCount=max(0,row['preludeCount']-i))
                if i:part.update(reset=False,partial=False,cut=False,continuation=True)
                if start is not None:
                    part['start']=start
                    if j<len(records):part.update(end=records[j-1]['pos'],more=True)
                if len(json.dumps(part,separators=(',',':')))<(1<<20)-1024:break
                if j-i<=1:raise ValueError('record bound')
                j=i+(j-i)//2
            yield part
            if j>=len(records):break
            i=j;start=part.get('end')
    def header(f):
        f.seek(0); return parse(f.readline(1024*1024))
    def matching_meta(f,tid=None):
        first=f.readline(1024*1024);f.seek(0,2);size=f.tell()
        f.seek(0);head=f.read(max(len(first),min(size,32768)))
        rows=[first]+head.split(b'\n')[1:-1]
        if size>len(first):
            offset=max(len(first),size-128*1024);f.seek(offset);tail=f.read(128*1024).split(b'\n')
            rows+=tail[1:] if offset>len(first) else tail
        found=None;found_at=None
        for line in rows:
            if b'session_meta' not in line:continue
            value=parse(line)
            if value and value['type']=='session_meta':
                p=value['payload']
                if (tid is None or p.get('id','').lower()==tid.lower()) and (isinstance(p.get('embedded'),bool) or p.get('parent_thread_id')):
                    at=timestamp_ms(value['timestamp'])
                    if found_at is not None and at is not None and at<found_at:continue
                    found=dict(p,embedded=p.get('embedded',False),ignoredSession=p.get('ignoredSession',False),delegated=p.get('delegated',False),_originTimestamp=value['timestamp']);found_at=at
        return found
    # A log met for the first time is read from its last part. What it appends after
    # that is read whole: a skip could hide a turn's start, its ending or its usage.
    def log_budget(reset):return 512*1024 if reset else 8*1024*1024
    def anchor(f,size,thread_id=None):
        # Images and long tool output put a running turn's start tens of MiB back.
        offset, floor, fragment = size, max(0,size-64*1024*1024), b''
        fallback=None;latest_turn=None;first_times={}
        seed=None;later=None;context_tier=None
        def with_tiers(turn,tier):
            if turn and tier:turn['payload']['_service_tier']=tier
            following=tier if later is None else later
            if turn and following:turn['payload']['_next_service_tier']=following
            return turn
        while offset > floor:
            start = max(floor,offset-128*1024); f.seek(start)
            data = f.read(offset-start) + fragment; lines = data.split(b'\n')
            for line in reversed(lines[1:] if start else lines):
                if len(line)>1024*1024:continue
                if history_enabled and b'thread_settings_applied' in line:
                    v=parse(line)
                    if v and v['payload'].get('type')=='thread_settings_applied' and v['payload'].get('thread_id')==thread_id:
                        tier=v['payload'].get('thread_settings',{}).get('service_tier','')
                        if seed:return with_tiers(seed,tier)
                        if fallback and context_tier is None:context_tier=tier
                        if later is None:later=tier
                        continue
                if not seed and (b'turn_context' in line or b'task_started' in line or b'item_completed' in line):
                    v = parse(line)
                    if not v or not v['payload'].get('turn_id'):continue
                    p=v['payload'];turn=p['turn_id']
                    if p.get('type')=='item_completed' and 'first_output_at_ms' in p and p.get('thread_id')==thread_id:
                        reported=timestamp_ms(v['timestamp'])
                        if reported is None or p['first_output_at_ms']>reported:continue
                        if turn in first_times or len(first_times)<64:first_times[turn]=min(first_times.get(turn,p['first_output_at_ms']),p['first_output_at_ms'])
                    elif v['type']=='turn_context' and fallback is None:fallback=v;latest_turn=turn
                    elif p.get('type')=='task_started' and (latest_turn is None or latest_turn==turn):
                        context=(fallback or {}).get('payload') or {}
                        if context.get('turn_id')==turn and isinstance(context.get('model'),str):
                            p['_model_context']={k:context[k] for k in ('model','effort') if k in context}
                        if turn in first_times:
                            began=timestamp_ms(v['timestamp'])
                            if began is not None:
                                elapsed=first_times[turn]-began
                                if 0<=elapsed<=3600000:p['first_output_latency_ms']=elapsed
                        if not history_enabled:return v
                        # Keep the prelude to two records, even when the tier changed during the turn.
                        seed=v
            fragment = lines[0] if len(lines[0]) <= 1024*1024 else b''; offset=start
        return with_tiers(seed or fallback,None if seed else context_tier)
    """#
    static let library = projection + "\n" + #"""
    import sqlite3
    home = pathlib.Path(base64.b64decode(sys.argv[1]).decode()).expanduser()
    cursors = {}
    headers = {}
    titles = {}
    def rollout_origin(path,tid=None):
        try:
            path=pathlib.Path(path).resolve()
            if not str(path).startswith(str((home/'sessions').resolve())+'/') or path.suffix!='.jsonl':return None
            with path.open('rb') as f:return matching_meta(f,tid)
        except (OSError,ValueError,TypeError):return None
    origin_by_thread={}
    def saved_thread_origin(tid,seen=None):
        seen=set() if seen is None else seen
        if tid in seen or len(seen)>=64:return None
        seen.add(tid)
        for candidate in candidates():
            if rollout_thread(candidate.stem)!=tid.lower():continue
            record=rollout_origin(candidate,tid)
            if record is None:continue
            classification={k:record[k] for k in ('embedded','ignoredSession','delegated')}
            parent=parent_thread(record)
            inherited=saved_thread_origin(parent,seen) if parent else None
            if inherited is not None:classification=inherited
            origin_by_thread[tid]=classification
            if len(origin_by_thread)>1024:origin_by_thread.pop(next(iter(origin_by_thread)))
            return classification
        return origin_by_thread.get(tid)
    def thread_origin(thread):
        tid=thread.get('id')
        record=None
        classification=codex_origin(thread.get('originator'),thread.get('cwd'))
        if isinstance(thread.get('path'),str):
            record=rollout_origin(thread['path'],tid)
            if record is not None:classification={k:record[k] for k in ('embedded','ignoredSession','delegated')}
        parent=parent_thread(thread) or parent_thread(record or {})
        inherited=saved_thread_origin(parent) if parent else None
        if inherited is not None:classification=inherited
        if isinstance(tid,str) and classification is not None:
            origin_by_thread[tid]=classification
            if len(origin_by_thread)>1024:origin_by_thread.pop(next(iter(origin_by_thread)))
        return classification
    def candidates():
        paths = set(cursors)
        titles.clear()
        for dbfile in sorted((p for p in home.glob('state_*.sqlite') if p.stem[6:].isdigit()), key=lambda p:int(p.stem[6:]), reverse=True):
            try:
                db = sqlite3.connect('file:'+str(dbfile)+'?mode=ro', uri=True, timeout=.05)
                cols = {r[1] for r in db.execute('pragma table_info(threads)')}
                order = next((c for c in ('recency_at_ms','updated_at_ms','updated_at','created_at') if c in cols),'rowid')
                filters=['rollout_path IS NOT NULL']
                if 'archived' in cols: filters.append('archived=0')
                if 'thread_source' in cols: filters.append("COALESCE(thread_source,'') NOT IN ('guardian_review','auto_review','autoreview')")
                if 'model' in cols: filters.append("COALESCE(model,'') NOT LIKE 'codex-auto-review%'")
                if 'rollout_path' in cols:
                    title_col = "COALESCE(NULLIF(TRIM(name),''),title)" if 'name' in cols and 'title' in cols else ('name' if 'name' in cols else ('title' if 'title' in cols else 'NULL'))
                    for row in db.execute('SELECT rollout_path,'+title_col+' FROM threads WHERE '+' AND '.join(filters)+' ORDER BY '+order+' DESC LIMIT 128'):
                        p=pathlib.Path(row[0])
                        if str(p).startswith(str(home/'sessions')+'/'): paths.add(p); titles[p]=row[1][:240] if isinstance(row[1],str) else None
                db.close(); break
            except (sqlite3.Error,OSError,ValueError): continue
        today = datetime.datetime.now()
        for delta in (0,1): paths.update((home/'sessions'/(today-datetime.timedelta(days=delta)).strftime('%Y/%m/%d')).glob('*.jsonl'))
        existing=[]
        for p in paths:
            try: existing.append((p,p.stat().st_mtime))
            except OSError: pass
        selected=[p for p,_ in sorted(existing,key=lambda r:r[1],reverse=True)[:128]]
        for p in list(headers):
            if p not in selected: del headers[p]
        return selected
    def review_log(q):
        source=q.get('source')
        sub=source.get('subagent',source.get('subAgent')) if isinstance(source,dict) else None
        role=sub.get('other') if isinstance(sub,dict) else None
        return q.get('thread_source') in ('guardian_review','auto_review','autoreview') or sub=='review' or isinstance(sub,dict) and 'review' in sub or role in ('guardian','auto_review','autoreview')
    def snapshot(excluding=()):
        rows=[]; selected=[]
        paths=candidates();parents={}
        # A reverted thread keeps its earlier rollout beside the current one (#259);
        # candidates are newest first, so only the current one reports the thread.
        seen=set();paths=[p for p in paths if not (rollout_thread(p.stem) in seen or seen.add(rollout_thread(p.stem)))]
        # Classify the bounded candidate set before spending reader/watch slots,
        # including a child that sorts ahead of its excluded parent.
        for p in paths:
            try:
                record=rollout_origin(p,rollout_thread(p.stem))
                if record is not None and isinstance(record.get('id'),str):
                    tid=record['id'];origin_by_thread[tid]={k:record[k] for k in ('embedded','ignoredSession','delegated')}
                    if record.get('parent_thread_id'):parents[tid]=record['parent_thread_id']
            except OSError:pass
        for _ in range(64):
            changed=False
            for tid,parent in parents.items():
                if parent in origin_by_thread and origin_by_thread.get(tid)!=origin_by_thread[parent]:origin_by_thread[tid]=origin_by_thread[parent];changed=True
            if not changed:break
        while len(origin_by_thread)>1024:origin_by_thread.pop(next(iter(origin_by_thread)))
        for p in paths:
            if len(selected)>=32: break
            if rollout_thread(p.stem) in excluding:
                selected.append(p);continue
            try:
                stat=p.stat()
                with p.open('rb') as f:
                    old=cursors.get(p)
                    cached=headers.get(p)
                    truncated=old and old[1]>stat.st_size
                    meta=cached[1] if cached and cached[1] and cached[0]==stat.st_ino and not truncated else header(f)
                    headers[p]=(stat.st_ino,meta)
                    file_thread=rollout_thread(p.stem)
                    if history_enabled and not delegation_uuid(file_thread):continue
                    if meta and meta['payload'].get('id','').lower()!=file_thread:
                        actual=rollout_origin(p,file_thread)
                        if actual:meta={'type':'session_meta','timestamp':actual.pop('_originTimestamp'),'payload':actual}
                    if meta:
                        q=meta['payload']
                        latest=rollout_origin(p,q.get('id'))
                        if latest is not None:
                            q.update({k:latest[k] for k in ('embedded','ignoredSession','delegated')})
                            meta['timestamp']=latest['_originTimestamp']
                        classification=origin_by_thread.get(q.get('id'))
                        if classification:q.update(classification)
                        if isinstance(q.get('id'),str) and isinstance(q.get('embedded'),bool):origin_by_thread[q['id']]={k:q[k] for k in ('embedded','ignoredSession','delegated')}
                        if q.get('ignoredSession') is True or review_log(q):continue
                    selected.append(p); old=cursors.get(p); reset=old is None or old[0]!=stat.st_ino or old[1]>stat.st_size
                    offset=0 if reset else old[1]; fragment=b'' if reset else old[2]
                    budget=log_budget(reset); gap=stat.st_size-offset>budget
                    thread=(meta.get('payload')or{}).get('id') if meta else None
                    records=[]
                    cut=bool(old and reset)
                    if reset or gap:
                        if meta: records.append(meta)
                        seed=anchor(f,stat.st_size,thread)
                        if seed: records.append(seed)
                        offset=max(0,stat.st_size-budget); fragment=b''; reset=True
                    prelude_count=len(records)
                    f.seek(offset); data=f.read(budget); fragment+=data; offset+=len(data)
                    if gap:
                        _,sep,fragment=fragment.partition(b'\n')
                        if not sep: fragment=b''
                    start=offset-len(fragment)
                    fragment=log_lines(records,fragment,offset)
                    end=offset-len(fragment)
                    cursors[p]=(stat.st_ino,offset,fragment,meta)
                    delegated=origin_by_thread.get(file_thread,{}).get('delegated') is True or bool(meta and meta['payload'].get('delegated'))
                    if delegated:
                        projection=[delegated_record(r) for r in records]
                        prelude_count=sum(r is not None for r in projection[:prelude_count])
                        records=[r for r in projection if r is not None]
                    row={'id':file_thread if delegated or history_enabled else p.name,'title':None if delegated else titles.get(p),'reset':reset,'partial':gap,'preludeCount':prelude_count,'records':records}
                    verified=meta and meta['type']=='session_meta' and delegation_uuid(thread)==file_thread
                    if history_enabled and cut and not verified and old[3] and delegation_uuid(old[3]['payload'].get('id'))==file_thread:
                        row['lostThread']=file_thread
                    # The folder itself may be a link to another disk.
                    if history_enabled and verified and (home/'sessions').resolve() in p.resolve().parents:
                        attrs=os.fstat(f.fileno())
                        if (attrs.st_dev,attrs.st_ino)==(stat.st_dev,stat.st_ino):
                            log_range(row,file_thread,attrs,start,end,cut)
                    rows.append(row)
            except (OSError,ValueError,RuntimeError): continue
        for p in list(cursors):
            if p not in selected: del cursors[p]
        return {'sessions':rows}
    """#
}
