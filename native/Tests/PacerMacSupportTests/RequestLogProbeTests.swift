import XCTest
@testable import PacerCore

final class RequestLogProbeTests: XCTestCase {
    func testBoundedIncrementalTailSplitsRecordsAndRejectsOutsidePathsWithoutForwardingText() throws {
        let home = URL(fileURLWithPath: "/private/tmp/pacer-request-tail-" + String(UUID().uuidString.prefix(8)))
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let child = Process(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-c", RealtimeProbe.library + "\n" + Self.simulation, Data(home.path.utf8).base64EncodedString()]
        child.standardOutput = stdout; child.standardError = stderr
        try child.run()
        let bytes = stdout.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines), "incremental bounded private")
    }
    func testSSHDelegationLedgerAndTargetedRolloutsStayPrivate() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/pacer-ssh-reader-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("fixture.py")
        try ("__name__='fixture'\n" + ClaudeActivityProbe.sshScript + "\n" + Self.delegation).write(to: file, atomically: true, encoding: .utf8)
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); child.arguments = ["-S", file.path]
        child.standardOutput = output; child.standardError = output
        try child.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }
    func testClaudeSSHCommandSendsTheSameProgramAsTheBundle() throws {
        // The wire copy drops comment lines and narrows indentation to fit one
        // shell argument. That is safe only while every block and string survives.
        let folder = URL(fileURLWithPath: "/private/tmp/pacer-ssh-wire-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundled = folder.appendingPathComponent("bundled.py"), sent = folder.appendingPathComponent("sent.py")
        try ClaudeActivityProbe.sshScript.write(to: bundled, atomically: true, encoding: .utf8)
        try ClaudeActivityProbe.commandSource.write(to: sent, atomically: true, encoding: .utf8)
        XCTAssertEqual(ClaudeActivityProbe.sshCommand,
                       "python3 -u -c '" + ClaudeActivityProbe.commandSource.replacingOccurrences(of: "'", with: "'\\''") + "'")
        let child = Process(), output = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-S", "-c", """
            import ast,sys
            bundled,sent=(ast.dump(ast.parse(open(p,encoding='utf-8').read())) for p in sys.argv[1:])
            sys.exit(0 if bundled==sent else 'the SSH copy changed the program')
            """, bundled.path, sent.path]
        child.standardOutput = output; child.standardError = output
        try child.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0, String(decoding: data, as: UTF8.self))
    }
    private static let delegation = #"""
    import tempfile, unittest.mock
    seed='PRIVATE sentinel do not forward'
    parent='019a0000-0000-7000-8000-000000000001'
    review='019a0000-0000-7000-8000-000000000002'
    worker='019a0000-0000-7000-8000-000000000003'
    escaped='019a0000-0000-7000-8000-000000000004'
    with tempfile.TemporaryDirectory(dir='/private/tmp') as directory:
        claude=pathlib.Path(directory)/'claude';codex=pathlib.Path(directory)/'custom codex'
        root=claude/'pacer/codex';name='20261201-130000-review-123'
        folder=root/'runs'/'fixture'/name;folder.mkdir(parents=True)
        day=codex/'sessions'/time.strftime('%Y/%m/%d');day.mkdir(parents=True)
        link=codex.with_name('.codex');link.symlink_to(codex, target_is_directory=True)
        stamp=datetime.datetime.now(datetime.timezone.utc).isoformat()
        config=root/'config.json';config.write_text(json.dumps({'codexHome':str(link),'instructions':seed}))
        meta=dict(session='fixture',mode='review',created=time.time()-10,status='running',runner={'pid':os.getpid()},
                  label=' Review\n login\x07  changes '+'x'*80,cwd=seed,worktree=seed)
        def save():
            temp=folder/'tmp';temp.write_text(json.dumps(meta));temp.replace(folder/'meta.json')
        save()
        (folder/'events.jsonl').write_text(seed);os.utime(str(folder/'events.jsonl'),(100,101))
        (folder/'last.md').write_text(seed)
        def record(t,p):
            return json.dumps({'timestamp':stamp,'type':t,'payload':p})+'\n'
        def write_thread(tid,percent,child=None):
            source={'subagent':child} if child else 'exec'
            header={'id':tid,'originator':'Codex Pacer','cwd':seed,'instructions':seed,'source':source}
            if child:header['parent_thread_id']=parent
            text=record('session_meta',header)+record('event_msg',{'type':'task_started','turn_id':'t'})
            text+=record('turn_context',{'turn_id':'t','model':'gpt-fixture','effort':'high','PRIVATE':seed})
            text+=record('response_item',{'type':'function_call','name':seed,'arguments':seed,'call_id':'c'})
            text+=record('event_msg',{'type':'item_completed','thread_id':tid,'turn_id':'t','item':{'type':'McpToolCall','id':'c','server':'pacer_progress','tool':'report_progress','status':'completed','arguments':{'percent':percent},'result':{'content':[{'type':'text','text':ACKS[0]}]}}})
            text+=record('token_usage_record',{'response_id':'r','thread_id':tid,'turn_id':'t','usage':{'output_tokens':51},'PRIVATE':seed})
            path=day/('rollout-'+tid+'.jsonl');path.write_text(text);return path
        frames=[];d=DelegationActivity(claude,frames.append)
        try:
            d.tick(0,.1,{'fixture'})
            assert frames[0]['kind']=='delegationLedger' and 'thread' not in frames[0]['runs'][0]
            # Claude's label crosses on one line, capped like the local reader's.
            assert frames[0]['runs'][0]['label']==('Review login changes '+'x'*80)[:60],frames[0]['runs'][0]
            assert not d.threads
            path=write_thread(parent,15);write_thread(review,47,'review');write_thread(worker,98,{'other':seed})
            unsafe=write_thread(escaped,99);outside=codex.with_name(unsafe.name)
            unsafe.rename(outside);unsafe.symlink_to(outside)
            meta.update(thread=parent,childThreads=[escaped]);save()
            d.tick(2.1,.1,{'fixture'});d.tick(2.3,.1,{'fixture'})
            assert d.threads=={parent,review,worker},d.threads
            batches=[f for f in frames if f['kind']=='delegationActivity']
            reads={f['thread']:f['records'] for f in batches}
            assert reads[review][0]['payload']['source']=={'subagent':'review'}
            assert reads[review][0]['payload']['parent_thread_id']==parent
            assert [r['payload']['percent'] for r in reads[review] if 'percent' in r['payload']]==[47]
            assert len(reads[parent])==6 and any(r['type']=='token_usage_record' for r in reads[parent])
            # A resumed thread can live outside every recent daily directory.
            archive=codex/'sessions/2001/01/01'/path.name;archive.parent.mkdir(parents=True);path.rename(archive)
            db=sqlite3.connect(str(codex/'state_5.sqlite'))
            with db:
                db.execute('CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT)')
                db.execute('INSERT INTO threads VALUES(?,?)',(parent,str(link/archive.relative_to(codex))))
            db.close()
            # An unrelated busy directory cannot consume unbounded header reads.
            for i in range(40):
                other=str(uuid.UUID(int=i+1));write_thread(other,99)
            d.headers.clear()
            with unittest.mock.patch.dict(globals(),header=unittest.mock.Mock(wraps=header)):
                d.locate(3,.1);assert header.call_count<=16
            assert d.tail.entries[parent]['path']==archive
            assert d.threads.issubset({parent,review,worker})
            # Turning off the switch leaves the home receipt for a running ledger.
            (root.parent/'installation.json').write_text(json.dumps({'delegationCodexHome':str(link),'sshDelegationOwned':False}))
            config.unlink();d.locate(4,.1)
            assert d.tail.entries[parent]['path']==archive and escaped not in d.threads
            resumed=[];reader=DelegationActivity(claude,resumed.append)
            try:
                reader.tick(0,.1,{'fixture'});reader.tick(.2,.1,{'fixture'})
                assert any(row['status']=='running' for f in resumed if f['kind']=='delegationLedger' for row in f['runs'])
                assert any(r['payload'].get('percent')==15 for f in resumed if f.get('thread')==parent for r in f['records'])
                assert escaped not in reader.threads
            finally:reader.close()
            assert seed not in json.dumps(frames)
            for text in ('runner','cwd','instructions','last.md','events.jsonl',str(claude),str(codex)):
                assert text not in json.dumps(frames)
            with unittest.mock.patch.object(os,'kill',side_effect=PermissionError(errno.EPERM,'denied')):
                d.read_run(('fixture',name));assert d.cache[('fixture',name)][1]['status']=='running'
            with unittest.mock.patch.object(os,'kill',side_effect=ProcessLookupError(errno.ESRCH,'gone')):
                d.read_run(('fixture',name));row=d.cache[('fixture',name)][1]
                assert row['status']=='stopped' and row['ended']==101
            meta.update(status='ok',ended=time.time(),usage={'input_tokens':17,'output_tokens':7},changedFiles=1,reason=seed)
            save();d.read_run(('fixture',name));d.publish_runs()
            assert frames[-1]['runs'][0]['status']=='ok' and 'reason' not in frames[-1]['runs'][0]
            (folder/'meta.json').write_bytes(b' '*(1<<20))
            d.read_run(('fixture',name));assert d.cache[('fixture',name)][1]['status']=='ok'
            (folder/'meta.json').unlink();d.read_run(('fixture',name));d.publish_runs();d.locate(5,.1)
            assert not d.threads and not d.cache
            assert name not in json.dumps(frames)
            assert any(f.get('removed')==[['fixture',run_identifier('fixture',name)]] for f in frames)
        finally:d.close()
    print('private SSH ledger, rollouts and removal')
    """#
    private static let simulation = #"""
    tid='019a0000-0000-7000-8000-000000000001';folder=home/'sessions';folder.mkdir()
    path=folder/('rollout-'+tid+'.jsonl');stamp='2026-10-07T00:00:00Z'
    def record(kind,p):return json.dumps({'timestamp':stamp,'type':kind,'payload':p})+'\n'
    initial=record('session_meta',{'id':tid,'instructions':'PRIVATE'})+record('event_msg',{'type':'task_started','turn_id':'turn'})
    initial+=record('response_item',{'type':'message','role':'assistant','content':'PRIVATE'})
    initial+=record('token_usage_record',{'thread_id':tid,'turn_id':'turn','response_id':'r','usage':{'output_tokens':600,'reasoning_output_tokens':200},'PRIVATE':'PRIVATE'})
    path.write_text(initial)
    emitted=[]
    emit=lambda value:emitted.append(value)
    tail=RequestLogTailer();tail.sync({tid:(str(path),float('inf'))},0,.1);tail.read(.1,.1)
    assert emitted and len(emitted[0]['sessions'][0]['records'])==4
    assert 'PRIVATE' not in json.dumps(emitted)
    assert emitted[0]['sessions'][0]['records'][-1]['payload']['usage']['output_tokens']==600
    emitted.clear();tail.read(.3,.1);assert not emitted
    # Collapsed reads retain a five-second deadline; expanding flushes the same
    # cursor immediately, without rediscovery, replay or a second batch delay.
    with path.open('a') as f:f.write(record('token_usage_record',{'thread_id':tid,'turn_id':'turn','response_id':'expanded','usage':{'output_tokens':10}}))
    tail.dirty.add(tid);tail.due=5.3;tail.read(.35,5);assert not emitted
    tail.reschedule(.35,1,True);tail.read(.35,1)
    assert len(emitted)==1 and not emitted[0]['sessions'][0]['reset']
    assert emitted[0]['sessions'][0]['records'][0]['payload']['response_id']=='expanded'
    emitted.clear()
    line=record('token_usage_record',{'thread_id':tid,'turn_id':'turn','response_id':'r2','usage':{'output_tokens':40}})
    with path.open('a') as f:f.write(line[:20])
    tail.dirty.add(tid);tail.due=.4;tail.read(.4,.1);assert not emitted
    with path.open('a') as f:f.write(line[20:])
    tail.dirty.add(tid);tail.due=.5;tail.read(.5,.1)
    assert len(emitted)==1 and len(emitted[0]['sessions'][0]['records'])==1
    assert emitted[0]['sessions'][0]['records'][0]['payload']['response_id']=='r2'
    assert not emitted[0]['sessions'][0]['reset']
    emitted.clear()
    with path.open('a') as f:
        for i in range(600):f.write(record('token_usage_record',{'thread_id':tid,'turn_id':'turn','response_id':'r'+str(i),'usage':{'output_tokens':40}}))
    tail.dirty.add(tid);tail.due=.6;tail.read(.6,.1)
    assert len(emitted)==2 and all(len(frame['sessions'][0]['records'])<=512 for frame in emitted)
    assert sum(len(frame['sessions'][0]['records']) for frame in emitted)==600
    # A newly attached long turn can be outside the 512 KiB tail. Its bounded
    # anchor retains the same turn's model without forwarding other fields.
    tail.close();emitted.clear()
    path.write_text(record('session_meta',{'id':tid,'instructions':'PRIVATE'})+
        record('event_msg',{'type':'task_started','turn_id':'long'})+
        record('turn_context',{'turn_id':'long','model':'gpt-fixture','effort':'high','instructions':'PRIVATE'})+
        record('ignored',{'padding':'x'*600000}))
    tail=RequestLogTailer();tail.sync({tid:(str(path),float('inf'))},2,.1);tail.read(2.1,.1)
    seeds=[r for frame in emitted for row in frame['sessions'] for r in row['records'] if r['payload'].get('_model_context')]
    assert len(seeds)==1 and seeds[0]['payload']['_model_context']=={'model':'gpt-fixture','effort':'high'}
    assert 'PRIVATE' not in json.dumps(emitted)
    outside=home/('rollout-'+tid+'.jsonl');outside.write_text(initial)
    tail.sync({tid:(str(outside),float('inf'))},1,.1);assert not tail.entries
    tail.sync({tid:(str(path),.5)},1,.1);assert not tail.entries
    assert sanitize({'type':'token_usage_record','payload':{'thread_id':tid,'turn_id':'turn','response_id':'r','usage':{'output_tokens':True}}}) is None
    tail.close()
    # The ordinary Codex SSH fallback and socket agree about ownership even
    # before Claude's independent ledger arrives.
    day=home/'sessions'/datetime.datetime.now().strftime('%Y/%m/%d');day.mkdir(parents=True,exist_ok=True)
    delegated=day/('rollout-'+tid+'.jsonl')
    delegated.write_text(record('session_meta',{'id':tid,'originator':'Codex Pacer','cwd':'/PRIVATE','source':'exec'})+
        record('response_item',{'type':'function_call','name':'PRIVATE','call_id':'c','arguments':'PRIVATE'}))
    observed=snapshot()
    assert 'PRIVATE' not in json.dumps(observed) and observed['sessions'][0]['records'][0]['payload']['delegated']
    assert saved_thread_origin(tid)['delegated'] and thread_origin({'id':tid,'path':str(delegated)})['delegated']
    class FakeSocket:
        def send(self,obj):pass
    session=Session(FakeSocket());session.queue_event({'method':'metadata','threadId':tid,'name':'PRIVATE','cwd':'PRIVATE','model':'PRIVATE text'})
    assert 'PRIVATE' not in json.dumps(session.queue)
    print('incremental bounded private')
    """#
}

extension RequestLogProbeTests {
    func testHistoryAllowlistMatchesLocalAccountingAndBoundsBothPrograms() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let encoded = Data(root.path.utf8).base64EncodedString()
        let program = Data(RealtimeProbe.script.utf8).base64EncodedString()
        let codex = "python3 -u -c 'import base64;exec(base64.b64decode(\"\(program)\").decode())' \(encoded) ssh-lifetime 5.0 history-v1"
        let claude = ClaudeActivityProbe.sshCommand + " " + encoded + " 5.0 history-v1"
        print("WIRE commands", codex.utf8.count, claude.utf8.count, "codex source", RealtimeProbe.script.utf8.count)
        for command in [codex, claude] { XCTAssertLessThan(command.utf8.count + 4096, 128 * 1024) }
        var identity: String?
        for runner in [false, true] {
            let file = root.appendingPathComponent("probe.py")
            let source = runner ? ClaudeActivityProbe.sshScript : RealtimeProbe.library
            try ("__name__='fixture'\n" + source + "\n" + Self.history).write(to: file, atomically: true, encoding: .utf8)
            let child = Process(), out = Pipe(), err = Pipe()
            child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            child.arguments = ["-S", file.path, encoded, "history-v1"]
            child.standardOutput = out; child.standardError = err
            try child.run()
            let raw = out.fileHandleForReading.readDataToEndOfFile(); child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0, String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
            let result = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
            let fingerprint = try XCTUnwrap(result["root"] as? String)
            if let identity { XCTAssertEqual(identity, fingerprint) }
            identity = fingerprint
            let metrics = try XCTUnwrap(result["metrics"] as? [Int])
            print("WIRE", runner ? "runner" : "codex", "128 requests bytes/peak frame/stress peak/live-only bytes", metrics)
            XCTAssertLessThanOrEqual(metrics[2], 1 << 20)
            let rows = try XCTUnwrap(result["records"] as? [[String: Any]])
            let local = try Data(contentsOf: root.appendingPathComponent("input")).split(separator: 10)
                .compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            let thread = "019a0000-0000-7000-8000-000000000001"
            func facts(_ records: [[String: Any]]) -> HistorySegment {
                var activity = SessionActivity(id: thread, phaseAwareRate: true, sessionID: thread)
                var cursor = CodexHistoryCursor(), batch = HistoryBatch()
                for record in records {
                    activity.consume(record)
                    cursor.live(record, activity: activity, since: 0, into: &batch)
                }
                var segment = HistorySegment(id: "turn", session: "test", provider: .codex, start: 0, last: 0, partial: false)
                for row in batch.rows {
                    segment.apply(row, key: HistoryKey(secret: Data(repeating: 5, count: 32)), floor: 0, scope: nil)
                }
                return segment
            }
            let a = facts(local), b = facts(rows)
            XCTAssertEqual(a.requests, b.requests)
            XCTAssertEqual(a.tools, b.tools)
            XCTAssertEqual(a.marks, b.marks)
            XCTAssertEqual(a.compactions, b.compactions)
            XCTAssertEqual(b.compactions.count, 1)
            XCTAssertEqual(b.project, "fixture"); XCTAssertEqual(a.project, b.project)
            XCTAssertEqual(b.requests.count, 1)
            XCTAssertEqual(b.requests.values.first?.speed, .fast)
            XCTAssertEqual(b.requests.values.first?.tokens.total, 250)
            XCTAssertEqual(Set(b.tools.values.compactMap(\.name)), ["exec_command", "mcp__pacer_progress__report_progress"])
            XCTAssertTrue(b.tools.values.allSatisfy { $0.start != nil && $0.end != nil })
        }
    }

    private static let history = #"""
    home=pathlib.Path(base64.b64decode(sys.argv[1]).decode())
    runner='DelegationActivity' in globals()
    tid='019a0000-0000-7000-8000-000000000001';other=str(uuid.UUID(int=9))
    day=home/'sessions'/time.strftime('%Y/%m/%d');day.mkdir(parents=True,exist_ok=True)
    path=day/('rollout-'+tid+'.jsonl')
    link=home/'alias'
    if not link.exists():link.symlink_to(home)
    assert history_enabled and history_root(home)==history_root(link) and len(history_root(home))==64
    new=home/'new';new.mkdir();old=history_root(new);new.rename(home/('old'+str(runner)));new.mkdir()
    assert old!=history_root(new)
    new.rmdir()
    secret='PRIVATE sentinel'
    def line(i,outer,**p):
        return (json.dumps(dict(type=outer,payload=p,timestamp='2027-01-15T08:00:%02dZ'%i),separators=(',',':'))+'\n').encode()
    usage=dict(output_tokens=50,input_tokens=200,cached_input_tokens=80,cache_write_input_tokens=10,total_tokens=250,reasoning_output_tokens=20)
    def request(i):
        return (line(3,'response_item',type='message',role='assistant',content=secret)+
          line(4,'event_msg',type='token_count',info=dict(last_token_usage=usage,total_token_usage=dict(usage,output_tokens=i*50),model_context_window=500),rate_limits=dict(credentials=secret))+
          line(4,'token_usage_record',response_id='r'+str(i),turn_id='turn',thread_id=tid,usage=usage))
    start=line(0,'session_meta',id=tid,originator='Codex Pacer',cwd='/'+secret+'/fixture',instructions=secret,title=secret)
    def settings(tier,second=0):
        return line(second,'event_msg',type='thread_settings_applied',thread_id=tid,
                    thread_settings=dict(service_tier=tier,cwd=secret,permissions=secret,instructions=secret,model=secret))
    known=('priority','fast','ultrafast','default')
    for tier in known+(None,True,{},['fast'],'priority\n','unknown',secret,'x'*8000):
        record=parse(settings(tier))
        for projected in (record,delegated_record(record)):
            want=dict(type='thread_settings_applied',thread_id=tid)
            if tier in known:want['thread_settings']=dict(service_tier=tier)
            assert projected['payload']==want
    start+=settings('priority')
    start+=line(1,'event_msg',type='task_started',turn_id='turn')+line(2,'turn_context',model='gpt-test',turn_id='turn',instructions=secret)
    text=start+line(2,'response_item',type='message',role='user',content=secret)+request(1)
    for name,call in [('exec_command','one'),('mcp__pacer_progress__report_progress','two')]:
        text+=line(5,'response_item',type='function_call',name=name,call_id=call,thread_id=tid,turn_id='turn',
                   arguments=dict(percent=12) if call=='two' else dict(cmd=secret),instructions=secret)
        text+=line(6,'response_item',type='function_call_output',call_id=call,thread_id=tid,turn_id='turn',output=ACKS[0] if call=='two' else secret)
    text+=line(6,'response_item',type='function_call',call_id='wrong',thread_id=other,turn_id='turn',name='wrong')
    text+=line(6,'response_item',type='function_call_output',call_id='wrong',thread_id=tid,turn_id='different',output=secret)
    text+=line(7,'event_msg',type='item_completed',thread_id=tid,turn_id='turn',item=dict(type='ContextCompaction',summary=secret))
    text+=line(8,'event_msg',type='task_complete',turn_id='turn',time_to_first_token_ms=1000,last_agent_message=secret)
    path.write_bytes(text);(home/'input').write_bytes(text)
    for bad in [True,-1,2.5,10**30,secret]:
        invalid=dict(usage,input_tokens=bad,cached_input_tokens=bad,cache_write_input_tokens=bad,total_tokens=bad)
        exact=parse(line(4,'token_usage_record',thread_id=tid,turn_id='turn',response_id='r',usage=invalid))
        counts=parse(line(4,'event_msg',type='token_count',info=dict(last_token_usage=invalid,total_token_usage=invalid)))
        assert all(set(d)<=set(['output_tokens','reasoning_output_tokens']) for d in [exact['payload']['usage']]+list(counts['payload']['info'].values()))
    assert not tool_name('bad/'+secret) and not folder_leaf('/a/b@c') and not folder_leaf('/a/..')
    frames=[]
    if runner:
        observer=DelegationActivity(home,frames.append)
        observer.set_home(home.resolve());frames.clear()
        tail=observer.tail
    else:
        emit=lambda frame:frames.append(frame)
        tail=RequestLogTailer()
        row=snapshot()['sessions'][0]
        assert row['start']==0 and row['end']==len(text) and row['threadId']==tid
        assert secret not in json.dumps(row)
        session=Session(type('WS',(),{'send':lambda *_:None})())
        session.queue_event(dict(method='metadata',threadId=tid,cwd='/'+secret+'/fixture',name=secret))
        assert secret not in json.dumps(session.queue)
    tail.sync({tid:(str(path),1000)},0,.1);tail.read(.2,.1)
    def rows():return frames if runner else [f['sessions'][0] for f in frames]
    first=rows()[0]
    assert first['start']==0 and first['end']==len(text) and len(first['generation'])==32
    if not runner:assert first['generation']==row['generation']
    assert all(x not in json.dumps(frames) for x in [secret,'cwd','instructions','title','arguments','rate_limits','last_agent_message','/fixture','accepted.'])
    assert first['records'][0]['payload']['project']=='fixture'
    assert [r['payload']['thread_id'] for r in first['records'] if 'call_id' in r['payload']]==[tid,tid,tid,tid,other,tid]
    frames.clear()
    def append(data):
        with path.open('ab') as f:f.write(data)
        tail.dirty.add(tid);tail.due=1;tail.read(1,.1)
    busy=b''.join(request(i) for i in range(2,130))
    append(busy[:21]);assert not frames
    append(busy[21:])
    assert rows()[0]['start']==len(text) and rows()[-1]['end']==len(text)+len(busy)
    assert all(a['end']==b['start'] for a,b in zip(rows(),rows()[1:]))
    sizes=[len(json.dumps(f,separators=(',',':')))+1 for f in frames]
    assert len(busy)<=128*1024 and max(sizes)<=1<<20
    stress=dict(first,preludeCount=0,records=[dict(first['records'][0],pos=i+1,padding='文本'*650) for i in range(512)],start=0,end=512)
    parts=list(log_parts(stress,128 if runner else 512))
    assert len(parts)>1 and sum(len(p['records']) for p in parts)==512
    peak=max(len(json.dumps(dict(kind='performance',sessions=[p]),separators=(',',':')))+1 for p in parts)
    frames.clear()
    if runner:observer.set_history(False);frames.clear()
    else:history_enabled=False
    append(busy)
    live=sum(len(json.dumps(f,separators=(',',':')))+1 for f in frames)
    assert 0<live<sum(sizes) and 'input_tokens' not in json.dumps(frames)
    if runner:observer.set_history(True)
    else:history_enabled=True
    # Long tool output between requests hides none of them, and its ranges still join up.
    frames.clear();base=path.stat().st_size
    def output(size):return line(5,'response_item',type='custom_tool_call_output',call_id='long',output='x'*size)
    long=request(200)+output(600000)+request(201)+output(3000000)+request(202)
    append(long[:-300000]);append(long[-300000:])
    assert not any(r['reset'] or r['cut'] for r in rows())
    assert rows()[0]['start']==base and rows()[-1]['end']==base+len(long)
    assert all(a['end']==b['start'] for a,b in zip(rows(),rows()[1:]))
    assert [r['payload']['response_id'] for f in rows() for r in f['records'] if r['type']=='token_usage_record']==['r200','r201','r202']
    # A turn whose start is far behind the tail is still recognized by a new reader.
    path.write_bytes(start+settings('default',3)+output(900000)*10+request(203));frames.clear()
    tail.entries[tid].update(cursor=None);tail.dirty.add(tid);tail.due=1;tail.read(1,.1)
    seeds=rows()[0]['records'][:rows()[0]['prelude' if runner else 'preludeCount']]
    assert [r['payload'].get('turn_id') for r in seeds][-1]=='turn',seeds
    assert len(seeds)==2 and seeds[1]['payload']['_service_tier']=='priority'
    assert seeds[1]['payload']['_next_service_tier']=='default' and secret not in json.dumps(seeds)
    frames.clear();path.write_bytes(start);tail.dirty.add(tid);tail.due=1;tail.read(1,.1)
    assert rows()[0]['cut']
    frames.clear();path.write_bytes(b'');tail.dirty.add(tid);tail.due=1;tail.read(1,.1)
    assert rows()[0]['lostThread']==tid and not rows()[0]['records']
    tail.close()
    print(json.dumps(dict(root=history_root(home),records=first['records'],metrics=[sum(sizes),max(sizes),peak,live])))
    """#
}
