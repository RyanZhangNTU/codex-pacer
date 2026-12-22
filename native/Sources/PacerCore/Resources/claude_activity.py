"""Pacer-owned, read-only Claude activity transport (Python 3.6+).

No prompts, messages, tool arguments/output, account data or absolute paths are
emitted. The owner's stdin EOF stops watches/listener without a heartbeat wait.
"""
import base64, datetime, heapq, json, math, os, pathlib, re, select, socket, stat, struct, sys, time

MAX_FRAME = 1024 * 1024
# The most one append, or one line of it, may hold (ClaudeActivityReader).
MAX_BACKLOG = 8 * 1024 * 1024
ID = re.compile(r'^[A-Za-z0-9][A-Za-z0-9._-]{0,255}$')
# Stands in for the owner of a record whose parent has not been read yet.
PENDING_OWNER = 'pacer-pending-owner'

def ident(value):
    if not isinstance(value, str) or not ID.fullmatch(value): return None
    import uuid
    try: return str(uuid.UUID(value))
    except ValueError: return value

AGENT_TOOLS = ('Agent', 'Skill', 'SendMessage')
# Calls with which a subagent hands its result back, the second in a Workflow.
HANDBACK_TOOLS = ('SubagentHandback', 'StructuredOutput')

def agent_status(response):
    # A forked Skill such as /code-review runs in a sub-agent and reports
    # 'forked'; 'background' marks a launch whose outcome arrives later.
    status = response.get('status')
    if status == 'forked': return 'async_launched' if response.get('background') is True else 'completed' if response.get('success') is True else None
    return status if status in ('completed', 'async_launched') else None

def agent_launch(response):
    # A SendMessage that revives a stopped agent has no status: it names the
    # agent in revivedAgentId, usually also resumedAgentId. The revived run
    # works in the background; its notification names this SendMessage call.
    status = agent_status(response)
    if status: return ident(response.get('agentId')), status
    if 'status' in response or response.get('success') is not True: return None, None
    return ident(response.get('revivedAgentId', response.get('resumedAgentId'))), 'async_launched'

def number(value):
    return value if isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value) else None

def stamp(value):
    if not isinstance(value, str) or len(value) > 80: return None
    # datetime.fromisoformat is absent in Python 3.6.
    value = value.replace('Z', '+0000')
    if len(value) >= 6 and value[-3] == ':' and value[-6] in '+-': value = value[:-3] + value[-2:]
    for fmt in ('%Y-%m-%dT%H:%M:%S.%f%z', '%Y-%m-%dT%H:%M:%S%z'):
        try: return datetime.datetime.strptime(value, fmt).timestamp()
        except ValueError: pass
    return None

def transcript(raw, owner, parent=None, prompt=None):
    try: value = json.loads(raw)
    except (ValueError, UnicodeError): return []
    return transcript_record(value, owner, parent, prompt)

def agent_notification(text):
    if not isinstance(text,str) or len(text.encode('utf-8'))>65536 or not text.startswith('<task-notification>\n') or not text.endswith('\n</task-notification>') or '<!' in text or '<?' in text:return None
    remaining=[text[len('<task-notification>\n'):]]
    def field(name):
        start='<'+name+'>';end='</'+name+'>'
        if not remaining[0].startswith(start):return None
        index=remaining[0].find(end)
        if index<0:return None
        value=remaining[0][len(start):index]
        if '<' in value or '>' in value or re.search('[\x00-\x1f\x7f-\x9f]',value):return None
        tail=remaining[0][index+len(end):]
        if not tail.startswith('\n'):return None
        remaining[0]=tail[1:];return value
    agent=ident(field('task-id'));item=ident(field('tool-use-id'))
    if not agent or not item:return None
    if remaining[0].startswith('<task-type>') and field('task-type')!='local_agent':return None
    if remaining[0].startswith('<output-file>') and field('output-file') is None:return None
    status=field('status')
    if status not in ('completed','failed','killed') or not remaining[0].startswith('<summary>'):return None
    end=remaining[0].find('</summary>')
    if end<0:return None
    summary=remaining[0][len('<summary>'):end];tail=remaining[0][end+len('</summary>'):]
    if '<' in summary or '>' in summary or not tail.endswith('\n</task-notification>'):return None
    report=tail[:-len('\n</task-notification>')]
    if '</task-notification>' in report:return None
    return agent,item,status

# Keep the projected fields only on the deferred, owned copy. The live
# unowned copy still carries display and observed-rate evidence as before.
HISTORY_FIELDS = ('historyModel','input','read','write','write5m','write1h','speed','historyTool','isBackground','historyEnd','agentId','trigger')
def strip_history(row):
    if row['kind'] in ('modelBlock','toolStart','toolEnd','compactBoundary'):
        for key in HISTORY_FIELDS:row.pop(key,None)

def project_usage(row,model,usage):
    creation=usage.get('cache_creation',{})
    if not isinstance(creation,dict):return
    counts=dict(input=usage.get('input_tokens'),read=usage.get('cache_read_input_tokens',0),write=usage.get('cache_creation_input_tokens',0))
    for key,field in (('ephemeral_5m_input_tokens','write5m'),('ephemeral_1h_input_tokens','write1h')):
        if key in creation:counts[field]=creation[key]
    if not all(type(n) is int and 0<=n<=10**12 for n in counts.values()):return
    if counts.get('write5m',0)+counts.get('write1h',0)>counts['write']:return
    row.update(counts,historyModel=model)
    if usage.get('speed') in ('fast','standard'):row['speed']=usage['speed']

def unowned_rows(owned):
    # Generated prompts keep their own UUID but still carry unknown ownership.
    # Reply-box endings are emitted for owned turns alone.
    rows=[]
    for row in owned:
        if row.get('kind')=='prompt':rows.append(dict(row,unownedTurn=True))
        elif row.get('promptId')!=PENDING_OWNER:rows.append(row)
        elif not row.get('awaitsReply'):
            row=dict(row,unownedTurn=True);del row['promptId']
            strip_history(row)
            rows.append(row)
    return rows

def transcript_record(value, owner, parent=None, prompt=None, failures_only=False, at=None, history=False):
    # The tailer shares this one decoded line with its ID-only parent context.
    # No parsed record is stored on a cursor; only IDs enter its context.
    if not isinstance(value, dict): return []
    session = ident(value.get('sessionId',owner))
    if session != (parent or owner): return []
    agent=ident(value.get('agentId')) if parent else None
    if parent and 'agentId' in value and agent is None:return []
    if agent and agent not in (owner,'agent-'+owner):return []
    if value.get('type')=='custom-title' and isinstance(value.get('customTitle'),str):
        return [{'origin':'transcript','sessionId':owner,'at':time.time(),'kind':'metadata','title':value['customTitle'][:240]}]
    if at is None:at = stamp(value.get('timestamp'))
    if at is None: return []
    if value.get('serverClassifierRequest') is True:return []
    base = {'origin': 'transcript', 'sessionId': owner, 'at': at}
    owned_prompt=ident(value.get('promptId')) or prompt
    if owned_prompt:base['promptId']=owned_prompt
    else:base['unownedTurn']=True
    if parent: base['parentId'] = parent
    cwd = value.get('cwd')
    if isinstance(cwd, str) and len(cwd) < 4096: base['project'] = os.path.basename(cwd.rstrip('/'))[:240]
    message = value.get('message'); message = message if isinstance(message, dict) else {}
    meta = dict(base, kind='metadata')
    model = message.get('model')
    # `<synthetic>` marks locally generated records, not the working model.
    if isinstance(model, str) and not model.startswith('<'):
        meta['model'] = model[:256]
        effort = value.get('perTurnEffort') if isinstance(value.get('perTurnEffort'), str) else value.get('effort')
        if isinstance(effort, str): meta['effort'] = effort[:32]
    title = value.get('sessionTitle')
    if isinstance(title, str): meta['title'] = title[:240]
    entry = value.get('entrypoint')
    if isinstance(entry, str): meta['embedded'] = entry.startswith('sdk-')
    rows = [meta]; starts = []; ends = []; failed = set(); model_kinds = set()
    content = message.get('content')
    kind = value.get('type')
    # The parent chain may still be pending. Only its resolved form can
    # carry history fields over the wire.
    history = history and owned_prompt and 'sessionId' in value and (
        agent is not None if parent else 'agentId' not in value and value.get('isSidechain',False) is False)
    if history and 'promptId' in value and not ident(value['promptId']):history=False
    if (agent is not None if parent else value.get('isSidechain') is not True):
        usage=message.get('usage')
        if kind=='assistant' and 'model' in meta and isinstance(usage,dict) and 'input_tokens' in usage and 'output_tokens' in usage:
            counts=[usage.get(key,0) for key in ('input_tokens','cache_creation_input_tokens','cache_read_input_tokens','output_tokens')]
            if all(type(n) is int and 0<=n for n in counts) and sum(counts)<=2**63-1:meta['contextUsed']=sum(counts)
        if kind=='system' and value.get('subtype')=='compact_boundary':
            boundary=dict(base,kind='compactBoundary')
            counts=value.get('compactMetadata')
            if isinstance(counts,dict):
                for key,out in [('postTokens','contextUsed'),('preTokens','preTokens')]:
                    n=counts.get(key)
                    if type(n) is int and 0<=n<=2**63-1:boundary[out]=n
                # A precomputed summary is installed later, so only a live auto
                # compaction's count shows where Claude compacts.
                if counts.get('trigger')=='auto' and counts.get('precomputed') is not True:boundary['autoCompact']=True
                if history and counts.get('trigger') in ('auto','manual'):boundary['trigger']=counts['trigger']
            if history and agent:boundary['agentId']=owner
            rows.insert(0,boundary)
    origin=value.get('origin');origin=origin if isinstance(origin,dict) else {}
    human=origin.get('kind')=='human' and origin.get('producer')!='session-task'
    legacy='origin' not in value and 'promptSource' not in value and 'turnOrigin' not in value
    # A prompt given to `claude -p` or through the Agent SDK. Wakes, task
    # notifications and system turns carry other origins.
    sdk='origin' not in value and value.get('promptSource')=='sdk' and value.get('turnOrigin')=='sdk'
    if kind=='user' and message.get('role')=='user' and origin.get('kind')=='task-notification' and origin.get('producer')=='session-task' and ('runId' not in origin or ident(origin['runId'])) and value.get('turnOrigin')!='human':
        text=content if isinstance(content,str) else content[0].get('text') if isinstance(content,list) and len(content)==1 and isinstance(content[0],dict) and content[0].get('type')=='text' else None
        notification=agent_notification(text)
        return [dict(base,kind='agentNotification',agentId=notification[0],itemId=notification[1],agentStatus=notification[2])] if notification else []
    # While its chat is mid-turn, Claude Code delivers a background agent's
    # notification as a queued attachment inside the running turn instead of a
    # user record. The notification text is the same. A subagent gets the ones
    # for the agents it launched or revived in its own file.
    attachment=value.get('attachment') if isinstance(value.get('attachment'),dict) else None
    if kind=='attachment' and attachment and attachment.get('type')=='queued_command' and attachment.get('commandMode')=='task-notification':
        source=attachment.get('origin')
        if source is not None and not (isinstance(source,dict) and source.get('kind')=='task-notification' and source.get('producer')=='session-task'):return []
        notification=agent_notification(attachment.get('prompt'))
        return [dict(base,kind='agentNotification',agentId=notification[0],itemId=notification[1],agentStatus=notification[2])] if notification else []
    if kind=='user' and not human and not legacy and not sdk:return []
    if kind=='user' and 'origin' not in value and 'promptSource' not in value and 'turnOrigin' not in value and value.get('isMeta') is not False and value.get('isSynthetic') is not False and ident(value.get('promptId')) and isinstance(content,list) and len(content)==1:
        marker=content[0]
        if isinstance(marker,dict) and marker.get('type')=='text' and marker.get('text') in ('[Request interrupted by user]','[Request interrupted by user for tool use]'):
            rows.append(dict(base,kind='interrupt',promptId=ident(value['promptId']),engineInterrupt=True));return rows
    background=set()
    if isinstance(content, list):
        for item in content[:128]:
            if not isinstance(item, dict): continue
            block_kind = item.get('type')
            if block_kind == 'tool_use' and ident(item.get('id')):
                tool=ident(item['id']);starts.append((tool,item.get('name')))
                if history and isinstance(item.get('input'),dict) and item['input'].get('run_in_background') is True:background.add(tool)
            elif block_kind == 'tool_result' and ident(item.get('tool_use_id')):
                ends.append(ident(item['tool_use_id']))
                if parent and item.get('is_error') is True: failed.add(ident(item['tool_use_id']))
            elif block_kind in ('text', 'thinking'): model_kinds.add(block_kind)
    if kind == 'user' and not ends and not value.get('isMeta') and not value.get('isSynthetic'):
        prompt = ident(value.get('promptId')) or ident(value.get('uuid'))
        if prompt:
            row=dict(base,kind='prompt',promptId=prompt)
            if sdk:row['sdkPrompt']=True
            rows.append(row)
    for item in ends:
        row=dict(base,kind='toolEnd',itemId=item)
        if item in failed:row['failed']=True
        if history and kind=='user':
            row['historyEnd']=True
            if agent:row['agentId']=owner
        rows.append(row)
    response=value.get('toolUseResult')
    child,status=agent_launch(response) if isinstance(response,dict) else (None,None)
    if kind=='user' and len(ends)==1 and status:
        if child and child!=owner:rows.append(dict(base,kind='agentResult',itemId=ends[0],agentId=child,agentStatus=status))
    # Claude Desktop's next-step box ends the turn from its tool result; only
    # the engine's boolean is read, never the box's text.
    mcp=value.get('mcpMeta');mcp=mcp.get('_meta') if isinstance(mcp,dict) else None
    if kind=='user' and len(ends)==1 and owned_prompt and isinstance(mcp,dict) and mcp.get('claude/endTurn') is True:rows.append(dict(base,kind='stopVerified',itemId=ends[0],awaitsReply=True))
    if kind == 'assistant':
        item = ident(value.get('uuid')) or ident(message.get('id')) or 'assistant'
        request=ident(value.get('requestId')) or ident(message.get('id'));message_id=ident(message.get('id'));usage=message.get('usage',{});usage=usage if isinstance(usage,dict) else {};output=usage.get('output_tokens')
        if request and message_id and isinstance(output,int) and not isinstance(output,bool) and 0<output<=1000000000000:
            row=dict(base,kind='modelBlock',requestId=request,messageId=message_id,outputTokens=output,toolIds=[item for item,_ in starts])
            # Claude Code knows a response's stop reason only after it ends.
            stop=message.get('stop_reason',value.get('stop_reason'))
            if isinstance(stop,str) and stop:row['terminal']=True
            if history and tool_name(model):
                project_usage(row,model,usage)
                if agent and 'historyModel' in row:row['agentId']=owner
            rows.append(row)
        for model_kind in sorted(model_kinds): rows.append(dict(base, kind='thinking' if model_kind == 'thinking' else 'response', itemId=item))
        for item, name in starts:
            row=dict(base, kind='toolStart', itemId=item, attention='input' if name == 'AskUserQuestion' else 'approval' if name == 'ExitPlanMode' else 'none')
            if name in AGENT_TOOLS:row['agentTool']=True
            if parent and name in HANDBACK_TOOLS:row['handback']=True
            if history and 'model' in meta and tool_name(name):
                row.update(historyTool=name,isBackground=item in background)
                if agent:row['agentId']=owner
            rows.append(row)
        if message.get('stop_reason', value.get('stop_reason')) in ('end_turn', 'stop_sequence', 'refusal'):
            # A request that failed for good ends the turn with a generated error reply.
            rows.append(dict(base, kind='stopRequested', apiError=True) if value.get('isApiErrorMessage') is True else dict(base, kind='stopRequested'))
    if kind == 'result' and value.get('subtype') in ('success', 'error_during_execution', 'error_max_turns', 'interrupted'):
        subtype = value['subtype']; rows.append(dict(base, kind='stop' if subtype == 'success' else 'interrupt' if subtype == 'interrupted' else 'failure'))
    # A blocking Stop hook makes Claude go on working, so its errors keep the turn
    # open. A hook that only failed (a missing script, a crash) does not.
    errors=value.get('hookErrors')
    if kind=='system' and value.get('subtype')=='stop_hook_summary':
        verified=value.get('preventedContinuation') is False and (errors==[] or (failures_only and isinstance(errors,list))) and value.get('hookAdditionalContext')==[]
        rows.append(dict(base,kind='stopVerified' if verified else 'stopUnconfirmed'))
    elif kind=='attachment':
        error=stop_hook_error(value)
        if error and error[1]:rows.append(dict(base,kind='stopUnconfirmed'))
    return rows

def time_reply(value,at,rows,cursor):
    # The app times a finished conversation's replies the same way: from the
    # last input, or the end of the reply before, to the reply's last block.
    if value.get('type') in ('user','attachment','system'):
        if rows or ident(value.get('sessionId',cursor['session']))==(cursor['parent'] or cursor['session']):cursor['input']=at
        return
    for row in rows:
        if row['kind']!='modelBlock':continue
        ended=cursor.get('ended',0)
        if row['requestId']!=cursor.get('reply'):cursor.update(reply=row['requestId'],sent=cursor['input'] and max(cursor['input'],ended))
        if cursor['sent'] and cursor['sent']<at>=ended:row['sentAt']=cursor['sent']
        cursor['ended']=max(at,ended)

def stop_hook_error(value):
    # The Stop hook error attachment written before its stop summary: the stop's
    # tool-use ID, and whether the hook blocked the stop or only failed.
    attachment=value.get('attachment') if isinstance(value,dict) and value.get('type')=='attachment' else None
    if not isinstance(attachment,dict) or attachment.get('hookEvent')!='Stop':return None
    stop=ident(attachment.get('toolUseID'))
    if not stop:return None
    if attachment.get('type')=='hook_blocking_error':return stop,True
    if attachment.get('type')=='hook_non_blocking_error':return stop,False
    return None

def cost_checkpoint(value,cursor,file_ended_at=None):
    if cursor['parent'] or not isinstance(value,dict) or value.get('type')!='cost-state':return []
    if ident(value.get('sessionId'))!=cursor['session']:return []
    at=cursor.get('latestStamp')
    if at is None:return []
    row={'origin':'transcript','kind':'costCheckpoint','sessionId':cursor['session'],'at':at}
    if file_ended_at is not None:row['fileEndedAt']=file_ended_at
    if cursor.get('registered'):row['registered']=True
    if cursor.get('registrationEndedAt') is not None:row['registrationEndedAt']=cursor['registrationEndedAt']
    return [row]

def note_stop_hook_error(cursor,value):
    error=stop_hook_error(value)
    if not error:return
    stops=cursor.setdefault('stopHookErrors',{});order=cursor.setdefault('stopHookOrder',[])
    if error[0] not in stops:
        order.append(error[0])
        if len(order)>16:stops.pop(order.pop(0),None)
    blocked,failures=stops.get(error[0],(False,0))
    stops[error[0]]=(True,failures) if error[1] else (blocked,failures+1)

def stop_hook_failures_only(cursor,value):
    # Every error of this stop summary is a Stop hook that failed without blocking.
    if not isinstance(value,dict) or value.get('subtype')!='stop_hook_summary':return False
    stop=ident(value.get('toolUseID'));errors=value.get('hookErrors')
    entry=(cursor.get('stopHookErrors') or {}).get(stop) if stop else None
    return bool(entry) and not entry[0] and isinstance(errors,list) and 0<len(errors)<=entry[1]

ALLOWED_RECORD = {'kind','origin','sessionId','promptId','parentId','itemId','at','project','title','model','effort','attention','agentId','parentAgentId','agentTool','agentStatus','requestId','messageId','toolIds','startedAt','outputTokens','durationMs','ttftMs','firstContentMs','partial','index','displayTurnId','hasText','promptOwned','engineInterrupt','typedInterruptMarker','unownedTurn','embedded','progress','background','wakeups','wake','agents','compactWindow'}
KINDS = {'preCompact','postCompact','metadata','prompt','toolStart','toolEnd','thinking','response','responseDelta','modelBlock','agentResult','agentNotification','approval','input','attentionCleared','stop','stopVerified','stopRequested','failure','interrupt','subagentStart','subagentStop','unavailable','request','progress','waiting'}

def sanitized(raw):
    try: value = json.loads(raw)
    except (ValueError, UnicodeError): return []
    if not isinstance(value, dict) or value.get('kind') not in KINDS or not ident(value.get('sessionId')) or number(value.get('at')) is None: return []
    out = {k:v for k,v in value.items() if k in ALLOWED_RECORD}
    if out['kind']=='request':out['origin']='hook'
    for key in ('sessionId','promptId','parentId','itemId','agentId','parentAgentId','requestId','messageId','displayTurnId'):
        if key in out:
            valid = ident(out[key])
            if valid: out[key] = valid
            else: out.pop(key)
    for key in ('project','title','model','effort'):
        if key in out:
            if isinstance(out[key], str): out[key] = out[key][:256]
            else: out.pop(key)
    if 'agentTool' in out and out['agentTool'] is not True:out.pop('agentTool')
    if 'promptOwned' in out and out['promptOwned'] is not True:out.pop('promptOwned')
    if 'embedded' in out and not isinstance(out['embedded'], bool):out.pop('embedded')
    if 'agentStatus' in out and out['agentStatus'] not in ('completed','async_launched','failed','killed'):out.pop('agentStatus')
    # The progress ring's rows: a whole-number estimate, the kinds of background
    # work a stopped turn waits for (never their descriptions) and a wake flag.
    if 'progress' in out and (type(out['progress']) is not int or not 0<=out['progress']<=100):out.pop('progress')
    if out['kind']=='progress' and 'progress' not in out:return []
    if 'background' in out:
        kinds=out['background']
        if isinstance(kinds,list) and all(isinstance(k,str) for k in kinds):out['background']=[k[:24] for k in kinds[:16]]
        else:out.pop('background')
    if 'wakeups' in out and (type(out['wakeups']) is not int or not 0<=out['wakeups']<=16):out.pop('wakeups')
    # How many agents a main-thread Stop still lists in flight; only a count.
    if 'agents' in out and (type(out['agents']) is not int or not 0<=out['agents']<=64 or out['kind']!='stopRequested' or 'parentId' in out):out.pop('agents')
    if 'wake' in out and out['wake'] is not True:out.pop('wake')
    # Where the main conversation auto-compacts: switches and sizes only.
    if 'compactWindow' in out:
        window=compact_window(out['compactWindow'])
        if window is None or out['kind']!='metadata' or 'parentId' in out:out.pop('compactWindow')
        else:out['compactWindow']=window
    return [out]

def compact_window(value):
    if not isinstance(value,dict):return None
    def size(raw):return raw if raw=='auto' or (type(raw) is int and 100000<=raw<=10**8) else None
    out={key:True for key in ('off','no1m','pct') if value.get(key) is True}
    if type(value.get('env')) is int and size(value['env']) is not None:out['env']=value['env']
    if size(value.get('default')) is not None:out['default']=value['default']
    models=value.get('models')
    if isinstance(models,dict):
        kept={k:v for k,v in list(models.items())[:32] if isinstance(k,str) and len(k)<=128 and size(v) is not None}
        if kept:out['models']=kept
    return out

OTEL_ATTRS = {'session.id','prompt.id','llm_request.context','agent_id','parent_agent_id','request_id','gen_ai.response.id','output_tokens','duration_ms','ttft_ms','first_content_ms','model','gen_ai.request.model','success'}
OTEL_VALUE_FIELDS = {'stringValue','intValue','doubleValue','boolValue','arrayValue','kvlistValue','bytesValue'}
OTEL_DECIMAL = re.compile(r'^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\Z')

class OTLPFailure(ValueError):
    def __init__(self,status):self.status=status

def otel_scalar(value):
    if not isinstance(value,dict):return None,None
    keys=OTEL_VALUE_FIELDS.intersection(value)
    if len(keys)!=1:return None,None
    key=next(iter(keys));return key,value[key]

def otel_integer(value,minimum,maximum):
    import decimal
    if isinstance(value,bool):return None
    if isinstance(value,str):
        if len(value)>128 or not OTEL_DECIMAL.fullmatch(value):return None
        try:value=decimal.Decimal(value)
        except decimal.InvalidOperation:return None
    if not isinstance(value,(int,decimal.Decimal)):return None
    try:
        if isinstance(value,decimal.Decimal) and not value.is_finite():return None
        if not minimum<=value<=maximum or value!=int(value):return None
        return int(value)
    except (ValueError,OverflowError,decimal.InvalidOperation):return None

def otel_number(value):
    import decimal
    kind,raw=otel_scalar(value)
    if kind=='intValue':
        result=otel_integer(raw,-9223372036854775808,9223372036854775807)
        return float(result) if result is not None else None
    if kind!='doubleValue' or isinstance(raw,bool):return None
    if isinstance(raw,str) and (len(raw)>64 or not OTEL_DECIMAL.fullmatch(raw)):return None
    if not isinstance(raw,(str,int,float,decimal.Decimal)):return None
    try:result=float(raw)
    except (ValueError,OverflowError):return None
    return result if math.isfinite(result) else None

def otel_string(value):
    kind,raw=otel_scalar(value)
    return raw if kind=='stringValue' and isinstance(raw,str) else None

def otel_identifier(value):
    raw=otel_string(value)
    return ident(raw) if isinstance(raw,str) and ID.fullmatch(raw) else None

def attributes(rows):
    out = {}
    if rows is None:return out
    if not isinstance(rows,list) or len(rows)>256:raise OTLPFailure(400)
    for item in rows:
        if not isinstance(item,dict):raise OTLPFailure(400)
        key=item.get('key')
        if isinstance(key,str) and key in OTEL_ATTRS and 'value' in item:out[key]=item['value']
    return out

def otlp_records(raw):
    import decimal
    if len(raw)>MAX_FRAME:raise OTLPFailure(413)
    def parsed_number(text):
        if len(text)>128:raise OTLPFailure(400)
        try:return decimal.Decimal(text)
        except decimal.InvalidOperation:raise OTLPFailure(400)
    def invalid_constant(text):raise OTLPFailure(400)
    try:value=json.loads(raw,parse_int=parsed_number,parse_float=parsed_number,parse_constant=invalid_constant)
    except (ValueError,UnicodeError,RecursionError):raise OTLPFailure(400)
    # Match native JSON validation, including skipped private strings.
    pending=[(value,0)]
    while pending:
        item,depth=pending.pop()
        if depth>128:raise OTLPFailure(400)
        if isinstance(item,str) and re.search('[\ud800-\udfff]',item):raise OTLPFailure(400)
        if isinstance(item,dict):
            pending.extend((v,depth+1) for v in item.values());pending.extend((key,depth) for key in item)
        elif isinstance(item,list):pending.extend((v,depth+1) for v in item)
    if not isinstance(value,dict):raise OTLPFailure(400)
    result = [];span_count=0
    resources=value.get('resourceSpans',[])
    if not isinstance(resources,list) or len(resources)>64:raise OTLPFailure(400)
    for resource in resources:
        if not isinstance(resource,dict):raise OTLPFailure(400)
        common=resource.get('resource',{})
        if not isinstance(common,dict):raise OTLPFailure(400)
        base=attributes(common.get('attributes'))
        scopes=resource.get('scopeSpans',[])
        if not isinstance(scopes,list) or len(scopes)>128:raise OTLPFailure(400)
        for scope in scopes:
            if not isinstance(scope,dict):raise OTLPFailure(400)
            spans=scope.get('spans',[])
            if not isinstance(spans,list) or len(spans)>512:raise OTLPFailure(400)
            for span in spans:
                span_count+=1
                if span_count>512 or not isinstance(span,dict):raise OTLPFailure(400)
                if span.get('name') != 'claude_code.llm_request': continue
                a = dict(base); a.update(attributes(span.get('attributes')))
                status=span.get('status');status={} if status is None else status
                if not isinstance(status,dict):continue
                code=status.get('code')
                if code is not None and (isinstance(code,str) or otel_integer(code,0,1) is None):continue
                success=None
                if 'success' in a:
                    kind,success=otel_scalar(a['success'])
                    if kind=='stringValue' and isinstance(success,str) and success.lower() in ('true','false'):success=success.lower()=='true'
                    elif kind!='boolValue' or not isinstance(success,bool):continue
                    if success is not True:continue
                session,prompt=otel_identifier(a.get('session.id')),otel_identifier(a.get('prompt.id'))
                if 'prompt.id' in a and not prompt:continue
                # Current Claude Code omits prompt.id on request spans. A main-conversation
                # request binds to the session's current turn; a subagent's request names
                # its agent and binds only to that already observed child's turn.
                if not prompt and otel_string(a.get('llm_request.context'))!='interaction' and not otel_identifier(a.get('agent_id')):continue
                request=otel_identifier(a.get('request_id') if 'request_id' in a else a.get('gen_ai.response.id'))
                start=otel_integer(span.get('startTimeUnixNano'),1,18446744073709551615)
                end=otel_integer(span.get('endTimeUnixNano'),1,18446744073709551615)
                output=otel_number(a.get('output_tokens'));duration=otel_number(a.get('duration_ms'))
                if not session or not request or start is None or end is None or end<=start or duration is None or not 10<=duration<=3600000 or output is None or not 0<output<=1000000000000 or output!=int(output):continue
                row = {'kind':'request','sessionId':session,'requestId':request,'at':end/1e9,'startedAt':start/1e9,'outputTokens':int(output),'durationMs':duration}
                if prompt:row['promptId']=prompt
                for key, target in (('agent_id','agentId'),('parent_agent_id','parentAgentId')):
                    agent=otel_identifier(a.get(key))
                    if agent:row[target]=agent
                for key, target in (('ttft_ms','ttftMs'),('first_content_ms','firstContentMs')):
                    metric=otel_number(a.get(key))
                    if metric is not None and 0<=metric<=duration:row[target]=metric
                model=otel_string(a.get('model') if 'model' in a else a.get('gen_ai.request.model'))
                if isinstance(model,str) and re.fullmatch('[A-Za-z0-9._:-]{1,128}',model):row['model']=model
                if success is True:row['success']=True
                result.append(row)
    return result

def otlp_request_header(raw):
    if len(raw)+4>16384:raise OTLPFailure(431)
    try:
        lines=raw.decode('utf-8').split('\r\n');first=lines.pop(0).split(' ');fields={}
        if len(first)!=3 or first[2] not in ('HTTP/1.0','HTTP/1.1'):raise OTLPFailure(400)
        if first[0]!='POST':raise OTLPFailure(405)
        if first[1]!='/v1/traces':raise OTLPFailure(404)
        for line in lines:
            if not line or line[0] in ' \t' or ':' not in line:raise OTLPFailure(400)
            name,value=line.split(':',1);name=name.lower()
            if not name:raise OTLPFailure(400)
            if name not in ('content-length','content-type','content-encoding','transfer-encoding'):continue
            if name in fields:raise OTLPFailure(400)
            fields[name]=value.strip()
        if 'transfer-encoding' in fields:raise OTLPFailure(400)
        encoding=fields.get('content-encoding','identity').lower()
        if encoding not in ('identity','gzip') or fields.get('content-type','').split(';')[0].strip().lower()!='application/json':raise OTLPFailure(415)
        if 'content-length' not in fields:raise OTLPFailure(411)
        length=fields['content-length']
        if not re.fullmatch('[0-9]{1,8}',length):raise OTLPFailure(400)
        length=int(length)
        if not 0<length<=MAX_FRAME:raise OTLPFailure(413)
        return length,encoding
    except OTLPFailure:raise
    except (ValueError,UnicodeError):raise OTLPFailure(400)

def otlp_decoded_body(raw,encoding):
    if not 0<len(raw)<=MAX_FRAME:raise OTLPFailure(413)
    if encoding=='identity':return raw
    if encoding!='gzip':raise OTLPFailure(415)
    try:
        import zlib
        decoder=zlib.decompressobj(16+zlib.MAX_WBITS)
        value=decoder.decompress(raw,MAX_FRAME+1)
        if len(value)>MAX_FRAME:raise OTLPFailure(413)
        if not decoder.eof or decoder.unused_data or decoder.unconsumed_tail or not value:raise OTLPFailure(400)
        return value
    except ImportError:raise OTLPFailure(415)
    except zlib.error:raise OTLPFailure(400)

def otlp_respond(stream,status):
    reasons={200:'OK',400:'Bad Request',404:'Not Found',405:'Method Not Allowed',408:'Request Timeout',411:'Length Required',413:'Content Too Large',415:'Unsupported Media Type',431:'Request Header Fields Too Large'}
    try:stream.send(('HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}'%(status,reasons[status])).encode())
    except OSError:pass

class Tailer:
    history = False
    @staticmethod
    def reset_transcript_context(cursor):
        for key in ('context', 'contextOrder', 'latestPrompt', 'deferred', 'awaiting', 'released', 'stopHookErrors', 'stopHookOrder', 'latestStamp'):
            cursor.pop(key, None)

    def __init__(self, home):
        self.home = home; self.cursors = {}; self.watches = {}; self.dirty = set(); self.fd = -1; self.scans = 0
        self.retained = set()
        if sys.platform.startswith('linux'):
            try:
                import ctypes
                self.libc = ctypes.CDLL(None, use_errno=True); self.fd = self.libc.inotify_init1(os.O_NONBLOCK | os.O_CLOEXEC)
            except (OSError, AttributeError): pass
    def entries(self, path, directories=False):
        try:
            with os.scandir(str(path)) as items:
                for item in items:
                    if item.name.startswith('.'): continue
                    try:
                        if directories and item.is_dir(follow_symlinks=False):
                            yield pathlib.Path(item.path), None
                        elif not directories and item.name.endswith('.jsonl'):
                            info = item.stat(follow_symlinks=False)
                            if stat.S_ISREG(info.st_mode):
                                yield pathlib.Path(item.path), info.st_mtime_ns
                    except OSError: pass
        except OSError: pass
    def subagent_label(self, file, cursor):
        # Claude Code describes each subagent beside its transcript: its type and its launch's short description.
        meta = file.with_name(file.stem + '.meta.json'); stamp = self.modified(meta)
        if not stamp or cursor.get('metaStamp') == stamp: return
        cursor['metaStamp'] = stamp
        try:
            if meta.stat().st_size > 16384: return
            value = json.loads(meta.read_text(encoding='utf-8'))
        except (OSError, ValueError): return
        def clean(text, limit):
            return ' '.join(text.split())[:limit] if isinstance(text, str) and text.strip() else None
        kind = clean(value.get('agentType'), 48) if isinstance(value, dict) else None
        if kind == 'general-purpose': kind = None
        summary = clean(value.get('description'), 120) if isinstance(value, dict) else None
        row = {'origin':'transcript','kind':'metadata','sessionId':cursor['session'],'parentId':cursor['parent'],'at':stamp,'subagentMeta':True}
        if kind: row['agentType'] = kind
        if summary: row['description'] = summary
        cursor['metaRow'] = row
        self.dirty.add(file)
    def modified(self, path):
        try: return path.stat().st_mtime
        except OSError: return 0
    def registrations(self):
        import uuid
        cache=getattr(self,'registration_cache',{})
        updated={}
        try:
            with os.scandir(str(self.home/'sessions')) as entries:
                for entry in entries:
                    if not re.fullmatch(r'[1-9][0-9]{0,9}\.json',entry.name):continue
                    if len(updated)>=256 or not entry.is_file(follow_symlinks=False):return None
                    info=entry.stat(follow_symlinks=False)
                    if info.st_size>65536:return None
                    signature=(info.st_ino,info.st_size,info.st_mtime_ns)
                    prior=cache.get(entry.name)
                    if prior and prior[0]==signature:updated[entry.name]=prior;continue
                    with open(entry.path,'rb') as handle:record=json.loads(handle.read(65537))
                    if not isinstance(record,dict) or record.get('pid')!=int(entry.name[:-5]):return None
                    updated[entry.name]=(signature,str(uuid.UUID(record['sessionId'])))
        except (OSError,ValueError,TypeError,KeyError,AttributeError):return None
        self.registration_cache=updated
        return set(row[1] for row in updated.values())
    def discover(self):
        self.scans += 1
        root = self.home/'projects'
        projects = []
        for project, _ in self.entries(root, directories=True):
            transcripts = [(file, stamp, session, None, False) for file, stamp in self.entries(project)
                           for session in [ident(file.stem)] if session]
            transcripts.sort(key=lambda row: row[1], reverse=True)
            projects.append((transcripts[0][1] if transcripts else 0, project, transcripts))
        projects.sort(key=lambda row: row[0], reverse=True)

        def agents(folder, session):
            return [(file, stamp, aid, session, False) for file, stamp in self.entries(folder)
                    if file.stem.startswith('agent-') for aid in [ident(file.stem[6:])] if aid]

        candidates = {}
        run_dirs = {}
        for i, (_, project, transcripts) in enumerate(projects):
            pinned = [row for row in transcripts if row[2] in self.retained]
            recent = [row for row in transcripts if row[2] not in self.retained] if i < 64 else []
            for row in pinned + recent[:max(0, 256-len(pinned))]:
                file, _, session, _, _ = row
                candidates[file] = row
                folder = project/session/'subagents'
                runs = [(run, agents(run, session)) for run, _ in self.entries(folder/'workflows', directories=True)]
                recent_runs = sorted((run for run in runs if run[1]), key=lambda run: max(row[1] for row in run[1]), reverse=True)[:16]
                # An empty run may receive its first file without a workflows event.
                empty_run = max((run for run, rows in runs if not rows), key=self.modified, default=None)
                run_dirs[folder] = (([empty_run] if empty_run else []) + [run for run, _ in recent_runs])[:16]
                children = agents(folder, session) + [agent for _, rows in recent_runs for agent in rows]
                for agent in sorted(children, key=lambda row: row[1], reverse=True)[:64]:
                    candidates[agent[0]] = agent
        # A previously followed Workflow agent can outlive its discovery slot.
        for file, cursor in self.cursors.items():
            if file in candidates or cursor['session'] not in self.retained: continue
            try:
                info = file.lstat()
                if stat.S_ISREG(info.st_mode):
                    candidates[file] = (file, info.st_mtime_ns, cursor['session'], cursor['parent'], cursor['owned'])
            except OSError: pass
        events = self.home/'pacer'/'events.jsonl'
        try:
            info = events.lstat()
            if stat.S_ISREG(info.st_mode): candidates[events] = (events, info.st_mtime_ns, 'hooks', None, True)
        except OSError: pass

        recent = sorted(candidates.values(), key=lambda row: row[1], reverse=True)
        pinned = [row for row in recent if row[4] or row[2] in self.retained]
        selected = pinned + [row for row in recent if not row[4] and row[2] not in self.retained][:max(0, 32-len(pinned))]
        desired = {row[0] for row in selected}
        for file in list(self.cursors):
            if file not in desired: self.cursors.pop(file,None)
        for file, _, session, parent, owned in selected:
            if file not in self.cursors: self.cursors[file] = {'inode':0,'offset':0,'fragment':b'','session':session,'parent':parent,'owned':owned,'historicalEnd':None};self.dirty.add(file)
            if parent: self.subagent_label(file, self.cursors[file])
        registered=self.registrations()
        if registered is not None:
            for file,cursor in self.cursors.items():
                if cursor['parent'] or cursor['owned']:continue
                present=cursor['session'] in registered
                if present==cursor.get('registered',False):continue
                at=time.time()
                cursor['registered']=present;cursor['registrationEndedAt']=None if present else at
                cursor['registrationRow']={'origin':'reader','kind':'registrationStarted' if present else 'registrationEnded','sessionId':cursor['session'],'at':at}
                self.dirty.add(file)
        # Directory watches are shallow. Keep selected roots and watch even a
        # newly created, still-empty run before its first transcript appears.
        directories = [self.home, root, self.home/'pacer'] + [row[1] for row in projects[:1]]
        runs = []
        for file, _, session, parent, owned in selected:
            if owned: continue
            if parent:
                folder = file.parent
                if folder.parent.name == 'workflows': folder = folder.parent.parent
            else:
                folder = file.parent/session/'subagents'
            directories.extend((folder.parent.parent, folder.parent, folder, folder/'workflows', file.parent))
            runs.extend(run_dirs.get(folder, []))
        watches = desired.union(list(dict.fromkeys(p for p in directories+runs if p.is_dir()))[:99])
        if (self.home/'sessions').is_dir():watches.add(self.home/'sessions')
        for wd,path in list(self.watches.items()):
            if path not in watches:
                self.watches.pop(wd,None)
                if self.fd >= 0: self.libc.inotify_rm_watch(self.fd,wd)
        if self.fd >= 0:
            existing = set(self.watches.values())
            for path in watches-existing:
                mask=0x40|0x80|0x100|0x200|0x400|0x800
                if path!=self.home/'sessions':mask|=0x2|0x8
                wd = self.libc.inotify_add_watch(self.fd,os.fsencode(str(path)),mask)
                if wd >= 0: self.watches[wd] = path
    def drain(self):
        discover = False
        for _ in range(8):
            try: data = os.read(self.fd,65536)
            except (BlockingIOError,OSError): break
            if not data: break
            offset = 0
            while offset+16 <= len(data):
                wd,mask,_,length = struct.unpack_from('iIII',data,offset)
                end = offset+16+length
                if end > len(data):
                    self.dirty.update(self.cursors);discover = True;break
                name = data[offset+16:end].split(b'\0',1)[0];offset = end
                path = self.watches.get(wd)
                if mask&0x4000: self.dirty.update(self.cursors);discover = True
                if path in self.cursors: self.dirty.add(path)
                elif path is not None:
                    # Directory notifications duplicate a known file's append.
                    # Only a pure modify/close of that exact cursor skips the
                    # full project inventory. Creation, rotation, deletion and
                    # ambiguous events still reconcile discovery immediately.
                    ordinary = mask != 0 and mask&~(0x2|0x8) == 0
                    child = path/os.fsdecode(name) if name and name not in (b'.',b'..') and b'/' not in name else None
                    known = child in self.cursors
                    if known: self.dirty.add(child)
                    if not ordinary or not known: discover = True
                if mask&(0x400|0x800|0x8000): self.watches.pop(wd,None)
        return discover
    def poll(self):
        for file,cursor in list(self.cursors.items()):
            try:
                s=file.stat()
                if s.st_ino != cursor['inode'] or s.st_size != cursor['offset'] or b'\n' in cursor['fragment']: self.dirty.add(file)
            except OSError: self.cursors.pop(file,None)
    def read(self):
        rows = [];owned_backlog=False
        # Explicit hooks establish the current turn before transcript fallback
        # endings are correlated. Set iteration otherwise changes cold replay
        # semantics, especially for nonhuman engine continuation prompts.
        for file in sorted(self.dirty,key=lambda path:(not self.cursors.get(path,{}).get('owned',False),str(path))):
            cursor=self.cursors.get(file)
            if owned_backlog and cursor is not None and not cursor['owned']:continue
            self.dirty.discard(file)
            if cursor is None: continue
            if 'registrationRow' in cursor:rows.append(cursor.pop('registrationRow'))
            if 'metaRow' in cursor:rows.append(cursor.pop('metaRow'))
            try:
                s=file.stat();reset=s.st_ino!=cursor['inode'] or cursor['offset']>s.st_size
                if reset:
                    self.reset_transcript_context(cursor)
                    cursor.update(inode=s.st_ino,offset=0,fragment=b'',historicalEnd=s.st_size,discardingOversize=False)
                budget=512*1024 if cursor['offset']==0 else 128*1024
                # Large normal attachment appends must drain sequentially;
                # the per-read budget is not an actual missing-data boundary.
                gap=s.st_size-cursor['offset']>(budget if cursor['offset']==0 else MAX_BACKLOG)
                if gap:
                    # A first read skips what came before this connection.
                    before=cursor['offset']==0
                    self.reset_transcript_context(cursor)
                    cursor.update(offset=s.st_size-budget,fragment=b'',discardingOversize=False)
                    if not cursor['owned']:rows.append({'kind':'discontinuity','origin':'reader','sessionId':cursor['session'],'at':time.time(),'historical':before})
                fragment_start=cursor['offset']-len(cursor['fragment'])
                with file.open('rb') as handle: handle.seek(cursor['offset']);data=handle.read(budget)
                cursor['offset']+=len(data);fragment=cursor['fragment']+data
                if gap:
                    dropped,sep,fragment=fragment.partition(b'\n');fragment_start+=len(dropped)+len(sep)
                    if not sep: fragment=b''
                if cursor.get('discardingOversize'):
                    dropped,sep,fragment=fragment.partition(b'\n');fragment_start+=len(dropped)+len(sep)
                    if sep:cursor['discardingOversize']=False
                    else:fragment=b''
                lines=fragment.split(b'\n');fragment=lines.pop()
                rest=lines[512:];lines=lines[:512]
                if rest: fragment=b'\n'.join(rest)+b'\n'+fragment;self.dirty.add(file)
                cursor['fragment']=fragment
                for line in lines:
                    historical=cursor['historicalEnd'] is not None and fragment_start<cursor['historicalEnd'];fragment_start+=len(line)+1
                    if len(line)>MAX_BACKLOG:
                        self.reset_transcript_context(cursor)
                        if not cursor['owned']:rows.append({'kind':'discontinuity','origin':'reader','sessionId':cursor['session'],'at':time.time()})
                        continue
                    if cursor['owned']:rows.extend(dict(row,historical=historical) for row in sanitized(line))
                    else:rows.extend(self.project(line,cursor,historical,s.st_mtime if fragment_start==s.st_size else None))
                if len(cursor['fragment'])>MAX_BACKLOG:
                    self.reset_transcript_context(cursor)
                    cursor.update(fragment=b'',discardingOversize=True)
                    if not cursor['owned']:rows.append({'kind':'discontinuity','origin':'reader','sessionId':cursor['session'],'at':time.time()})
                if cursor['offset']<s.st_size:self.dirty.add(file)
                # Keep both byte/line budgets. Complete owned records must
                # catch up before fallback logs; an unfinished EOF fragment
                # alone must neither starve logs nor create a polling loop.
                if cursor['owned'] and (cursor['offset']<s.st_size or b'\n' in cursor['fragment']):owned_backlog=True
                if cursor['historicalEnd'] is not None and cursor['offset']>=cursor['historicalEnd'] and (not cursor['fragment'] or cursor['offset']-len(cursor['fragment'])>=cursor['historicalEnd']):cursor['historicalEnd']=None
            except OSError:self.cursors.pop(file,None)
        return rows
    def project(self,line,cursor,historical=False,file_ended_at=None):
        try: value=json.loads(line)
        except (ValueError,UnicodeError): return []
        prompt=self.prompt_context_record(value,cursor)
        note_stop_hook_error(cursor,value);only=stop_hook_failures_only(cursor,value)
        at=stamp(value.get('timestamp')) if isinstance(value,dict) else None
        if not cursor['parent'] and at is not None and at<=time.time()+300 and ident(value.get('sessionId',cursor['session']))==cursor['session']:
            cursor['latestStamp']=max(at,cursor.get('latestStamp',at))
        waits=prompt is None and cursor.get('awaiting')
        values=transcript_record(value,cursor['session'],cursor['parent'],PENDING_OWNER if waits else prompt,only,at,self.history)
        if 'input' in cursor and at is not None:time_reply(value,at,values,cursor)
        if waits:owned=values;values=unowned_rows(owned);self.defer_record(cursor,owned,historical)
        else:values=values+cost_checkpoint(value,cursor,file_ended_at)
        # A late parent proves the owner of descendants read before it.
        return [dict(row,historical=historical) for row in values]+cursor.pop('released',[])
    def prompt_context(self,raw,cursor):
        try:value=json.loads(raw)
        except (ValueError,UnicodeError):return None
        return self.prompt_context_record(value,cursor)
    def resolve_owner(self,context,current):
        # Follow links to a proven prompt, the first unread ID or an ownerless
        # root, then compress the walked links onto that answer.
        path=[]
        for _ in range(len(context)+1):
            if not current:
                for walked in path[:-1]:context[walked]=(None,path[-1])
                return None,None
            node=context.get(current)
            if node is None:
                for walked in path:context[walked]=(None,current)
                return None,current
            if node[0]:
                for walked in path:context[walked]=(node[0],context[walked][1])
                return node[0],None
            path.append(current);current=node[1]
        return None,None
    def prompt_context_record(self,value,cursor):
        cursor['awaiting']=None
        if not isinstance(value,dict) or (ident(value.get('sessionId')) or cursor['session'])!=(cursor['parent'] or cursor['session']):return None
        context=cursor.setdefault('context',{});order=cursor.setdefault('contextOrder',[])
        parent=ident(value.get('parentUuid'));prompt=ident(value.get('promptId'));missing=None
        if prompt is None:prompt,missing=self.resolve_owner(context,parent)
        origin=value.get('origin',{})
        if prompt is None and value.get('type')=='user' and isinstance(origin,dict) and origin.get('kind')=='human':prompt=ident(value.get('uuid'))
        node=ident(value.get('uuid'))
        if node:
            # Keep unresolved parent links as well as proven prompt anchors.
            # A repeated record keeps the ownership it already proved.
            if missing==node:missing=None
            if node not in context:order.append(node)
            elif prompt is None:prompt=context[node][0]
            context[node]=(prompt,parent)
            if len(order)>512:context.pop(order.pop(0),None)
            self.settle_deferred(cursor,node,prompt,missing)
        if prompt is None:cursor['awaiting']=missing
        else:cursor['latestPrompt']=prompt
        # A compaction names no prompt and no parent. One that Claude starts by
        # itself belongs to the turn it interrupts, written just before it.
        # /compact is a prompt of its own, often typed long after that turn.
        counts=value.get('compactMetadata')
        if prompt is None and parent is None and value.get('subtype')=='compact_boundary' and isinstance(counts,dict) and counts.get('trigger')=='auto':return cursor.get('latestPrompt')
        return prompt
    def defer_record(self,cursor,values,historical):
        # Hold the owned form until the awaited parent arrives. Metadata
        # already applies without an owner, so only the other rows wait.
        waiting=[row for row in values if row.get('kind')!='metadata']
        if waiting:self.enqueue_deferred(cursor,cursor['awaiting'],[(waiting,historical)])
    def enqueue_deferred(self,cursor,awaiting,entries):
        # At most 16 awaited IDs, each keeping its newest 64 rows.
        deferred=cursor.setdefault('deferred',{})
        if awaiting not in deferred:
            if len(deferred)>=16:deferred.pop(next(iter(deferred)))
            deferred[awaiting]=[0,[]]
        slot=deferred[awaiting]
        for rows,historical in entries:slot[1].append((rows,historical));slot[0]+=len(rows)
        while slot[0]>64 and len(slot[1])>1:slot[0]-=len(slot[1].pop(0)[0])
    def settle_deferred(self,cursor,node,prompt,missing):
        slot=cursor.get('deferred',{}).pop(node,None)
        if slot is None:return
        entries=slot[1]
        if prompt:
            released=cursor.setdefault('released',[])
            for rows,historical in entries:
                for row in rows:
                    row=dict(row,historical=historical)
                    if row.get('promptId')==PENDING_OWNER:row['promptId']=prompt
                    released.append(row)
        elif missing:self.enqueue_deferred(cursor,missing,entries)
    def close(self):
        if self.fd >= 0: os.close(self.fd);self.fd=-1

class CatchUp:
    # Reads again what this host wrote since a moment: the time in which
    # nobody listened. Only History takes it. It has its own cursors, so the
    # live tail and its turn context stay as they are, and it stops where the
    # tail delivers the rest.
    BLOCK=512*1024;TOTAL=2*1024*1024*1024
    # A hook reads its clock only after its interpreter starts, so a
    # subagent's first record can be older than the hook of its start.
    START_SKEW=5
    TURN_STATES={'waiting','stopRequested','stop','failure','interrupt','subagentStop','unavailable'}

    def __init__(self,tailer,request,since):
        self.tailer=tailer;self.since=since;self.complete=True;self.begun=False
        self.prefix='{"kind":"claudeCatchUp","id":%d,"final":'%request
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

    def read(self):
        # All sessions report in the order things happened, so a turn's hooks,
        # its transcript and its subagents fit together again.
        streams=[self.hooks()];found=[];total=0
        for row in self.files():
            if row:found.append(row)
            else:yield None
        for index,(_,file,session,parent) in enumerate(sorted(found,key=lambda row:row[0],reverse=True)):
            yield None
            try:window=self.window(file)
            except OSError:self.complete=False;continue
            if window is None:continue
            total+=window[1]-window[0]
            if total>self.TOTAL:self.complete=False;break
            cursor={'session':session,'parent':parent,'input':None};live=self.tailer.cursors.get(file,{})
            for key in ('registered','registrationEndedAt'):cursor[key]=live.get(key)
            streams.append(self.rows(index+1,file,cursor,*window))
        rows=[]
        for _,_,batch in heapq.merge(*streams):
            rows.extend(batch)
            if len(rows)<512:yield None;continue
            for frame in batch_frames(rows,False,self.prefix):yield frame
            rows=[]
        for frame in batch_frames(rows,False,self.prefix):yield frame

    def files(self):
        # Every transcript written since, not only the latest that the tail follows.
        tailer=self.tailer
        def written(folder,parent=None):
            for file,changed in tailer.entries(folder):
                if changed<self.since*1e9 or parent and not file.stem.startswith('agent-'):continue
                session=ident(file.stem[6:] if parent else file.stem)
                if session:yield changed,file,session,parent
        for project,_ in tailer.entries(tailer.home/'projects',directories=True):
            for row in written(project):yield row
            for folder,_ in tailer.entries(project,directories=True):
                yield None
                session=ident(folder.name);agents=folder/'subagents'
                if not session:continue
                for run in [agents]+[run for run,_ in tailer.entries(agents/'workflows',directories=True)]:
                    for row in written(run,session):yield row

    def limit(self,file):
        # Where the live tail goes on. What it still holds of an unfinished
        # line is new to it, whatever the file's size was at first sight.
        info=file.stat();live=self.tailer.cursors.get(file)
        if live is None or live['inode']!=info.st_ino:return info.st_size
        live['historicalEnd']=None
        return min(info.st_size,live['offset']-len(live['fragment']))

    def window(self,file):
        # Records are appended in time order. Starts a block before the last
        # one that begins earlier, for the turn and the parents of its records.
        limit=self.limit(file);low=0;high=limit//self.BLOCK
        with file.open('rb') as handle:
            while low<high:
                middle=(low+high+1)//2;at=self.time_after(handle,middle*self.BLOCK,limit)
                if at is not None and at<self.since:low=middle
                else:high=middle-1
            start=max(0,low-1)*self.BLOCK;first=self.time_after(handle,start,limit)
        return None if first is None else (start,limit,first)

    def time_after(self,handle,offset,limit):
        handle.seek(offset)
        if offset:handle.readline(MAX_BACKLOG)
        while handle.tell()<limit:
            try:value=json.loads(handle.readline(MAX_BACKLOG))
            except (ValueError,UnicodeError):continue
            at=stamp(value.get('timestamp')) if isinstance(value,dict) else None
            if at is not None:return at
        return None

    def rows(self,index,file,cursor,start,limit,first):
        # Yields a file's rows with their time, which never goes back.
        if start and cursor['parent']:
            # Its head names the turn in which a subagent started.
            head=self.head(file,cursor)
            if head:yield min(head['at'],first),index,[head]
        yield first,index,[]
        at=first;position=start;rest=b'';skipping='line' if start else None
        while position<limit:
            try:
                with file.open('rb') as handle:handle.seek(position);data=handle.read(min(self.BLOCK,limit-position))
            except OSError:data=b''
            if not data:self.complete=False;return
            position+=len(data);data=rest+data;rest=b''
            if skipping:
                _,newline,data=data.partition(b'\n')
                if not newline:continue
                if skipping=='oversize':
                    self.tailer.reset_transcript_context(cursor);cursor['input']=None
                    yield at,index,[{'kind':'discontinuity','origin':'reader','sessionId':cursor['session'],'at':at}]
                skipping=None
            lines=data.split(b'\n');rest=lines.pop()
            for line in lines:
                values=[row for row in self.tailer.project(line,cursor) if self.useful(row,cursor)]
                at=max([at]+[row['at'] for row in values])
                yield at,index,values
            if len(rest)>MAX_BACKLOG:rest=b'';skipping='oversize'

    def head(self,file,cursor):
        cursor=dict(cursor)
        try:
            with file.open('rb') as handle:
                for _ in range(16):
                    for row in self.tailer.project(handle.readline(MAX_BACKLOG),cursor):
                        if row['kind']=='prompt':return row
        except OSError:pass
        return None

    def useful(self,row,cursor):
        # Every record repeats its folder, and a title has no time of its own.
        if row['kind']!='metadata' or 'contextUsed' in row:return True
        folder=row.get('project')
        if folder in (None,cursor.get('folder')):return False
        cursor['folder']=folder;return True

    def hooks(self):
        # Of what is older, only how each session's latest turn stood.
        rows=[];stood={}
        for name in ('events.previous.jsonl','events.jsonl'):
            file=self.tailer.home/'pacer'/name
            try:
                limit=self.limit(file)
                with file.open('rb') as handle:data=handle.read(limit)
            except OSError:continue
            for line in data.split(b'\n'):
                for row in sanitized(line):
                    session=row['sessionId']
                    if row['kind'] in ('progress','responseDelta'):continue
                    if row['at']>=self.since:rows.append(row)
                    elif row['kind'] in ('prompt','subagentStart'):stood[session]=[row]
                    elif row['kind'] in self.TURN_STATES and session in stood:stood[session].append(row)
        for earlier in stood.values():rows.extend(earlier)
        def order(row):return row['at']-(self.START_SKEW if row['kind']=='subagentStart' else 0)
        for row in sorted(rows,key=order):yield order(row),0,[row]

def batch_frames(rows,drained,prefix='{"kind":"claudeBatch","attaching":false,"baselineFinal":'):
    # ensure_ascii makes the character count equal to the wire byte count.
    def frame(final):return prefix+('true' if final else 'false')+',"records":['+','.join(parts)+']}'
    parts=[];size=0
    for row in rows:
        raw=json.dumps(row,separators=(',',':'),ensure_ascii=True)
        if parts and (len(parts)>=512 or size+len(raw)>MAX_FRAME-128):
            yield frame(False);parts=[];size=0
        if len(raw)>MAX_FRAME-128:raise SystemExit(1)
        parts.append(raw);size+=len(raw)+1
    if parts:yield frame(drained)

def main():
    home = pathlib.Path(os.path.expanduser(base64.b64decode(sys.argv[1]).decode()))
    tailer=Tailer(home);clients={};listener=None
    enabled='claude-history-v1' in sys.argv[3:]
    root=None
    try:
        listener=socket.socket();listener.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1);listener.bind(('127.0.0.1',4319));listener.listen(8);listener.setblocking(False)
    except OSError:
        if listener:listener.close()
        listener=None
    def send(raw):
        if len(raw)>=MAX_FRAME:raise SystemExit(1)
        try:sys.stdout.write(raw+'\n');sys.stdout.flush()
        except (BrokenPipeError,OSError):raise SystemExit(0)
    def emit(value):send(json.dumps(value,separators=(',',':'),ensure_ascii=True))
    # A batch published while files are still dirty leaves its read open; an
    # empty drained batch closes it if the rest of the read yields no rows.
    drain={'open':False}
    def publish(rows):
        for raw in batch_frames(rows,not tailer.dirty):send(raw)
        if rows:drain['open']=bool(tailer.dirty)
    try:interval=min(5,max(.1,float(sys.argv[2])))
    except (IndexError,ValueError):interval=5
    delegation=DelegationActivity(home,emit) if 'DelegationActivity' in globals() else None
    pending=[];pending_due=None;catch_up=None
    # Only the first reply of a turn is urgent; later streaming text waits for the batch.
    urgent={'preCompact','postCompact','compactBoundary','costCheckpoint','registrationEnded','prompt','progress','waiting','toolStart','toolEnd','agentResult','agentNotification','approval','input','attentionCleared','stop','stopVerified','failure','interrupt','subagentStart','subagentStop','unavailable'}
    turn_ends={'prompt','stop','stopVerified','failure','interrupt'};replying=set()
    def is_urgent(row):
        kind=row.get('kind');session=row.get('sessionId')
        if kind in turn_ends:replying.discard(session)
        if kind=='responseDelta' and session not in replying:
            if len(replying)>=1024:replying.clear()
            replying.add(session);return True
        return kind in urgent or bool(row.get('historical'))
    def queue_rows(rows):
        nonlocal pending,pending_due
        if not rows:return
        pending.extend(rows)
        if [row for row in rows if is_urgent(row)] or len(pending)>=512:
            publish(pending);pending=[];pending_due=None
        elif pending_due is None:pending_due=time.monotonic()+interval
    def check_root(force=False):
        nonlocal root,pending,pending_due,catch_up
        identity=owned_root(home) if enabled else None
        if not force and identity==root:return
        catch_up=None
        if pending:publish(pending);pending=[];pending_due=None
        # Deferred projections must not cross capability or root boundaries.
        for cursor in tailer.cursors.values():
            for _,entries in cursor.get('deferred',{}).values():
                for values,_ in entries:
                    for row in values:strip_history(row)
        root=identity;tailer.history=bool(root)
        emit(dict(kind='claudeHistory',version=1,root=root,at=int(time.time()*1000)))
    if enabled:check_root(True)
    tailer.discover();publish(tailer.read());next_scan=time.monotonic()+60;next_poll=time.monotonic()+2;heartbeat=0;loops=0;stdin=b''
    try:
        while True:
            now=time.monotonic();loops+=1
            if pending_due is not None and now>=pending_due:publish(pending);pending=[];pending_due=None
            if now>=heartbeat:
                if enabled and loops>1:check_root()
                heartbeat=now+15;emit({'kind':'status','connected':True,'claudeHome':home.is_dir(),'watchingLogs':bool(tailer.cursors),'scans':tailer.scans,'cpuSeconds':time.process_time(),'loopIterations':loops,'telemetry':listener is not None})
            if now>=next_scan:tailer.discover();next_scan=now+60
            if now>=next_poll:tailer.poll();next_poll=now+(30 if tailer.fd>=0 else 2)
            if tailer.dirty:
                if enabled:check_root()
                queue_rows(tailer.read())
            if drain['open'] and not tailer.dirty and not pending:emit({'kind':'claudeBatch','attaching':False,'baselineFinal':True,'records':[]});drain['open']=False
            # It ends where the live tail stands, so that has to know every file first.
            if catch_up and (catch_up.begun or not tailer.dirty) and not catch_up.step(now+.1,send):catch_up=None
            for client,state in list(clients.items()):
                if now>state['deadline']:otlp_respond(client,408);client.close();clients.pop(client,None)
            inputs=[sys.stdin.fileno()]+list(clients)
            if listener:inputs.append(listener)
            if tailer.fd>=0:inputs.append(tailer.fd)
            if delegation:
                sessions={c['session'] for c in tailer.cursors.values()}
                delegation_due=delegation.tick(now,interval,sessions)
                inputs.extend(delegation.descriptors())
            deadlines=[heartbeat,next_scan,next_poll]+[s['deadline'] for s in clients.values()]
            if delegation:deadlines.append(delegation_due)
            if pending_due is not None:deadlines.append(pending_due)
            if tailer.dirty:deadlines.append(now+.1)
            if catch_up:deadlines.append(now)
            timeout=max(0,min(deadlines)-now)
            ready,_,_=select.select(inputs,[],[],timeout)
            for stream in ready:
                if stream==sys.stdin.fileno():
                    data=os.read(stream,65536)
                    if not data:
                        if pending:publish(pending)
                        return
                    stdin+=data
                    if len(stdin)>MAX_FRAME:stdin=b''
                    while b'\n' in stdin:
                        line,stdin=stdin.split(b'\n',1)
                        try:settings=json.loads(line)
                        except ValueError:continue
                        if isinstance(settings,dict):
                            if delegation and type(settings.get('runnerHistory')) is bool:
                                delegation.set_history(settings['runnerHistory'])
                            if type(settings.get('claudeHistory')) is bool:
                                enabled=settings['claudeHistory'];check_root(True)
                            again=settings.get('claudeCatchUp')
                            if root and isinstance(again,dict) and type(again.get('id')) is int and number(again.get('since')) is not None:
                                catch_up=CatchUp(tailer,again['id'],again['since'])
                            retained=settings.get('retainTranscriptIDs')
                            if isinstance(retained,list):
                                tailer.retained={session for value in retained for session in [ident(value)] if session}
                            value=number(settings.get('batchInterval'))
                            if value is not None:interval=min(5,max(.1,value))
                            if delegation and delegation.tail:
                                delegation.tail.reschedule(time.monotonic(),interval,settings.get('flushPending') is True)
                            if settings.get('flushPending'):
                                if pending:publish(pending);pending=[];pending_due=None
                                tailer.poll()
                elif delegation and stream in delegation.descriptors():
                    delegation.ready(stream,time.monotonic(),interval)
                elif tailer.fd>=0 and stream==tailer.fd:
                    if tailer.drain():tailer.discover()
                elif stream is listener:
                    client,_=listener.accept();client.setblocking(False)
                    if len(clients)>=8:client.close()
                    else:clients[client]={'buffer':b'','header':None,'length':0,'deadline':time.monotonic()+5}
                else:
                    state=clients.get(stream)
                    if state is None:continue
                    try:data=stream.recv(65536)
                    except OSError:data=b''
                    if not data:stream.close();clients.pop(stream,None);continue
                    try:
                        state['buffer']+=data
                        if state['header'] is None:
                            if b'\r\n\r\n' in state['buffer']:
                                header,body=state['buffer'].split(b'\r\n\r\n',1)
                                length,encoding=otlp_request_header(header)
                                state.update(header=True,length=length,encoding=encoding,buffer=body)
                            elif len(state['buffer'])>16384:raise OTLPFailure(431)
                        if state['header']:
                            if len(state['buffer'])>state['length']:raise OTLPFailure(400)
                            if len(state['buffer'])==state['length']:
                                body=otlp_decoded_body(state['buffer'],state['encoding'])
                                queue_rows(otlp_records(body));otlp_respond(stream,200)
                                stream.close();clients.pop(stream,None)
                    except OTLPFailure as error:
                        otlp_respond(stream,error.status);stream.close();clients.pop(stream,None)
    finally:
        if delegation:delegation.close()
        tailer.close()
        if listener:listener.close()
        for client in clients:client.close()

if __name__=='__main__':
    try:main()
    except (BrokenPipeError,OSError):pass
