import PacerMacSupport
import XCTest
import Darwin
@testable import PacerCore

final class ClaudeRemoteSetupTests: XCTestCase {
    private let success = #"{"hooksConfigured":true,"telemetryConfigured":true,"statusLineConfigured":true,"telemetryConflict":false,"telemetryConflictReason":"none"}"#
    private var target: RemoteActivityTarget { RemoteActivityTarget(id: "fixture-host", name: "Fixture", alias: "fixture-host", home: "/private-codex-home") }

    private func fixture() throws -> (root: URL, home: URL) {
        let root = URL(fileURLWithPath: "/private/tmp/pacer-claude-remote-" + UUID().uuidString)
        let home = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (root, home)
    }

    private func write(_ value: [String: Any], to file: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: file)
    }

    private func read(_ file: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }

    private func runInstaller(home: URL, environment: [String: String]? = nil, requireHome: Bool = false) throws -> (value: [String: Any], bytes: Data, status: Int32) {
        let resources = try ClaudeRemoteSetup.resources()
        var request: [String: Any] = ["home": home.path, "hook": resources.hook.base64EncodedString()]
        if requireHome { request["requireHome"] = true }
        let payload = try JSONSerialization.data(withJSONObject: request)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", "-u", "-c", "import base64;exec(base64.b64decode('\(resources.installer.base64EncodedString())').decode())", payload.base64EncodedString()]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        var env = ProcessInfo.processInfo.environment
        for key in Array(env.keys) where key.hasPrefix("OTEL_") || key.hasPrefix("CLAUDE_CODE_") { env.removeValue(forKey: key) }
        if let environment { env.merge(environment) { _, value in value } }
        process.environment = env
        try process.run()
        let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        return (try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any]), bytes, process.terminationStatus)
    }

    func testFixtureInstallIsPrivateIdempotentAndPreservesHooksAndRenderer() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        let originalGroup: [String: Any] = ["matcher": "Bash", "customOption": "retained", "hooks": [
            ["type": "command", "command": "printf existing-hook", "timeout": 20], ["type": "prompt", "prompt": "PRIVATE fixture rule"]]]
        let line: [String: Any] = ["type": "command", "command": "printf existing-renderer", "padding": 4, "extra": "retained"]
        let original: [String: Any] = ["hooks": ["PreToolUse": [originalGroup], "FutureEvent": [["custom": true]]],
            "env": ["USER_SETTING": "PRIVATE fixture value", "CLAUDE_CODE_ENABLE_TELEMETRY": "1"],
            "statusLine": line, "permissions": ["allow": ["Read"]], "custom": ["enabled": true]]
        try write(original, to: file)
        let firstResult = try runInstaller(home: fixture.home)
        XCTAssertEqual(firstResult.status, 0)
        XCTAssertTrue(try ClaudeRemoteSetup.status(data: firstResult.bytes, exitStatus: 0).hooksConfigured)
        XCTAssertFalse(String(decoding: firstResult.bytes, as: UTF8.self).contains("PRIVATE"))
        XCTAssertFalse(String(decoding: firstResult.bytes, as: UTF8.self).contains(fixture.home.path))
        let first = try read(file), manifestURL = fixture.home.appendingPathComponent("pacer/installation.json")
        let manifest = try read(manifestURL)
        XCTAssertTrue(NSDictionary(dictionary: manifest["previousStatusLine"] as? [String: Any] ?? [:]).isEqual(to: line))
        XCTAssertNil((manifest["addedEnvironment"] as? [String: String])?["CLAUDE_CODE_ENABLE_TELEMETRY"])
        XCTAssertEqual((first["env"] as? [String: String])?["USER_SETTING"], "PRIVATE fixture value")
        XCTAssertEqual((first["statusLine"] as? [String: Any])?["padding"] as? Int, 4)
        let hooks = try XCTUnwrap(first["hooks"] as? [String: [[String: Any]]])
        XCTAssertNil(hooks["MessageDisplay"], "Numeric telemetry reports TTFT, so Claude never waits on a display observer")
        XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap(hooks["PreToolUse"]?.first)).isEqual(to: originalGroup))
        for (event, groups) in hooks where event != "FutureEvent" {
            let owned = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.filter {
                $0["type"] as? String == "command" && ($0["command"] as? String)?.contains("/pacer/hook.py'") == true
            }
            XCTAssertEqual(owned.count, 1, event)
        }
        _ = try runInstaller(home: fixture.home)
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: first))
        XCTAssertTrue(NSDictionary(dictionary: try read(manifestURL)).isEqual(to: manifest))
        for path in [file, manifestURL] {
            XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: fixture.home.appendingPathComponent("pacer").path)[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try Data(contentsOf: fixture.home.appendingPathComponent("pacer/hook.py")), try ClaudeRemoteSetup.resources().hook)
    }

    /// Automatic setup runs on every update of the adapter, so a current host
    /// must see no writes and a host without Claude must not gain a home.
    func testAutomaticSetupSkipsMissingHomeAndLeavesCurrentFilesUntouched() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let absent = fixture.root.appendingPathComponent("absent/.claude")
        let skipped = try runInstaller(home: absent, requireHome: true)
        XCTAssertEqual(skipped.value["error"] as? String, "missingHome")
        XCTAssertThrowsError(try ClaudeRemoteSetup.status(data: skipped.bytes, exitStatus: skipped.status)) { error in
            XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .missingHome)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.deletingLastPathComponent().path))

        let file = fixture.home.appendingPathComponent("settings.json")
        try write(["env": ["USER_SETTING": "retained"], "custom": ["enabled": true]], to: file)
        XCTAssertEqual(try runInstaller(home: fixture.home, requireHome: true).status, 0)
        let paths = [file, fixture.home.appendingPathComponent("pacer/installation.json"), fixture.home.appendingPathComponent("pacer/hook.py")]
        // Content plus inode: an atomic rewrite of identical bytes still replaces the file.
        func identities() throws -> [String] {
            try paths.map { path in
                let inode = (try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber)?.intValue ?? -1
                return "\(try Data(contentsOf: path).base64EncodedString()):\(inode)"
            }
        }
        let installed = try identities()
        let repeated = try runInstaller(home: fixture.home, requireHome: true)
        XCTAssertTrue(try ClaudeRemoteSetup.status(data: repeated.bytes, exitStatus: repeated.status).hooksConfigured)
        XCTAssertEqual(try identities(), installed, "A current installation is not rewritten")

        // An outdated hook is replaced on its own; settings stay byte-identical.
        let settings = try Data(contentsOf: file)
        try Data("# outdated\n".utf8).write(to: paths[2])
        XCTAssertEqual(try runInstaller(home: fixture.home, requireHome: true).status, 0)
        XCTAssertEqual(try Data(contentsOf: paths[2]), try ClaudeRemoteSetup.resources().hook)
        XCTAssertEqual(try Data(contentsOf: file), settings)
    }

    func testConflictingTelemetryAndInheritedExporterStayUntouched() throws {
        let conflicts = [
            ["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://127.0.0.1:54321/v1/traces"],
            ["OTEL_EXPORTER_OTLP_HEADERS": "PRIVATE fixture header"],
            ["OTEL_EXPORTER_OTLP_TRACES_HEADERS": "PRIVATE fixture header"],
            ["CLAUDE_CODE_ENABLE_TELEMETRY": "0"]
        ]
        for conflict in conflicts {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let file = fixture.home.appendingPathComponent("settings.json")
            let env = conflict.merging(["USER_SETTING": "retained"]) { _, value in value }
            try write(["env": env], to: file)
            let result = try runInstaller(home: fixture.home)
            let status = try ClaudeRemoteSetup.status(data: result.bytes, exitStatus: result.status)
            XCTAssertTrue(status.hooksConfigured); XCTAssertTrue(status.statusLineConfigured)
            XCTAssertTrue(status.telemetryConflict); XCTAssertFalse(status.telemetryConfigured)
            XCTAssertEqual(try read(file)["env"] as? [String: String], env)
            let display = ((try read(file)["hooks"] as? [String: [[String: Any]]])?["MessageDisplay"] ?? []).flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            XCTAssertEqual(display.count, 1); XCTAssertEqual(display.first?["async"] as? Bool, true, "Without Pacer telemetry the display observer must not block rendering")
        }
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let result = try runInstaller(home: fixture.home, environment: ["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "https://private-fixture.invalid"])
        XCTAssertTrue(try ClaudeRemoteSetup.status(data: result.bytes, exitStatus: result.status).telemetryConflict)
        XCTAssertNil(try read(fixture.home.appendingPathComponent("settings.json"))["env"])
    }

    func testMalformedSettingsAndSymlinksAbortWithoutChangingUserFiles() throws {
        let invalid = ["[]", "{broken", #"{"hooks":[]}"#, #"{"hooks":{"SessionStart":[{"hooks":"bad"}]}}"#,
                       #"{"env":{"X":1}}"#, #"{"statusLine":null}"#, #"{"custom":NaN}"#, #"{"custom":1,"custom":2}"#]
        for text in invalid {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let file = fixture.home.appendingPathComponent("settings.json"), original = Data(text.utf8)
            try original.write(to: file)
            let result = try runInstaller(home: fixture.home)
            XCTAssertEqual(result.value["error"] as? String, "invalidSettings")
            XCTAssertEqual(try Data(contentsOf: file), original)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("pacer").path))
        }
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let external = fixture.root.appendingPathComponent("external.json"), file = fixture.home.appendingPathComponent("settings.json")
        let original = Data(#"{"PRIVATE":"fixture"}"#.utf8); try original.write(to: external)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: external)
        let result = try runInstaller(home: fixture.home)
        XCTAssertEqual(result.value["error"] as? String, "unsafePath")
        XCTAssertEqual(try Data(contentsOf: external), original)
        XCTAssertFalse(String(decoding: result.bytes, as: UTF8.self).contains("PRIVATE"))
    }

    private func executable(in root: URL, code: String) throws -> URL {
        let file = root.appendingPathComponent("fixture-ssh")
        try Data(("#!/usr/bin/python3\n" + code).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        return file
    }

    private func checkRemoteInstaller(_ checks: String, runner: Data? = nil) throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.root.appendingPathComponent("probe.py")
        try runner?.write(to: fixture.root.appendingPathComponent("runner-source.py"))
        let setup = #"""
        import unittest.mock
        home = pathlib.Path(sys.argv[1])
        claude = home/'custom-claude'
        claude.mkdir()
        os.environ.update(HOME=str(home), PATH=str(home/'empty'), CODEX_BIN='', CODEX_HOME=str(home/'codex-home'))
        candidates = codex_candidates
        codex_candidates = lambda path: candidates(path, system_bins=())
        def find():
            return list(codex_candidates(snapshot_path(claude)))
        def probe():
            request = {'settings':{}, 'runner':'eA==', 'skill':'eA=='}
            return delegation_files(request, claude)
        def program(part, code=0, executable=True):
            path = home/part
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text('#!/bin/sh\n[ "$1 $2" = "login status" ] || exit 42\n'
                            '[ "$CODEX_HOME" = "$HOME/codex-home" ] || exit 42\n'
                            '[ "${PATH%%:*}" = "${0%/*}" ] || exit 42\n'
                            'printf "%s\\n" "$0" >> "$HOME/probes"\necho PRIVATE-login >&2\n'
                            f'exit {code}\n')
            path.chmod(0o700 if executable else 0o600)
            return path
        def calls():
            path = home/'probes'; lines = path.read_text().splitlines(); path.unlink()
            return lines
        """#
        let script = Data("__name__='fixture'\n".utf8) + (try ClaudeRemoteSetup.resources().installer) + Data(("\n" + setup + "\n" + checks).utf8)
        try script.write(to: file)
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3"); process.arguments = ["-S", file.path, fixture.root.path]
        process.standardError = output; process.standardOutput = output
        try process.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        let log = String(decoding: data, as: UTF8.self)
        XCTAssertEqual(process.terminationStatus, 0, log); XCTAssertFalse(log.contains("PRIVATE-login"))
    }

    func testNoninteractiveCodexDiscoveryUsesOnlyExecutablesAndNewestNodeVersion() throws {
        try checkRemoteInstaller(#"""
        assert probe() == ('codexMissing', None)
        old = program('.nvm/versions/node/v9.0.0/bin/codex')
        newest = program('.nvm/versions/node/v22.1.0/bin/codex')
        program('.nvm/versions/node/v23.0.0/bin/codex', executable=False)
        (home/'.local/bin/codex').mkdir(parents=True)
        assert find() == [str(newest)]
        newest.write_text('#!/usr/bin/env node\n')
        node = program('.nvm/versions/node/v22.1.0/bin/node'); node.write_text('#!/bin/sh\nexit 0\n')
        settings = probe()[1][0]
        assert settings['codex'] == str(newest) and settings['codexBinDirectory'] == str(newest.parent)
        for directory in ('.npm-global/bin','.volta/bin','.bun/bin'):
            fixed = program(directory+'/codex'); assert find()[0] == str(fixed); fixed.unlink()
        chosen = program('manual/codex'); os.environ['PATH'] = str(chosen.parent); assert find()[0] == str(chosen)
        os.environ['CODEX_BIN'] = str(old); assert find()[0] == str(old)
        """#)
    }

    func testClaudeShellSnapshotAndDistinctLoginProbesChooseTheSignedInCodex() throws {
        try checkRemoteInstaller(#"""
        login = program('login/codex', 1); shell = program('snapshot-bin/codex')
        os.environ['PATH'] = str(login.parent)
        folder = claude/'shell-snapshots'; folder.mkdir()
        older = folder/'snapshot-z.sh'; older.write_text('export PATH='+str(login.parent)+'\n'); os.utime(older, (1,1))
        snapshot = folder/'snapshot-a.sh'
        for quote in ('', '"', "'"):
            snapshot.write_text('export PATH='+quote+str(shell.parent)+':'+str(login.parent)+quote+'\n')
            state, files = probe()
            assert state == 'ready' and files[0]['codex'] == str(shell) and calls() == [str(shell)]
        override = program('override/codex'); os.environ['CODEX_BIN'] = str(override)
        assert probe()[1][0]['codex'] == str(override) and calls() == [str(override)]
        os.environ['CODEX_BIN'] = str(login)
        assert probe()[1][0]['codex'] == str(shell) and calls() == [str(login), str(shell)]
        # Distinct launchers later on the ordinary PATH also get their turn.
        snapshot.unlink(); older.unlink(); os.environ['CODEX_BIN'] = ''
        alias = home/'alias/codex'; alias.parent.mkdir(); alias.symlink_to(login)
        bins = [login, alias, program('second/codex', 2), program('third/codex', 2), program('fourth/codex', 2), shell]
        os.environ['PATH'] = ':'.join(str(p.parent) for p in bins)
        assert probe() == ('signedOut', None) and calls() == [str(p) for p in (login, *bins[2:5])]
        os.environ['PATH'] = ':'.join(str(p.parent) for p in (bins[2], alias, shell))
        assert probe()[1][0]['codex'] == str(shell) and calls() == [str(bins[2]), str(alias), str(shell)]
        os.environ['PATH'] = str(bins[2].parent)
        assert probe() == ('probeFailed', None) and calls() == [str(bins[2])]
        timeout = subprocess.TimeoutExpired('codex', 4)
        with unittest.mock.patch.object(subprocess, 'run', side_effect=timeout) as run:
            assert probe() == ('probeFailed', None)
            assert run.call_args[1]['timeout'] == 4
        os.environ['PATH'] += ':'+str(shell.parent)
        with unittest.mock.patch.object(subprocess, 'run', side_effect=[timeout, subprocess.CompletedProcess([], 0)]):
            assert probe()[1][0]['codex'] == str(shell)
        """#)
    }

    func testClaudeShellSnapshotReadsOnlyCompleteLiteralPathEntriesInItsBoundedPrefix() throws {
        try checkRemoteInstaller(#"""
        login = program('login/codex'); shell = program('bin with spaces/codex')
        os.environ['PATH'] = str(login.parent)
        folder = claude/'shell-snapshots'; folder.mkdir(); snapshot = folder/'snapshot-test.sh'
        bad = [program(part+'/codex').parent for part in ('$name', '`cmd`', 'bad\tentry', 'bad\x1bentry')]
        marker = home/'sourced'
        snapshot.write_text('touch '+str(marker)+'\nexport PATH="'+':'.join(map(str, bad+[shell.parent]))+':$PATH"\n')
        assert find() == [str(shell), str(login)] and not marker.exists()
        cwd = os.getcwd()
        with unittest.mock.patch.object(os, 'supports_fd', os.supports_fd - {os.scandir}):
            assert find() == [str(shell), str(login)] and not marker.exists()
        assert os.getcwd() == cwd
        literal = 'export PATH="'+str(shell.parent)+'"'
        older = folder/'snapshot-old.sh'; older.write_text(literal+'\n'); os.utime(older, (1,1))
        for invalid in (literal+'; touch '+str(marker), 'echo '+literal, "export PATH='"+str(shell.parent),
                        'export PATH="$(echo :'+str(shell.parent)+':)"'):
            snapshot.write_text(invalid+'\n'); assert find() == [str(login)] and not marker.exists()
        snapshot.write_bytes(literal.encode()+b'\n'+b'x'*SNAPSHOT_LIMIT)
        assert find()[0] == str(shell)
        prefix = b'export PATH='+str(program('literal/codex').parent).encode()
        snapshot.write_bytes(b'#'*(SNAPSHOT_LIMIT-len(prefix)-1)+b'\n'+prefix+b'X'*100+b'\n'+literal.encode()+b'\n')
        assert find() == [str(login)]
        snapshot.unlink(); external = home/'external.sh'; external.write_text(literal+'\n'); snapshot.symlink_to(external)
        assert find() == [str(login)]
        snapshot.unlink(); snapshot.write_text(literal+'\n'); attrs = list(snapshot.stat()); attrs[4] += 1
        fstat = os.fstat
        with unittest.mock.patch.object(os, 'fstat', side_effect=lambda fd: os.stat_result(attrs) if stat.S_ISREG(fstat(fd).st_mode) else fstat(fd)):
            assert find() == [str(login)]
        """#)
    }

    func testSnapshotPathSuppliesNodeForTheLoginProbeAndRunner() throws {
        try checkRemoteInstaller(#"""
        npm = program('npm/bin/codex'); npm.write_text('#!/usr/bin/env node\n')
        node = program('nvm/bin/node')
        node.write_text('#!/bin/sh\n'
                        '[ "$PATH" = "$HOME/npm/bin:$HOME/nvm/bin:$HOME/empty" ] || exit 42\n'
                        '[ "$CODEX_HOME" = "$HOME/codex-home" ] || exit 42\n'
                        '[ "$2 $3" = "login status" ]\n')
        folder = claude/'shell-snapshots'; folder.mkdir()
        (folder/'snapshot-test.sh').write_text('export PATH='+':'.join(map(str, (npm.parent, node.parent, npm.parent)))+'\n')
        runner = base64.b64encode((home/'runner-source.py').read_bytes()).decode()
        request = {'home':str(claude), 'hook':'eA==', 'installationID':str(uuid.uuid4()),
                   'delegation':{'settings':{}, 'runner':runner, 'skill':'eA=='}}
        assert install(request)['delegation'] == 'ready'
        root = claude/'pacer/codex'
        settings = json.loads((root/'config.json').read_text())
        assert settings['codex'] == str(npm) and settings['codexNodeBinDirectory'] == str(node.parent)
        reply = subprocess.check_output([sys.executable, '-S', str(root/'runner.py'), 'doctor'])
        assert json.loads(reply.decode())['login'] == 'ok'
        """#, runner: try XCTUnwrap(ClaudeCodexDelegation.runnerScript()))
    }

    func testSSHSetupPreservesHostPairingsAndRemovesItsOwn() throws {
        try checkRemoteInstaller(#"""
        root = claude/'pacer'; pairing = root/'codex'; plugin = root/'plugin'
        config = pairing/'config.json'; quota = pairing/'quota.json'; runner = pairing/'runner.py'
        skill = plugin/'pacer/skills/codex/SKILL.md'; manifest = root/'installation.json'
        pairing.mkdir(parents=True); skill.parent.mkdir(parents=True)
        settings = claude/'settings.json'
        settings.write_bytes(encoded({'enabledPlugins':{'pacer@pacer':True},
                                       'extraKnownMarketplaces':{'pacer':{'source':{'source':'directory','path':str(plugin)}}}}))
        request = {'home':str(claude), 'hook':'eA=='}
        pair = {'settings':{}, 'runner':'eA==', 'skill':'eA=='}
        first, second, stranger = [str(uuid.uuid4()) for _ in range(3)]
        def setup(owner, desired):
            return install(dict(request, installationID=owner, delegation=desired))['delegation']
        def receipt():
            return json.loads(manifest.read_text())
        codex_home = os.environ['CODEX_HOME']
        files = {config: b'{"model":"host"}', quota: b'{"remaining":80}', skill: b'host skill', runner: b'host runner'}
        for path, data in files.items(): path.write_bytes(data)
        for previous in ({}, {'delegationCodexHome':codex_home, 'sshDelegationOwned':False},
                         {'delegationCodexHome':codex_home, 'sshDelegationOwners':[]}):
            manifest.write_bytes(encoded(previous))
            with unittest.mock.patch.dict(globals(), signed_in_codex=unittest.mock.Mock(side_effect=AssertionError('foreign pairing'))):
                for desired in (None, pair):
                    assert setup(first, desired) == 'off'
                    assert all(path.read_bytes() == data for path, data in files.items())
                    assert json.loads(settings.read_text())['enabledPlugins']['pacer@pacer'] is True
        for path in files: path.unlink()
        program('.local/bin/codex')
        # Start with an SSH-managed plugin so losing its registration is visible too.
        settings.write_bytes(encoded({}))
        assert setup(first, pair) == 'ready'
        other_pair = dict(pair, settings={'model':'second'}, skill=base64.b64encode(b'second skill').decode())
        assert setup(second, other_pair) == 'ready'
        assert setup(second, other_pair) == 'ready'
        assert receipt()['sshDelegationOwners'] == sorted([first, second])
        assert json.loads(config.read_text())['model'] == 'second' and skill.read_bytes() == b'second skill'
        quota.write_bytes(b'{}')
        contents = {p:p.read_bytes() for p in (config, skill, quota, runner, settings, manifest)}
        assert setup(stranger, None) == 'off'
        assert all(p.read_bytes() == data for p, data in contents.items())
        assert setup(second, None) == 'off'
        assert receipt()['sshDelegationOwners'] == [first]
        assert all(p.read_bytes() == data for p, data in contents.items() if p != manifest)
        assert json.loads(settings.read_text())['enabledPlugins']['pacer@pacer'] is True
        assert setup(first, None) == 'off'
        assert not any(p.exists() for p in (config, skill, quota)) and runner.is_file()
        assert not json.loads(settings.read_text()).get('enabledPlugins')
        assert receipt()['sshDelegationOwners'] == [] and receipt()['delegationCodexHome'] == codex_home
        for convert, owned_flag in ((True, True), (False, True), (False, False)):
            assert setup(first, pair) == 'ready'
            record = receipt()
            del record['sshDelegationOwners']
            if owned_flag: record['sshDelegationOwned'] = True
            manifest.write_bytes(encoded(record))
            if convert:
                assert setup(second, other_pair) == 'ready'
                assert receipt()['sshDelegationOwners'] == [second] and 'sshDelegationOwned' not in receipt()
                assert setup(first, None) == 'off' and config.exists()
            quota.write_bytes(b'{}')
            assert setup(second, None) == 'off'
            assert not any(path.exists() for path in (config, skill, quota)) and runner.is_file()
            record = json.loads(manifest.read_text())
            assert record['sshDelegationOwners'] == [] and record['delegationCodexHome'] == codex_home
        from concurrent.futures import ThreadPoolExecutor
        with ThreadPoolExecutor(max_workers=2) as pool:
            assert list(pool.map(lambda owner: setup(owner, pair), (first, second))) == ['ready', 'ready']
        assert receipt()['sshDelegationOwners'] == sorted([first, second]) and config.is_file()
        """#)
    }

    func testSSHSkillAndRingUseIndependentSwitchesAndTheHostsCodex() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let home = fixture.home, cli = fixture.root.appendingPathComponent("codex"), code = fixture.root.appendingPathComponent("login-code")
        let codexHome = fixture.root.appendingPathComponent("Codex home")
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: false)
        let sentinel = "PRIVATE standing instruction"
        let program = try executable(in: fixture.root, code: """
        import os, pathlib, sys
        root=pathlib.Path(__file__).resolve().parent
        bins=[str(root/str(i)) for i in range(3)]
        os.environ.update(HOME=str(root),PATH=':'.join(bins+['/usr/bin','/bin']),CODEX_BIN=str(root/'codex'),CODEX_HOME=str(root/'env-home'))
        command=sys.argv[-1]
        assert 'PRIVATE' not in command
        version=root/'python-version'
        if version.exists():
            import shlex
            args=shlex.split(command);sys.argv=['installer',args[-1]]
            sys.version_info=tuple(map(int,version.read_text().split('.')))
            exec(args[3])
        else:os.execl('/bin/sh','sh','-c',command)
        """)
        let setup = ClaudeRemoteSetup(executable: program, installationDirectory: fixture.root)
        let skill = ClaudeCodexDelegation.skillURL(home: home), runner = ClaudeCodexDelegation.runnerURL(home: home)
        let config = ClaudeCodexDelegation.configURL(home: home), manifest = home.appendingPathComponent("pacer/plugin/pacer/.claude-plugin/plugin.json")
        var settings = ClaudeCodexDelegation.Settings(codex: "/local-only", instructions: sentinel, quotaFloor: 20)
        func apply(_ ring: Bool, pair: Bool = true, hint: String? = nil) async throws -> ClaudeRemoteSetup.DelegationStatus {
            let desired = pair ? ClaudeRemoteSetup.Delegation(settings: settings, remoteCodexHome: hint) : nil
            let status = try await setup.install(target: self.target, requireHome: true, progressRing: ring, delegation: desired)
            XCTAssertTrue(status.hooksConfigured)
            return status.delegation
        }
        var result: ClaudeRemoteSetup.DelegationStatus
        try Data("""
        #!/bin/sh
        test "$1 $2" = 'login status' || exit 2
        echo 'PRIVATE login output'
        cat >/dev/null
        exit "$(cat "$HOME/login-code")"
        """.utf8).write(to: cli)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: cli.path)
        // Failed probes may try four launchers. Keep all four inside the fixture.
        for i in 0..<3 {
            let bin = fixture.root.appendingPathComponent(String(i))
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
            try FileManager.default.copyItem(at: cli, to: bin.appendingPathComponent("codex"))
        }
        for (exit, expected) in [("1", ClaudeRemoteSetup.DelegationStatus.signedOut), ("2", .probeFailed)] {
            try Data(exit.utf8).write(to: code)
            result = try await apply(false); XCTAssertEqual(result, expected)
        }
        try Data("0".utf8).write(to: code)
        let version = fixture.root.appendingPathComponent("python-version")
        try Data("3.5.10".utf8).write(to: version)
        do {
            _ = try await apply(false)
            XCTFail("The installer requires Python 3.6 or later")
        } catch {
            XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .setupFailed)
        }
        try Data("3.6.8".utf8).write(to: version)
        result = try await apply(false); XCTAssertEqual(result, .ready)
        try FileManager.default.removeItem(at: version)
        result = try await apply(false); XCTAssertEqual(result, .ready)
        XCTAssertEqual(try read(config)["codexHome"] as? String, fixture.root.appendingPathComponent("env-home").path)
        settings.trigger = .command
        result = try await apply(true, hint: codexHome.path); XCTAssertEqual(result, .ready)
        let installed = try read(config)
        XCTAssertEqual(installed["codexHome"] as? String, codexHome.path); XCTAssertEqual(installed["codex"] as? String, cli.path)
        XCTAssertNil(installed["quotaFloor"]); XCTAssertEqual(installed["instructions"] as? String, sentinel)
        let command = try XCTUnwrap(installed["command"] as? String)
        XCTAssertEqual(try Data(contentsOf: skill), ClaudeCodexDelegation.skill(command: command, trigger: .command))
        XCTAssertEqual(try Data(contentsOf: runner), ClaudeCodexDelegation.runnerScript())
        XCTAssertNotNil(try read(manifest)["mcpServers"])
        func inode(_ url: URL) throws -> NSNumber? { try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber }
        let files = [config, runner, skill, manifest, home.appendingPathComponent("settings.json"), home.appendingPathComponent("pacer/installation.json")]
        let before = try files.map(inode)
        _ = try await apply(true, hint: codexHome.path)
        XCTAssertEqual(try files.map(inode), before)
        for file in files.dropFirst() { XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(sentinel)) }
        var target = RemoteActivityTarget(id: "fixture", name: "Reporter", alias: "fixture", home: "~/.claude")
        target.usesDelegationCodexHome = true
        let enabled = try await CodexRemoteProgressSetup.install(target: target, enabled: true, transport: setup)
        XCTAssertTrue(enabled.configured)
        let toml = codexHome.appendingPathComponent("config.toml")
        XCTAssertTrue(try String(contentsOf: toml, encoding: .utf8).contains("mcp_servers.pacer_progress"))
        _ = try await apply(false, hint: codexHome.path)
        XCTAssertNil(try read(manifest)["mcpServers"])
        let settingsURL = home.appendingPathComponent("settings.json")
        XCTAssertNil((try read(settingsURL)["permissions"] as? [String: Any])?["allow"])
        _ = try await apply(true, pair: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: skill.path)); XCTAssertFalse(FileManager.default.fileExists(atPath: config.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: runner.path)); XCTAssertNotNil(try read(manifest)["mcpServers"])
        _ = try await CodexRemoteProgressSetup.install(target: target, enabled: false, transport: setup)
        XCTAssertFalse(((try? String(contentsOf: toml, encoding: .utf8)) ?? "").contains("mcp_servers.pacer_progress"))
        let standard = fixture.root.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: standard, withIntermediateDirectories: false)
        var shared = RemoteActivityTarget(id: "fixture", name: "Reporter", alias: "fixture", home: "~/.codex")
        shared.additionalDelegationReporter = true
        _ = try await apply(false, hint: codexHome.path)
        _ = try await CodexRemoteProgressSetup.install(target: shared, enabled: true, transport: setup)
        let standardTOML = standard.appendingPathComponent("config.toml")
        XCTAssertTrue(try String(contentsOf: standardTOML, encoding: .utf8).contains("mcp_servers.pacer_progress"))
        XCTAssertTrue(try String(contentsOf: toml, encoding: .utf8).contains("mcp_servers.pacer_progress"))
        _ = try await apply(false, pair: false)
        shared.additionalDelegationReporter = false
        _ = try await CodexRemoteProgressSetup.install(target: shared, enabled: true, transport: setup)
        XCTAssertFalse(((try? String(contentsOf: toml, encoding: .utf8)) ?? "").contains("mcp_servers.pacer_progress"))
        XCTAssertTrue(try String(contentsOf: standardTOML, encoding: .utf8).contains("mcp_servers.pacer_progress"))
        XCTAssertNil(try read(settingsURL)["enabledPlugins"])
        var foreign = try read(settingsURL)
        foreign["extraKnownMarketplaces"] = ["pacer": ["source": ["source": "directory", "path": "/user/other"]]]
        try write(foreign, to: settingsURL)
        result = try await apply(false); XCTAssertEqual(result, .pluginConflict)
        result = try await apply(true); XCTAssertEqual(result, .pluginConflict)
        XCTAssertTrue(NSDictionary(dictionary: try read(settingsURL)).isEqual(to: foreign))
        await setup.shutdown()
    }

    func testSSHStopUsesTheBoundLedgerAndRefusesUnsafeFiles() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let base = fixture.home.appendingPathComponent("pacer/codex/runs/owner")
        let name = "20261201-120000-task-123"
        let directory = base.appendingPathComponent(name), meta = directory.appendingPathComponent("meta.json")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let argsFile = fixture.root.appendingPathComponent("command")
        let program = try executable(in: fixture.root, code: """
        import os,pathlib,sys
        root=pathlib.Path(__file__).resolve().parent
        os.environ['HOME']=str(root)
        (root/'command').write_text(sys.argv[-1])
        os.execl('/bin/sh','sh','-c',sys.argv[-1])
        """)
        let setup = ClaudeRemoteSetup(executable: program)
        let host = RemoteActivityTarget(id: ConnectionSource.sshPrefix + "fixture", name: "fixture", alias: "fixture", home: "~/.claude")
        let token = "769e56780e3c85040f6a1362d1330fe597a1a0bc4f989090f8da644d855e8055"
        let ref = ClaudeCodexDelegation.RunReference.ssh(sourceID: host.id, session: "owner", run: token)
        var run: [String: Any] = ["session":"owner", "mode":"task", "status":"running", "created":1, "label":"PRIVATE"]
        try write(run, to: meta)
        let marker = directory.appendingPathComponent("stop")
        let first = try await setup.stopDelegation(target: host, reference: ref)
        let inode = try FileManager.default.attributesOfItem(atPath: marker.path)[.systemFileNumber] as? NSNumber
        let second = try await setup.stopDelegation(target: host, reference: ref)
        XCTAssertTrue(first && second)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: marker.path)[.systemFileNumber] as? NSNumber, inode)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "pacer")
        try FileManager.default.removeItem(at: marker)
        run["status"] = "ok"; try write(run, to: meta)
        let ended = try await setup.stopDelegation(target: host, reference: ref)
        XCTAssertFalse(ended); XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        // Exercise the exact program sent through the transport, including host-side
        // validation for requests that cannot be constructed through Swift.
        let checks = #"""
        import os,pathlib,shlex,sys,unittest.mock
        home=pathlib.Path(sys.argv[1]);os.environ['HOME']=str(home)
        command=shlex.split((home/'command').read_text())
        exec(command[3],globals())
        session='owner';name='20261201-120000-task-123';rid=run_identifier(session,name)
        root=home/'.claude/pacer/codex/runs';folder=root/session/name;meta=folder/'meta.json';stop=folder/'stop'
        row=json.loads(meta.read_text());row.update(status='running',runner={'pid':os.getpid()});meta.write_text(json.dumps(row))
        cwd=os.getcwd()
        with unittest.mock.patch.object(os,'supports_fd',os.supports_fd-{os.scandir}):
            assert deliver(session,rid) and stop.read_bytes()==b'pacer'
        assert os.getcwd()==cwd
        stop.unlink()
        def refused(s=session, key=rid):
            try: return not deliver(s,key)
            except (OSError, ValueError): return True
        with unittest.mock.patch.object(os,'kill',side_effect=ProcessLookupError(errno.ESRCH,'gone')):
            assert refused() and not stop.exists()
        actual_running=running
        def ends_after_read(*args):
            was_running=actual_running(*args)
            meta.write_text(json.dumps(dict(row,status='ok')))
            return was_running
        with unittest.mock.patch.dict(globals(),running=ends_after_read):
            assert refused() and not stop.exists()
        meta.write_text(json.dumps(row))
        assert refused('../owner') and refused(key='../stop')
        (root/'other').mkdir();assert refused('other')
        wrong=root/'other'/name;wrong.mkdir();(wrong/'meta.json').write_bytes(meta.read_bytes())
        assert refused('other',run_identifier('other',name)) and not (wrong/'stop').exists()
        rows=[folder,folder.parent,root,root.parent,home/'.claude/pacer',home/'.claude',meta]
        for path in rows:
            saved=path.with_name(path.name+'-saved');path.rename(saved);path.symlink_to(saved)
            try: assert refused() and not stop.exists()
            finally: path.unlink();saved.rename(path)
        outside=home/'outside';outside.write_text('private')
        stop.symlink_to(outside);assert refused() and outside.read_text()=='private';stop.unlink()
        # Model a foreign uid without requiring chown or elevated permissions.
        actual=os.fstat
        stop.write_bytes(b'pacer')
        for path in rows+[home,stop]:
            ino=path.stat().st_ino
            def foreign(fd):
                attrs=actual(fd)
                if attrs.st_ino!=ino: return attrs
                fields=list(attrs);fields[4]=os.getuid()+1
                return os.stat_result(fields)
            with unittest.mock.patch.object(os,'fstat',foreign):
                assert refused() and stop.read_bytes()==b'pacer'
        stop.unlink()
        bad=folder.with_name('unrelated-task-123');folder.rename(bad)
        assert refused(key=run_identifier(session,bad.name)) and not (bad/'stop').exists()
        """#
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-S", "-c", "__name__='fixture'\n" + checks, fixture.root.path]
        process.standardOutput = pipe; process.standardError = pipe
        try process.run(); let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: data, as: UTF8.self))
        XCTAssertFalse(try String(contentsOf: argsFile, encoding: .utf8).contains("PRIVATE"))
    }

    private func waitForPID(_ file: URL) async throws -> Int32 {
        var started: Int32?
        try await TestWait.until {
            if let bytes = try? String(contentsOf: file, encoding: .utf8), let pid = Int32(bytes) { started = pid }
            return started != nil
        }
        if let started { return started }
        XCTFail("owned setup process did not start"); throw ClaudeRemoteSetup.Failure.setupFailed
    }

    private func assertExited(_ pid: Int32) async throws {
        if try await TestWait.until({ Darwin.kill(pid, 0) != 0 && errno == ESRCH }) { return }
        XCTFail("owned setup process remained alive")
        _ = Darwin.kill(pid, SIGKILL)
    }

    func testRealSubprocessSuccessAndBoundedOutput() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = try executable(in: fixture.root, code: "print('\(success)')\n")
        let setup = ClaudeRemoteSetup(executable: file, timeout: 1, installationDirectory: fixture.root)
        let status = try await setup.install(target: target)
        XCTAssertTrue(status.hooksConfigured)
        _ = try executable(in: fixture.root, code: "import sys\nsys.stdout.write('x'*10000)\nsys.stdout.flush()\n")
        do { _ = try await setup.install(target: target); XCTFail("oversized setup response was accepted") }
        catch { XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .invalidResponse) }
        await setup.shutdown()
    }

    func testTimeoutAndExplicitShutdownKillOnlyOwnedSetupSubprocess() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let destination = target
        let pidFile = fixture.root.appendingPathComponent("pid")
        // A JSON string is not a Python string literal: JSONSerialization may
        // escape path separators as \/, which Python preserves as backslashes.
        let pidPath = Data(pidFile.path.utf8).base64EncodedString()
        let hanging = "import base64,os,signal,time\nsignal.signal(signal.SIGTERM,signal.SIG_IGN)\nwith open(base64.b64decode('\(pidPath)').decode(),'w') as handle: handle.write(str(os.getpid()))\nwhile True: time.sleep(0.1)\n"
        let file = try executable(in: fixture.root, code: hanging)
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/usr/bin/env"); unrelated.arguments = ["python3", "-c", "import time;time.sleep(30)"]
        unrelated.standardOutput = FileHandle.nullDevice; unrelated.standardError = FileHandle.nullDevice
        // Cleanup never waits for Foundation's exit notice: in one full run it never
        // came, the helper was already gone, and the suite hung for 25 minutes.
        try unrelated.run(); defer { if unrelated.isRunning { _ = Darwin.kill(unrelated.processIdentifier, SIGKILL) } }
        // Include a cold interpreter launch in the fixture budget. A 600 ms
        // deadline could kill it before the PID/ignored-SIGTERM marker, testing
        // startup scheduling instead of cleanup of an already hung peer.
        let setup = ClaudeRemoteSetup(executable: file, timeout: 1.5, installationDirectory: fixture.root), started = ProcessInfo.processInfo.systemUptime
        let timedTask = Task { try await setup.install(target: destination) }
        defer { timedTask.cancel() }
        let timedPID = try await waitForPID(pidFile)
        do { _ = try await timedTask.value; XCTFail("hanging setup did not time out") }
        catch { XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .timedOut) }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - started, 3)
        try await assertExited(timedPID); XCTAssertTrue(unrelated.isRunning)
        try FileManager.default.removeItem(at: pidFile)
        let cancellable = ClaudeRemoteSetup(executable: file, timeout: 15, installationDirectory: fixture.root)
        let task = Task { try await cancellable.install(target: destination) }
        defer { task.cancel() }
        let cancelPID = try await waitForPID(pidFile)
        await cancellable.shutdown()
        do { _ = try await task.value; XCTFail("shutdown did not cancel setup") }
        catch { XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .cancelled) }
        try await assertExited(cancelPID); XCTAssertTrue(unrelated.isRunning)
        try FileManager.default.removeItem(at: pidFile)
        let cancelledTask = Task { try await cancellable.install(target: destination) }
        defer { cancelledTask.cancel() }
        let taskPID = try await waitForPID(pidFile)
        cancelledTask.cancel()
        do { _ = try await cancelledTask.value; XCTFail("task cancellation did not stop setup") }
        catch { XCTAssertEqual(error as? ClaudeRemoteSetup.Failure, .cancelled) }
        try await assertExited(taskPID); XCTAssertTrue(unrelated.isRunning)
    }
}
