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
        XCTAssertLessThan(ClaudeActivityProbe.sshCommand.utf8.count + 1024, 128 * 1024, "The remote shell takes the command as one argument")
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
