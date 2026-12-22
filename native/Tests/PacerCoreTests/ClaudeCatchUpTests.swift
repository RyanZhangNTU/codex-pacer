import XCTest
@testable import PacerCore

/// The shipped SSH helper reads again what a host wrote since a moment, and
/// History replays it in the order things happened.
final class ClaudeCatchUpTests: XCTestCase {
    private var home: URL!
    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-claude-catch-up-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: home) }

    /// Runs a program inside the helper. It prints JSON lines.
    private func run(_ program: String) throws -> [[String: Any]] {
        let script = Data(ClaudeActivityProbe.script.utf8).base64EncodedString(), child = Process(), output = Pipe()
        child.executableURL = PythonFixture.executable
        child.arguments = ["-c", "__name__='fixture'\nimport base64,json,sys,pathlib\nexec(base64.b64decode('" + script + "').decode(),globals())\n"
            + Self.host + program, home.path]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = output
        let fixture = try PythonFixture.prepare(child); defer { fixture.remove() }
        try child.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, 0)
        return try data.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
    }
    private func records(_ frames: [[String: Any]]) -> [[String: Any]] { frames.flatMap { $0["records"] as? [[String: Any]] ?? [] } }
    private func replies(_ rows: [[String: Any]]) -> [String] {
        rows.filter { $0["kind"] as? String == "modelBlock" && $0["historyModel"] != nil }.compactMap { $0["requestId"] as? String }
    }
    private struct Turn { var requests: [String: HistoryRequest] = [:], states: [HistoryState] = [], tools = Set<String>(), started = Int.max }
    /// By thread and turn.
    private func replay(_ frames: [[String: Any]]) -> [String: Turn] {
        var state = ClaudeActivityState(sourceID: "host", sourceName: "Host"), clock = Date.distantPast, rows: [HistoryObservation] = []
        state.history = HistoryBatch()
        for frame in frames {
            clock = state.replay(frame["records"] as? [[String: Any]] ?? [], from: clock, until: Date())
            if frame["final"] as? Bool == true { state.finishReplay(now: Date()) }
            rows += state.history?.rows ?? []; state.history = HistoryBatch()
        }
        return rows.reduce(into: [:]) { turns, row in
            let id = row.thread + "/" + row.turn
            turns[id, default: .init()].started = min(turns[id]?.started ?? .max, row.started ?? .max)
            switch row.fact {
            case .request(let request): if turns[id]!.requests[request.id]?.merge(request) == nil { turns[id]!.requests[request.id] = request }
            case .state(let state): if turns[id]!.states.last != state { turns[id]!.states.append(state) }
            case .tool(let tool): turns[id]!.tools.insert(tool.id)
            default: break
            }
        }
    }

    /// A night: tasks went on for eight hours, over many files and past the
    /// part that the live tail opens with.
    func testANightOfWorkIsReadOnceInOrderUpToTheLiveTail() throws {
        let output = try run(#"""
        since=now-8*3600
        # Turns of the day before fill several blocks.
        root=Log('root');at=since-86400
        for n in range(330):
            root.prompt(at,'old%d'%n,'x'*4096);root.reply(at+5,'old%d'%n,stop='end_turn');root.stopped(at+6);at+=60
        hook('prompt',since-900,'root',promptId='long',file='events.previous.jsonl')
        root.prompt(since-900,'long');at=since-880
        for n in range(150):
            root.reply(at,'long%d'%n,tools=['tool%d'%n]);root.add('call-started',at+1,toolUseId='tool%d'%n)
            root.result(at+20,'tool%d'%n,'x'*8192);at+=100
        child=Log('agent-child',parent='root')
        hook('subagentStart',since+50.02,'child',parentId='root',promptId='long');child.prompt(since+50,'long')
        for n in range(40):child.reply(since+60+n*10,'child%d'%n,tools=['c%d'%n]);child.result(since+64+n*10,'c%d'%n)
        child.reply(since+500,'handback',stop='end_turn');hook('stopRequested',since+501,'child',parentId='root')
        root.reply(at,'last',stop='end_turn');root.stopped(at+1);hook('stop',at+1.1,'root',promptId='long')
        hook('prompt',now-60,'root',promptId='open');root.prompt(now-60,'open');root.reply(now-50,'early',tools=['slow'])
        for n in range(45):
            log=Log('small%d'%n);t=since+600+n*120
            log.prompt(t,'p%d'%n);log.reply(t+10,'small%d'%n,stop='end_turn');log.stopped(t+11)
        half=root.line('assistant',now-30,**root.message('half',[],'end_turn'))
        root.write(half[:200])
        tail=Tailer(home);tail.history=True;live=[]
        def read():
            tail.discover()
            while tail.dirty:live.extend(tail.read())
        read();live.clear();again=CatchUp(tail,7,since)
        # It goes on writing while the second read runs.
        root.write(half[200:]);root.reply(now-20,'late')
        frames=[]
        while again.step(time.monotonic()+.01,lambda raw:frames.append(json.loads(raw))):pass
        for frame in frames:print(json.dumps(frame))
        tail.poll();read();print(json.dumps(dict(live=live)))
        """#)
        let live = try XCTUnwrap(output.last?["live"] as? [[String: Any]]), frames = Array(output.dropLast())
        XCTAssertGreaterThan(frames.count, 1)
        XCTAssertTrue(frames.allSatisfy { $0["kind"] as? String == "claudeCatchUp" && $0["id"] as? Int == 7 })
        XCTAssertEqual(frames.filter { $0["final"] as? Bool == true }.count, 1)
        XCTAssertEqual(frames.last?["final"] as? Bool, true); XCTAssertEqual(frames.last?["complete"] as? Bool, true)
        let rows = records(frames), since = try XCTUnwrap(rows.first { $0["requestId"] as? String == "small0" }?["at"] as? Double) - 610
        let window = rows.filter { $0["at"] as? Double ?? 0 >= since }
        let names = (9..<150).map { "long\($0)" } + (0..<40).map { "child\($0)" } + (0..<45).map { "small\($0)" } + ["handback", "last", "early"]
        XCTAssertEqual(replies(window).sorted(), names.sorted(), "Each reply once, and nothing that the live tail brings")
        XCTAssertEqual(replies(live), ["half", "late"])
        XCTAssertLessThan(replies(rows).filter { $0.hasPrefix("old") }.count, 330, "Only the block before the window is read as well")
        var latest = 0.0
        for row in window {
            let at = try XCTUnwrap(row["at"] as? Double)
            XCTAssertGreaterThanOrEqual(at, latest - 5); latest = max(latest, at)
        }

        let turns = replay(frames)
        let long = try XCTUnwrap(turns["root/long"]), child = try XCTUnwrap(turns["agent-child/long"] ?? turns["child/long"])
        XCTAssertEqual(long.states, [.running, .completed])
        XCTAssertEqual(Double(long.started) / 1000, since - 900, accuracy: 0.01, "The hook before the window knows when it began")
        XCTAssertEqual(long.requests["long20"]?.duration, 80_000, "From the tool's result to the next reply")
        XCTAssertEqual(long.requests["long20"]?.timing, .reported)
        XCTAssertEqual(child.states, [.running, .completed])
        XCTAssertEqual(child.requests.count, 41); XCTAssertEqual(child.tools.count, 40)
        XCTAssertEqual(turns["root/open"]?.states, [.running])
        for n in 0..<45 {
            XCTAssertEqual(turns["small\(n)/p\(n)"]?.states, [.running, .completed])
            XCTAssertEqual(turns["small\(n)/p\(n)"]?.requests.count, 1)
        }
    }

    /// Without hooks and without the turn's beginning, its replies still
    /// belong to it. What cannot be read leaves the second read incomplete.
    func testATurnWithoutItsBeginningSkippedBytesAndAnUnreadableFile() throws {
        let program = #"""
        since=now-3600
        root=Log('root');root.prompt(since-7200,'turn')
        for n in range(40):root.reply(since-7000+n,'before%d'%n,tools=['b%d'%n]);root.result(since-6999.5+n,'b%d'%n,'x'*40000)
        root.reply(since+10,'one',tools=['t1']);root.result(since+15,'t1','x'*(MAX_BACKLOG+CatchUp.BLOCK))
        root.reply(since+20,'two',tools=['t2']);root.result(since+25,'t2')
        root.reply(since+30,'three',stop='end_turn');root.stopped(since+31)
        wake=Log('agent-sleeper',parent='root');wake.prompt(since-7000,'turn')
        for n in range(30):wake.reply(since-6990+n,'s%d'%n,tools=['x%d'%n]);wake.result(since-6989.5+n,'x%d'%n,'x'*40000)
        wake.reply(since+5,'woken')
        """#
        let read = #"""
        tail=Tailer(home);tail.history=True;tail.discover()
        while tail.dirty:tail.read()
        again=CatchUp(tail,1,since)
        while again.step(time.monotonic()+1,print):pass
        """#
        let frames = try run(program + "\n" + read)
        XCTAssertEqual(frames.last?["complete"] as? Bool, true)
        let turns = replay(frames), turn = try XCTUnwrap(turns["root/turn"])
        XCTAssertEqual(Set(["one", "two", "three"]).intersection(turn.requests.keys), ["one", "three"],
                       "Nothing names the turn of the reply right after the skipped line")
        XCTAssertEqual(turn.states, [.running, .gap, .running, .completed], "The skipped line is a gap in the log itself")
        XCTAssertEqual(turn.requests["three"]?.duration, 5000)
        XCTAssertNotNil((turns["agent-sleeper/turn"] ?? turns["sleeper/turn"])?.requests["woken"])
        try FileManager.default.removeItem(at: home.appendingPathComponent("projects"))
        let failed = try run(program + #"""

        real=CatchUp.window
        def broken(self,file):
            if file.stem=='root':raise OSError()
            return real(self,file)
        CatchUp.window=broken
        """# + "\n" + read)
        XCTAssertEqual(failed.last?["complete"] as? Bool, false)
        XCTAssertEqual(replies(records(failed)).filter { $0 == "woken" }.count, 1, "The rest is read all the same")
    }

    /// Writes logs as Claude Code does. All times are real, so files are as old as their rows say or newer.
    private static let host = #"""
    import datetime,time,os
    home=pathlib.Path(sys.argv[1]);now=float(int(time.time()))
    def iso(t):return datetime.datetime.fromtimestamp(t,datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S.')+'%03dZ'%round(t%1*1000)
    def hook(kind,at,session,file='events.jsonl',**fields):
        path=home/'pacer'/file;path.parent.mkdir(parents=True,exist_ok=True)
        with path.open('a') as out:out.write(json.dumps(dict(fields,origin='hook',kind=kind,sessionId=session,at=at))+'\n')
    class Log:
        def __init__(self,name,parent=None):
            folder=home/'projects'/'-work-sample';folder=folder/parent/'subagents' if parent else folder;folder.mkdir(parents=True,exist_ok=True)
            self.path=folder/(name+'.jsonl');self.count=0;self.last=None;self.base=dict(sessionId=parent or name,cwd='/work/sample')
            if parent:self.base.update(agentId=name[6:],isSidechain=True)
            self.name=name
        def write(self,raw):
            with self.path.open('ab') as out:out.write(raw)
        def line(self,type,at,**fields):
            self.count+=1;node='%s-%d'%(self.name,self.count)
            value=dict(self.base,type=type,uuid=node,parentUuid=self.last,timestamp=iso(at),**fields);self.last=node
            return (json.dumps(value)+'\n').encode()
        def add(self,type,at,**fields):
            if type in ('user','assistant','system'):self.write(self.line(type,at,**fields))
            else:self.write((json.dumps(dict(self.base,type=type,timestamp=iso(at),**fields))+'\n').encode())
        def prompt(self,at,prompt,text='PRIVATE'):
            self.turn=prompt;self.add('user',at,promptId=prompt,origin={'kind':'human'},message=dict(role='user',content=text))
        def message(self,name,tools,stop):
            return dict(requestId=name,message=dict(id='m-'+name,role='assistant',model='claude-haiku-5-5',stop_reason=stop or 'tool_use',
                usage=dict(input_tokens=10,cache_read_input_tokens=5,cache_creation_input_tokens=1,output_tokens=50),
                content=[dict(type='tool_use',id=tool,name='Bash',input={}) for tool in tools] or [dict(type='text',text='PRIVATE')]))
        def reply(self,at,name,tools=(),stop=None):self.add('assistant',at,**self.message(name,tools,stop))
        def result(self,at,tool,text='PRIVATE'):self.add('user',at,promptId=self.turn,message=dict(role='user',content=[dict(type='tool_result',tool_use_id=tool,content=text)]))
        def stopped(self,at):self.add('system',at,subtype='stop_hook_summary',preventedContinuation=False,hookErrors=[],hookAdditionalContext=[])

    """#
}
