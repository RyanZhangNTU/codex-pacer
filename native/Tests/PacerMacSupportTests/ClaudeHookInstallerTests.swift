import XCTest
import PacerMacSupport
@testable import PacerCore

final class ClaudeHookInstallerTests: XCTestCase {
    private let eventNames = ["SessionStart", "UserPromptSubmit", "PreCompact", "PostCompact", "PreToolUse", "PostToolUse", "PostToolUseFailure",
                              "PermissionRequest", "PermissionDenied", "Stop", "StopFailure", "SessionEnd", "Notification", "SubagentStart",
                              "SubagentStop", "Elicitation", "ElicitationResult"]

    private func fixture() throws -> (root: URL, home: URL) {
        let root = URL(fileURLWithPath: "/private/tmp/pacer-claude-hooks-" + UUID().uuidString)
        let home = root.appendingPathComponent(".claude")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return (root, home)
    }

    private func write(_ value: [String: Any], to url: URL) throws {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: url)
    }

    private func read(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func commandEntries(_ settings: [String: Any], event: String, command: String) -> [[String: Any]] {
        let groups = (settings["hooks"] as? [String: [[String: Any]]])?[event] ?? []
        return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
            .filter { $0["type"] as? String == "command" && $0["command"] as? String == command }
    }

    private func installedCommand(_ settings: [String: Any], event: String = "SessionStart") throws -> String {
        let groups = try XCTUnwrap((settings["hooks"] as? [String: [[String: Any]]])?[event])
        let entries = groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }
        return try XCTUnwrap(entries.first { ($0["command"] as? String)?.contains("/pacer/hook.py'") == true }?["command"] as? String)
    }

    func testMacDefaultCommandBytesAndOwnershipRemainUnchanged() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let home = fixture.root.appendingPathComponent("Claude O'Neil $literal", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try ClaudeHookInstaller.install(home: home)
        func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let hook = "python3 -S " + quote(home.appendingPathComponent("pacer/hook.py").path) + " hook " + quote(home.path)
        let line = "python3 -S " + quote(home.appendingPathComponent("pacer/hook.py").path) + " statusline " + quote(home.path)
        var settings = try read(home.appendingPathComponent("settings.json"))
        for event in eventNames {
            let entries = commandEntries(settings, event: event, command: hook)
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?["timeout"] as? Int, 5)
            XCTAssertNil(entries.first?["async"])
        }
        XCTAssertEqual((settings["statusLine"] as? [String: Any])?["command"] as? String, line)
        let packaged = try XCTUnwrap(L10n.sharedResourceBundle.url(forResource: "claude_hook", withExtension: "py"))
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("pacer/hook.py")), try Data(contentsOf: packaged))
        let windows = "cmd.exe /D/C call \"C:/synthetic/ClaudeRuntime/3.14.10-90905e64a840/python.exe\" \"-S\" \"" + home.appendingPathComponent("pacer/hook.py").path + "\" \"hook\" \"" + home.path + "\""
        let otherWindowsForms = [
            "C:/synthetic/ClaudeRuntime/3.14.10-90905e64a840/python.exe -S C:/synthetic/Claude/pacer/hook.py hook C:/synthetic/Claude",
            "C:/SYNTHE~1/CLAUDE~1/31410~1/python.exe -S C:/SYNTHE~1/CLAUDE/pacer/hook.py hook C:/SYNTHE~1/CLAUDE",
            "C:/Windows/System32/WindowsPowerShell/v1.0/powershell.exe -NoLogo -NoProfile -NonInteractive -ExecutionPolicy RemoteSigned -File \"C:/synthetic/ClaudeRuntime/3.14.10-90905e64a840/pacer-launch.ps1\" \"C:/synthetic/ClaudeRuntime/3.14.10-90905e64a840/python.exe\" \"no-site\" \"C:/synthetic/Claude/pacer/hook.py\" \"hook\" \"C:/synthetic/Claude\""
        ]
        var hooks = try XCTUnwrap(settings["hooks"] as? [String: [[String: Any]]])
        hooks["Stop", default: []].append(["hooks": [["type": "command", "command": windows]]])
        for command in otherWindowsForms { hooks["Stop", default: []].append(["hooks": [["type": "command", "command": command]]]) }
        settings["hooks"] = hooks; try write(settings, to: home.appendingPathComponent("settings.json"))
        try ClaudeHookInstaller.uninstall(home: home)
        XCTAssertEqual(commandEntries(try read(home.appendingPathComponent("settings.json")), event: "Stop", command: windows).count, 1,
            "Windows ownership is opt-in; the unchanged Mac policy preserves this foreign command")
        for command in otherWindowsForms {
            XCTAssertEqual(commandEntries(try read(home.appendingPathComponent("settings.json")), event: "Stop", command: command).count, 1,
                "The default Mac policy also preserves direct, short-path and PowerShell Windows commands")
        }
    }
    func testInstallUninstallPreservesUnrelatedHooksEnvironmentAndStatusLineOptions() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        let originalGroup: [String: Any] = ["matcher": "Bash", "customGroupOption": "retained",
            "hooks": [["type": "command", "command": "printf user-hook", "timeout": 20],
                      ["type": "prompt", "prompt": "User supplied rule"]]]
        let originalLine: [String: Any] = ["type": "command", "command": "printf user-status", "padding": 4, "customOption": "retained"]
        let original: [String: Any] = ["hooks": ["PreToolUse": [originalGroup], "FutureHook": [["hooks": [["type": "command", "command": "printf future-hook"]]]]],
            "env": ["USER_OPTION": "retained", "CLAUDE_CODE_ENABLE_TELEMETRY": "1"],
            "statusLine": originalLine, "permissions": ["allow": ["Read"]], "customSetting": ["enabled": true]]
        try write(original, to: file)
        let status = try ClaudeHookInstaller.install(home: fixture.home)
        XCTAssertTrue(status.hooksConfigured)
        XCTAssertTrue(status.telemetryConfigured)
        XCTAssertTrue(status.statusLineConfigured)
        XCTAssertFalse(status.telemetryConflict)
        let installed = try read(file), command = try installedCommand(installed)
        for event in eventNames { XCTAssertEqual(commandEntries(installed, event: event, command: command).count, 1, event) }
        XCTAssertTrue(command.hasPrefix("python3 -S "), "The standard-library adapter skips site-packages startup")
        XCTAssertNil((installed["hooks"] as? [String: Any])?["MessageDisplay"], "Numeric telemetry reports TTFT; Claude must not wait on display batches")
        let preTool = try XCTUnwrap((installed["hooks"] as? [String: [[String: Any]]])?["PreToolUse"]?.first)
        XCTAssertTrue(NSDictionary(dictionary: preTool).isEqual(to: originalGroup))
        let line = try XCTUnwrap(installed["statusLine"] as? [String: Any])
        XCTAssertEqual(line["padding"] as? Int, 4)
        XCTAssertEqual(line["customOption"] as? String, "retained")
        XCTAssertNotEqual(line["command"] as? String, originalLine["command"] as? String)
        XCTAssertEqual((installed["env"] as? [String: String])?["USER_OPTION"], "retained")
        XCTAssertTrue(NSDictionary(dictionary: installed["permissions"] as? [String: Any] ?? [:]).isEqual(to: original["permissions"] as? [String: Any] ?? [:]))
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: original))
        XCTAssertFalse(ClaudeHookInstaller.status(home: fixture.home))
    }

    func testRepeatedInstallHasOneExactOwnedHookAndRestoresOriginalRendererOnce() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        let original: [String: Any] = ["statusLine": ["type": "command", "command": "printf original", "padding": 2],
                                       "env": ["OTEL_TRACES_EXPORT_INTERVAL": "1000", "USER_OPTION": "retained"]]
        try write(original, to: file)
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let first = try read(file), command = try installedCommand(first)
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let second = try read(file)
        XCTAssertTrue(NSDictionary(dictionary: first).isEqual(to: second))
        for event in eventNames { XCTAssertEqual(commandEntries(second, event: event, command: command).count, 1, event) }
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: original))
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: original))
    }

    func testPromptEntryWithMatchingCommandIsNeverTreatedAsOwnedCommandHook() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let command = try installedCommand(read(file))
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        let original: [String: Any] = ["hooks": ["SessionStart": [["matcher": "fixture", "hooks": [["type": "prompt", "prompt": "User supplied rule", "command": command]]]]]]
        try write(original, to: file)
        let status = try ClaudeHookInstaller.install(home: fixture.home)
        XCTAssertTrue(status.hooksConfigured)
        XCTAssertEqual(commandEntries(try read(file), event: "SessionStart", command: command).count, 1)
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: original))
    }

    func testConflictingTelemetryRemainsUntouchedWhileLifecycleHooksAreInstalled() throws {
        for conflict in [
            ["OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://127.0.0.1:54321/v1/traces", "USER_OPTION": "retained"],
            ["OTEL_EXPORTER_OTLP_HEADERS": "Fixture header value", "USER_OPTION": "retained"],
            ["OTEL_TRACES_EXPORTER": "console", "USER_OPTION": "retained"]
        ] {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let file = fixture.home.appendingPathComponent("settings.json")
            try write(["env": conflict], to: file)
            let status = try ClaudeHookInstaller.install(home: fixture.home)
            XCTAssertTrue(status.hooksConfigured)
            XCTAssertFalse(status.telemetryConfigured)
            XCTAssertTrue(status.telemetryConflict)
            XCTAssertEqual(try read(file)["env"] as? [String: String], conflict)
            let display = commandEntries(try read(file), event: "MessageDisplay", command: try installedCommand(read(file)))
            XCTAssertEqual(display.count, 1); XCTAssertEqual(display.first?["async"] as? Bool, true)
            try ClaudeHookInstaller.uninstall(home: fixture.home)
            XCTAssertEqual(try read(file)["env"] as? [String: String], conflict)
        }
    }

    func testMigrationRewritesOnlyOwnedLegacyEntriesAndRefreshesAdapter() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json"), script = fixture.home.appendingPathComponent("pacer/hook.py")
        func quoted(_ value: String) -> String { "'" + value + "'" }
        let legacy = "python3 " + quoted(script.path) + " hook " + quoted(fixture.home.path)
        let legacyLine = "python3 " + quoted(script.path) + " statusline " + quoted(fixture.home.path)
        let userGroup: [String: Any] = ["matcher": "Bash", "hooks": [["type": "command", "command": "printf user-hook"]]]
        var hooks: [String: Any] = [:]
        for event in eventNames + ["MessageDisplay"] where event != "Stop" {
            hooks[event] = (event == "PreToolUse" ? [userGroup] : []) + [["hooks": [["type": "command", "command": legacy, "timeout": 5]]]]
        }
        let env = ["CLAUDE_CODE_ENABLE_TELEMETRY": "1", "CLAUDE_CODE_ENHANCED_TELEMETRY_BETA": "1", "OTEL_TRACES_EXPORTER": "otlp",
                   "OTEL_EXPORTER_OTLP_TRACES_PROTOCOL": "http/json", "OTEL_EXPORTER_OTLP_TRACES_ENDPOINT": "http://127.0.0.1:4319/v1/traces",
                   "OTEL_TRACES_EXPORT_INTERVAL": "1000"]
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try write(["hooks": hooks, "env": env, "statusLine": ["type": "command", "command": legacyLine, "padding": 2]], to: file)
        try write(["version": 1, "addedEnvironment": env, "previousStatusLine": NSNull()], to: fixture.home.appendingPathComponent("pacer/installation.json"))
        try Data("old adapter".utf8).write(to: script)
        XCTAssertFalse(ClaudeHookInstaller.details(home: fixture.home).hooksConfigured, "A removed required event stays missing")
        XCTAssertTrue(ClaudeHookInstaller.migrate(home: fixture.home))
        let migrated = try read(file), command = try installedCommand(migrated)
        XCTAssertTrue(command.hasPrefix("python3 -S "))
        for event in eventNames where event != "Stop" {
            XCTAssertEqual(commandEntries(migrated, event: event, command: command).count, 1, event)
            XCTAssertTrue(commandEntries(migrated, event: event, command: legacy).isEmpty, event)
        }
        let migratedHooks = try XCTUnwrap(migrated["hooks"] as? [String: [[String: Any]]])
        XCTAssertNil(migratedHooks["Stop"], "Migration never re-adds an event the user removed")
        XCTAssertNil(migratedHooks["MessageDisplay"])
        XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap(migratedHooks["PreToolUse"]?.first)).isEqual(to: userGroup))
        let line = try XCTUnwrap(migrated["statusLine"] as? [String: Any])
        XCTAssertEqual(line["padding"] as? Int, 2); XCTAssertTrue((line["command"] as? String)?.hasPrefix("python3 -S ") == true)
        XCTAssertEqual(migrated["env"] as? [String: String], env)
        XCTAssertNotEqual(try Data(contentsOf: script), Data("old adapter".utf8))
        XCTAssertFalse(ClaudeHookInstaller.migrate(home: fixture.home), "A current installation is left untouched")
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        let removed = try read(file)
        XCTAssertEqual(commandEntries(removed, event: "PreToolUse", command: command).count, 0)
        XCTAssertTrue(NSDictionary(dictionary: try XCTUnwrap((removed["hooks"] as? [String: [[String: Any]]])?["PreToolUse"]?.first)).isEqual(to: userGroup))
        XCTAssertNil(removed["statusLine"]); XCTAssertNil(removed["env"])
    }
    /// The island runs this on every Claude start, so a current home must see
    /// no writes and a Mac without Claude must not gain a Claude home.
    func testEnsureInstalledSkipsMissingHomeAndWritesOnlyWhenNeeded() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let absent = fixture.root.appendingPathComponent("absent/.claude")
        XCTAssertEqual(ClaudeHookInstaller.ensureInstalled(home: absent), .missingHome)
        XCTAssertFalse(FileManager.default.fileExists(atPath: absent.deletingLastPathComponent().path))

        let file = fixture.home.appendingPathComponent("settings.json")
        try write(["env": ["USER_SETTING": "retained"]], to: file)
        XCTAssertEqual(ClaudeHookInstaller.ensureInstalled(home: fixture.home), .installed)
        XCTAssertTrue(ClaudeHookInstaller.details(home: fixture.home).hooksConfigured)
        XCTAssertEqual((try read(file)["env"] as? [String: String])?["USER_SETTING"], "retained")
        let paths = [file, fixture.home.appendingPathComponent("pacer/installation.json"), fixture.home.appendingPathComponent("pacer/hook.py")]
        func identities() throws -> [String] {
            try paths.map { path in
                let inode = (try FileManager.default.attributesOfItem(atPath: path.path)[.systemFileNumber] as? NSNumber)?.intValue ?? -1
                return "\(try Data(contentsOf: path).base64EncodedString()):\(inode)"
            }
        }
        let installed = try identities()
        XCTAssertEqual(ClaudeHookInstaller.ensureInstalled(home: fixture.home), .current)
        XCTAssertEqual(try identities(), installed, "A current installation is not rewritten")

        var settings = try read(file), hooks = try XCTUnwrap(settings["hooks"] as? [String: Any])
        hooks.removeValue(forKey: "Stop"); settings["hooks"] = hooks
        try write(settings, to: file)
        XCTAssertEqual(ClaudeHookInstaller.ensureInstalled(home: fixture.home), .installed, "A missing required hook is restored")
        XCTAssertTrue(ClaudeHookInstaller.details(home: fixture.home).hooksConfigured)

        try Data("{broken".utf8).write(to: file)
        XCTAssertEqual(ClaudeHookInstaller.ensureInstalled(home: fixture.home), .failed)
        XCTAssertEqual(try Data(contentsOf: file), Data("{broken".utf8), "Invalid settings are never overwritten")
    }

    func testInstallReportsAvailableUpdateUntilLegacyEntriesAreReplaced() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        XCTAssertFalse(ClaudeHookInstaller.details(home: fixture.home).updateAvailable)
        var settings = try read(file), hooks = try XCTUnwrap(settings["hooks"] as? [String: [[String: Any]]])
        let command = try installedCommand(settings), legacy = command.replacingOccurrences(of: "python3 -S ", with: "python3 ")
        hooks["Stop"] = [["hooks": [["type": "command", "command": legacy, "timeout": 5]]]]; settings["hooks"] = hooks
        try write(settings, to: file)
        let outdated = ClaudeHookInstaller.details(home: fixture.home)
        XCTAssertTrue(outdated.hooksConfigured); XCTAssertTrue(outdated.updateAvailable)
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        XCTAssertFalse(ClaudeHookInstaller.details(home: fixture.home).updateAvailable)
        XCTAssertEqual(commandEntries(try read(file), event: "Stop", command: command).count, 1)
    }
    func testUninstallKeepsSettingsChangedAfterInstallation() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        var changed = try read(file), env = try XCTUnwrap(changed["env"] as? [String: String])
        env["OTEL_TRACES_EXPORT_INTERVAL"] = "2500"; env["USER_OPTION"] = "new value"; changed["env"] = env
        let newerLine: [String: Any] = ["type": "command", "command": "printf newer-renderer", "padding": 8]
        changed["statusLine"] = newerLine
        try write(changed, to: file)
        try ClaudeHookInstaller.uninstall(home: fixture.home)
        let removed = try read(file)
        XCTAssertEqual(removed["env"] as? [String: String], ["OTEL_TRACES_EXPORT_INTERVAL": "2500", "USER_OPTION": "new value"])
        XCTAssertTrue(NSDictionary(dictionary: removed["statusLine"] as? [String: Any] ?? [:]).isEqual(to: newerLine))
    }

    func testUninstallRemovesOnlyUnchangedOwnedValuesFromMixedEnvironment() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = fixture.home.appendingPathComponent("settings.json")
        try write(["env": ["USER_OPTION": "retained"]], to: file)
        XCTAssertTrue(try ClaudeHookInstaller.install(home: fixture.home).telemetryConfigured)
        var changed = try read(file)
        var env = try XCTUnwrap(changed["env"] as? [String: Any])
        XCTAssertEqual(env["OTEL_TRACES_EXPORT_INTERVAL"] as? String, "1000")
        env["OTEL_TRACES_EXPORT_INTERVAL"] = 1000
        env["USER_NULL"] = NSNull()
        env["USER_OBJECT"] = ["mode": "future"]
        changed["env"] = env
        try write(changed, to: file)

        try ClaudeHookInstaller.uninstall(home: fixture.home)

        let expected: [String: Any] = [
            "USER_OPTION": "retained", "USER_NULL": NSNull(), "USER_OBJECT": ["mode": "future"],
            "OTEL_TRACES_EXPORT_INTERVAL": 1000
        ]
        XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: ["env": expected]))
    }

    func testUninstallPreservesNonObjectAndAlreadyEmptyEnvironments() throws {
        let environments: [Any] = [NSNull(), ["future"], [String: Any]()]
        for env in environments {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let file = fixture.home.appendingPathComponent("settings.json")
            _ = try ClaudeHookInstaller.install(home: fixture.home)
            var changed = try read(file)
            changed["env"] = env
            try write(changed, to: file)

            try ClaudeHookInstaller.uninstall(home: fixture.home)

            XCTAssertTrue(NSDictionary(dictionary: try read(file)).isEqual(to: ["env": env]))
        }
    }

    func testMalformedSettingsAreNeverMutated() throws {
        for malformed in [#"{"env": "wrong-type"}"#, #"{"hooks":{"Stop":"wrong-type"}}"#,
                          #"{"statusLine":"wrong-type"}"#, #"["wrong-root"]"#, #"{"broken": }"#] {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let file = fixture.home.appendingPathComponent("settings.json"), bytes = Data(malformed.utf8)
            try bytes.write(to: file)
            XCTAssertThrowsError(try ClaudeHookInstaller.install(home: fixture.home))
            XCTAssertEqual(try Data(contentsOf: file), bytes)
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("pacer").path))
            XCTAssertFalse(ClaudeHookInstaller.status(home: fixture.home))
        }
    }

    func testSymlinkSettingsAndHookDirectoryAreRejectedWithoutChangingTargets() throws {
        for settingsLink in [true, false] {
            let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
            let target = fixture.root.appendingPathComponent(settingsLink ? "target-settings.json" : "target-hooks")
            let link = fixture.home.appendingPathComponent(settingsLink ? "settings.json" : "pacer")
            let original = Data(#"{"custom":"retained"}"#.utf8)
            if settingsLink { try original.write(to: target) }
            else {
                try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
                try original.write(to: fixture.home.appendingPathComponent("settings.json"))
            }
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            XCTAssertThrowsError(try ClaudeHookInstaller.install(home: fixture.home)) { error in
                guard let failure = error as? ClaudeHookInstaller.Failure, case .unsafePath = failure else { return XCTFail("expected unsafePath") }
            }
            XCTAssertEqual(try Data(contentsOf: settingsLink ? target : fixture.home.appendingPathComponent("settings.json")), original)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
            if !settingsLink { XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty) }
        }
    }

    func testMissingInstalledScriptMakesHookStatusUnavailable() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        XCTAssertTrue(try ClaudeHookInstaller.install(home: fixture.home).hooksConfigured)
        try FileManager.default.removeItem(at: fixture.home.appendingPathComponent("pacer/hook.py"))
        XCTAssertFalse(ClaudeHookInstaller.status(home: fixture.home))
        XCTAssertFalse(ClaudeHookInstaller.details(home: fixture.home).hooksConfigured)
    }

    private func runScript(home: URL, mode: String, input: [String: Any], entrypoint: String? = nil,
                           variables: [String: String] = [:]) throws -> (stdout: Data, stderr: Data) {
        let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = [home.appendingPathComponent("pacer/hook.py").path, mode, home.path]
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CLAUDE_CODE_OAUTH_TOKEN")
        // The test runner may itself run under Claude Code.
        environment["CLAUDE_CODE_ENTRYPOINT"] = entrypoint
        for name in ["CLAUDE_CODE_AUTO_COMPACT_WINDOW", "DISABLE_AUTO_COMPACT", "DISABLE_COMPACT", "CLAUDE_CODE_DISABLE_1M_CONTEXT",
                     "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE", "CLAUDE_PROJECT_DIR", "ANTHROPIC_BASE_URL"] {
            environment.removeValue(forKey: name)
        }
        environment.merge(variables) { $1 }
        child.environment = environment
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
        try child.run()
        try stdin.fileHandleForWriting.write(contentsOf: JSONSerialization.data(withJSONObject: input))
        try stdin.fileHandleForWriting.close()
        child.waitUntilExit()
        let result = (stdout.fileHandleForReading.readDataToEndOfFile(), stderr.fileHandleForReading.readDataToEndOfFile())
        XCTAssertEqual(child.terminationStatus, 0)
        return result
    }

    func testOnlyRegisteredChildReportsItsOwnSuccessfulProgress() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        XCTAssertTrue(ClaudeProgressRingSwitch.apply(enabled: true, home: fixture.home))
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        func run(_ fields: [String: Any]) throws -> String {
            let input = ["session_id": "root", "prompt_id": "turn"] as [String: Any]
            let output = try runScript(home: fixture.home, mode: "hook", input: input.merging(fields) { _, new in new })
            return String(decoding: output.stdout, as: UTF8.self)
        }
        _ = try run(["hook_event_name": "SessionStart", "source": "startup"])
        XCTAssertTrue(try run(["hook_event_name": "SubagentStart", "agent_id": "child"]).contains("your assigned subtask"))
        let report: [String: Any] = ["hook_event_name": "PostToolUse", "agent_id": "child", "tool_name": ClaudeHookInstaller.progressTool,
            "tool_use_id": "tool", "tool_input": ["percent": 35], "tool_response": ["isError": false]]
        _ = try run(report)
        _ = try run(report.merging(["agent_id": "unknown"]) { _, new in new })
        _ = try run(report.merging(["session_id": "another-root"]) { _, new in new })
        _ = try run(report.merging(["tool_response": ["isError": true]]) { _, new in new })
        _ = try run(report.merging(["hook_event_name": "PostToolUseFailure"]) { _, new in new })
        let rows = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")).split(separator: 10)
            .compactMap { try JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
            .filter { $0["kind"] as? String == "progress" }
        XCTAssertEqual(rows.compactMap { $0["progress"] as? Int }, [35])
        XCTAssertEqual(rows.first?["sessionId"] as? String, "child")
        XCTAssertEqual(rows.first?["parentId"] as? String, "root")
    }

    func testCodexStopConfirmsItsOwnTurnAndThrottlesSweepsFromOtherSessions() async throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let fm = FileManager.default, root = ClaudeCodexDelegation.root(home: fixture.home)
        let runs = root.appendingPathComponent("runs"), stamp = root.appendingPathComponent("sweep.stamp")
        try fm.createDirectory(at: runs, withIntermediateDirectories: true)
        try Data().write(to: runs.appendingPathComponent(".admission.lock"))
        try XCTUnwrap(ClaudeCodexDelegation.runnerScript()).write(to: root.appendingPathComponent("runner.py"))
        try write(["records": "timed", "recordsHours": 2], to: root.appendingPathComponent("config.json"))
        let transcript = fixture.root.appendingPathComponent("session.jsonl")
        let summary = Data(#"{"type":"system","subtype":"stop_hook_summary","preventedContinuation":false,"hookAdditionalContext":[],"hookErrors":[]}"#.utf8) + Data([10])
        try summary.write(to: transcript)
        func stop(_ session: String, extra: [String: Any] = [:]) throws {
            let input: [String: Any] = ["hook_event_name": "Stop", "session_id": session, "transcript_path": transcript.path]
            let output = try runScript(home: fixture.home, mode: "hook", input: input.merging(extra) { _, new in new })
            XCTAssertTrue(output.stdout.isEmpty && output.stderr.isEmpty)
        }
        let ended = Date().timeIntervalSince1970 - 3 * 3600, run = runs.appendingPathComponent("owner/expired")
        func expiredRun() throws {
            try fm.createDirectory(at: run, withIntermediateDirectories: true)
            try write(["status": "ok", "created": ended - 60, "ended": ended], to: run.appendingPathComponent("meta.json"))
        }
        try stop("unrelated")
        XCTAssertFalse(fm.fileExists(atPath: stamp.path), "The admission lock alone needs no sweep")
        try expiredRun()
        let live = runs.appendingPathComponent("unknown-owner/running")
        try fm.createDirectory(at: live, withIntermediateDirectories: true)
        try write(["status": "running", "created": Date().timeIntervalSince1970 - 60, "runner": ["pid": ProcessInfo.processInfo.processIdentifier]],
                  to: live.appendingPathComponent("meta.json"))
        let fresh = runs.appendingPathComponent("owner/recent")
        try fm.createDirectory(at: fresh, withIntermediateDirectories: true)
        try write(["status": "ok", "created": ended, "ended": Date().timeIntervalSince1970], to: fresh.appendingPathComponent("meta.json"))
        try stop("unrelated", extra: ["background_tasks": [["type": "shell"]]])
        try stop("unrelated", extra: ["agent_id": "child"])
        XCTAssertFalse(fm.fileExists(atPath: stamp.path))
        try stop("unrelated")
        let swept = try await TestWait.until { !fm.fileExists(atPath: run.path) }
        XCTAssertTrue(swept, "A session that never used Codex sweeps expired runs")
        let stamped = try fm.attributesOfItem(atPath: stamp.path)[.modificationDate] as? Date
        try expiredRun()
        try stop("another")
        XCTAssertEqual(try fm.attributesOfItem(atPath: stamp.path)[.modificationDate] as? Date, stamped)
        XCTAssertTrue(fm.fileExists(atPath: run.path))

        try stop("owner")
        XCTAssertTrue(fm.fileExists(atPath: run.path), "An earlier summary cannot confirm this Stop")
        let handle = try FileHandle(forWritingTo: transcript)
        try handle.seekToEnd(); try handle.write(contentsOf: summary); try handle.close()
        let confirmed = try await TestWait.until { !fm.fileExists(atPath: run.path) }
        XCTAssertTrue(confirmed, "The detached cleaner sees the summary written after the hook returned")
        XCTAssertTrue(fm.fileExists(atPath: fresh.path), "Timed records stay until they expire")
        XCTAssertTrue(fm.fileExists(atPath: live.appendingPathComponent("meta.json").path))
        XCTAssertFalse(fm.fileExists(atPath: live.appendingPathComponent("stop").path))
        try fm.removeItem(at: live.deletingLastPathComponent())
        try fm.removeItem(at: fresh.deletingLastPathComponent())

        let pending = root.appendingPathComponent("pending-deletes.txt")
        try Data().write(to: pending)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-601)], ofItemAtPath: stamp.path)
        try stop("unrelated")
        let retried = try await TestWait.until { !fm.fileExists(atPath: pending.path) }
        XCTAssertTrue(retried, "A later Stop retries the queue even with no run folders")
    }

    func testHookAdapterPreservesLifecycleAndAgentRoutingWithoutStdoutOrPrivateContent() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let inputs: [[String: Any]] = [
            ["hook_event_name": "UserPromptSubmit", "prompt_id": "prompt-1", "prompt": "PRIVATE prompt"],
            ["hook_event_name": "PreCompact", "trigger": "manual", "custom_instructions": "PRIVATE fixture"],
            ["hook_event_name": "PostCompact", "trigger": "manual", "compact_summary": "PRIVATE fixture"],
            ["hook_event_name": "PreToolUse", "tool_use_id": "tool-1", "tool_name": "AskUserQuestion", "tool_input": ["question": "PRIVATE question"]],
            ["hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion", "tool_input": ["question": "PRIVATE question"]],
            ["hook_event_name": "PostToolUse", "tool_use_id": "tool-1", "tool_response": "PRIVATE output"],
            ["hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "PRIVATE notification"],
            ["hook_event_name": "SubagentStart", "agent_id": "agent-1", "agent_type": "PRIVATE agent nickname"],
            ["hook_event_name": "SubagentStop", "agent_id": "agent-1", "last_assistant_message": "PRIVATE agent response",
             "background_tasks": [["id": "b1", "type": "subagent", "status": "running", "description": "PRIVATE"]]],
            ["hook_event_name": "Stop", "last_assistant_message": "PRIVATE response",
             "background_tasks": [["id": "b1", "type": "shell", "status": "running", "command": "PRIVATE"],
                                  ["id": "b2", "type": "subagent", "status": "running", "description": "PRIVATE"]]]
        ]
        for input in inputs {
            let common: [String: Any] = ["session_id": "session-1", "cwd": "/PRIVATE/fixture-project", "transcript_path": "/PRIVATE/transcript.jsonl"]
            let result = try runScript(home: fixture.home, mode: "hook", input: common.merging(input) { _, supplied in supplied })
            XCTAssertTrue(result.stdout.isEmpty)
            XCTAssertTrue(result.stderr.isEmpty)
        }
        let bytes = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
        let rows = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let events = rows.filter { $0["kind"] as? String != "metadata" }
        // The question's permission asks for a reply; the notification after its
        // answer has no waiting tool left to flag.
        XCTAssertEqual(events.compactMap { $0["kind"] as? String }, ["prompt", "preCompact", "postCompact", "toolStart", "input", "toolEnd", "subagentStart", "stopRequested", "stopRequested"])
        XCTAssertEqual(events.first { $0["kind"] as? String == "toolStart" }?["attention"] as? String, "input")
        let child = try XCTUnwrap(events.first { $0["kind"] as? String == "subagentStart" })
        XCTAssertEqual(child["sessionId"] as? String, "agent-1")
        XCTAssertEqual(child["parentId"] as? String, "session-1")
        XCTAssertEqual(child["promptId"] as? String, "prompt-1")
        // Only the main thread's Stop counts the agents still in flight; a shell runs none.
        XCTAssertEqual(events.filter { $0["kind"] as? String == "stopRequested" }.map { $0["agents"] as? Int }, [nil, 1])
        XCTAssertTrue(rows.allSatisfy { $0["project"] as? String == "fixture-project" })
        let state = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/hook-state.json"))
        XCTAssertFalse(String(decoding: state, as: UTF8.self).contains("PRIVATE"))
    }

    func testPermissionWithoutToolIDIsOwnedAndClearedByTheWaitingTool() throws {
        // Claude Code sends PermissionRequest and permission_prompt Notification
        // without tool_use_id. Sequence observed for a question answered in Desktop.
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let session = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", question: [String: Any] = ["questions": [["question": "PRIVATE question"]]]
        var state = ClaudeActivityState(), consumed = 0
        func send(_ input: [String: Any]) throws -> [String] {
            let common: [String: Any] = ["session_id": session, "cwd": "/PRIVATE/fixture-project"]
            _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(input) { _, supplied in supplied })
            let lines = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")).split(separator: 10)
            defer { consumed = lines.count }
            return try lines.dropFirst(consumed).compactMap { line in
                state.consume(Data(line))
                let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                guard let kind = row["kind"] as? String, kind != "metadata" else { return nil }
                return kind + ":" + (row["itemId"] as? String ?? "")
            }
        }
        func waiting() -> [String] { state.attention.map { $0.kind.rawValue } }
        _ = try send(["hook_event_name": "UserPromptSubmit", "prompt_id": "prompt-1", "prompt": "PRIVATE prompt"])
        XCTAssertEqual(try send(["hook_event_name": "PreToolUse", "tool_use_id": "tool-question", "tool_name": "AskUserQuestion", "tool_input": question]), ["toolStart:tool-question"])
        XCTAssertEqual(try send(["hook_event_name": "PermissionRequest", "tool_name": "AskUserQuestion", "tool_input": question]), ["input:tool-question"])
        _ = try send(["hook_event_name": "PreToolUse", "tool_use_id": "tool-plan", "tool_name": "TodoWrite", "tool_input": ["todos": "PRIVATE plan"]])
        _ = try send(["hook_event_name": "PostToolUse", "tool_use_id": "tool-plan", "tool_name": "TodoWrite", "tool_response": "PRIVATE output"])
        XCTAssertEqual(try send(["hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "PRIVATE notification"]), ["input:tool-question"])
        XCTAssertEqual(waiting(), ["input"]); XCTAssertEqual(state.activities.first?.phase, .waitingForInput)
        XCTAssertEqual(try send(["hook_event_name": "PostToolUse", "tool_use_id": "tool-question", "tool_name": "AskUserQuestion", "tool_response": "PRIVATE answer"]), ["toolEnd:tool-question"])
        XCTAssertEqual(waiting(), []); XCTAssertEqual(state.activities.first?.phase, .running)
        XCTAssertEqual(try send(["hook_event_name": "Notification", "notification_type": "permission_prompt", "message": "PRIVATE late notification"]), [])
        XCTAssertEqual(waiting(), [])

        // Two pending tools share a name; the input checksum picks the one asking.
        _ = try send(["hook_event_name": "PreToolUse", "tool_use_id": "tool-first", "tool_name": "Bash", "tool_input": ["command": "PRIVATE first"]])
        _ = try send(["hook_event_name": "PreToolUse", "tool_use_id": "tool-second", "tool_name": "Bash", "tool_input": ["command": "PRIVATE second"]])
        XCTAssertEqual(try send(["hook_event_name": "PermissionRequest", "tool_name": "Bash", "tool_input": ["command": "PRIVATE first"]]), ["approval:tool-first"])
        _ = try send(["hook_event_name": "PostToolUse", "tool_use_id": "tool-second", "tool_name": "Bash", "tool_response": "PRIVATE output"])
        XCTAssertEqual(waiting(), ["approval"])
        _ = try send(["hook_event_name": "PostToolUse", "tool_use_id": "tool-first", "tool_name": "Bash", "tool_response": "PRIVATE output"])
        XCTAssertEqual(waiting(), []); XCTAssertEqual(state.activities.first?.phase, .running)
        for name in ["pacer/events.jsonl", "pacer/hook-state.json"] {
            XCTAssertFalse(String(decoding: try Data(contentsOf: fixture.home.appendingPathComponent(name)), as: UTF8.self).contains("PRIVATE"))
        }
    }

    func testAppAccessDialogStillOpenAfterAMomentWaitsForApproval() async throws {
        // Claude Desktop shows computer-use access requests in its own dialog, and
        // Claude Code sends only the tool's start and end for them.
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let spool = fixture.home.appendingPathComponent("pacer/events.jsonl")
        func send(_ event: [String: Any]) throws {
            let common: [String: Any] = ["session_id": "ffffffff-ffff-4fff-8fff-ffffffffffff", "cwd": "/PRIVATE/fixture-project", "prompt_id": "prompt-1"]
            // runScript reads the hook's output to its end, which the later check must not hold open.
            _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(event) { _, supplied in supplied })
        }
        func rows() -> [[String: Any]] {
            ((try? Data(contentsOf: spool)) ?? Data()).split(separator: 10).compactMap { try? JSONSerialization.jsonObject(with: Data($0)) as? [String: Any] }
        }
        func approvals() -> [String] { rows().filter { $0["kind"] as? String == "approval" }.compactMap { $0["itemId"] as? String } }
        func state() -> ClaudeActivityState {
            var value = ClaudeActivityState()
            for line in ((try? Data(contentsOf: spool)) ?? Data()).split(separator: 10) { value.consume(Data(line)) }
            return value
        }
        let access: [String: Any] = ["tool_name": "mcp__computer-use__request_access", "tool_input": ["apps": ["PRIVATE app"], "reason": "PRIVATE reason"]]
        func tool(_ event: String, _ id: String, _ extra: [String: Any] = [:]) -> [String: Any] {
            let call: [String: Any] = ["hook_event_name": event, "tool_use_id": id]
            return access.merging(call.merging(extra) { _, new in new }) { _, new in new }
        }
        try send(["hook_event_name": "UserPromptSubmit", "prompt": "PRIVATE prompt"])
        // Apps already allowed: the request returns at once and showed no dialog.
        try send(tool("PreToolUse", "tool-granted"))
        try send(tool("PostToolUse", "tool-granted", ["tool_response": "PRIVATE granted"]))
        // A long-running tool of another kind asks nothing.
        try send(["hook_event_name": "PreToolUse", "tool_use_id": "tool-shell", "tool_name": "Bash", "tool_input": ["command": "PRIVATE"]])
        try send(tool("PreToolUse", "tool-dialog"))
        XCTAssertEqual(approvals(), [], "The hook returns before its check runs")
        let asked = try await TestWait.until { approvals() == ["tool-dialog"] }
        XCTAssertTrue(asked, "A request still open after the wait asks for approval: \(approvals())")
        XCTAssertEqual(state().attention.map(\.kind), [.approval])
        XCTAssertEqual(state().activities.first?.phase, .waitingForInput)
        XCTAssertEqual(rows().first { $0["kind"] as? String == "approval" }?["promptId"] as? String, "prompt-1")
        try send(tool("PostToolUse", "tool-dialog", ["tool_response": "PRIVATE allowed"]))
        XCTAssertEqual(state().attention.count, 0, "The tool's end clears the request")
        XCTAssertEqual(state().activities.first?.phase, .running)
        // A stop while the dialog is open ends the wait too; the later check then adds nothing.
        try send(tool("PreToolUse", "tool-stopped"))
        try send(["hook_event_name": "Stop", "stop_hook_active": false, "background_tasks": []])
        // So does closing the session: a closed session never comes back as waiting.
        try send(tool("PreToolUse", "tool-closed"))
        try send(["hook_event_name": "SessionEnd", "reason": "prompt_input_exit"])
        try send(tool("PreToolUse", "tool-timed"))
        let timed = try await TestWait.until { approvals().contains("tool-timed") }
        XCTAssertTrue(timed, "approvals: \(approvals())")
        XCTAssertEqual(approvals(), ["tool-dialog", "tool-timed"], "Granted, stopped and closed requests never ask")
        XCTAssertFalse(String(decoding: (try? Data(contentsOf: spool)) ?? Data(), as: UTF8.self).contains("PRIVATE"))
    }

    func testHooksRecordOnlyWhetherAnAgentSDKAppLaunchedTheSession() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let session = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        var state = ClaudeActivityState(), consumed = 0
        func send(_ event: String, entrypoint: String?) throws -> [Bool] {
            let input: [String: Any] = ["session_id": session, "cwd": "/PRIVATE/fixture-project", "hook_event_name": event, "prompt_id": "prompt-1"]
            _ = try runScript(home: fixture.home, mode: "hook", input: input, entrypoint: entrypoint)
            let lines = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")).split(separator: 10)
            defer { consumed = lines.count }
            return try lines.dropFirst(consumed).compactMap { line in
                state.consume(Data(line))
                let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                return row["kind"] as? String == "metadata" ? row["embedded"] as? Bool : nil
            }
        }
        XCTAssertEqual(try send("UserPromptSubmit", entrypoint: "sdk-ts"), [true])
        XCTAssertEqual(state.activities.first?.launchedByEmbeddingApp, true)
        XCTAssertEqual(try send("UserPromptSubmit", entrypoint: "cli"), [false])
        XCTAssertEqual(state.activities.first?.launchedByEmbeddingApp, false)
        XCTAssertEqual(try send("UserPromptSubmit", entrypoint: nil), [], "No launcher, no claim")
        XCTAssertEqual(state.activities.first?.launchedByEmbeddingApp, false)
        XCTAssertFalse(String(decoding: try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")), as: UTF8.self).contains("sdk-"))
    }

    func testMetadataCarriesTheAutoCompactWindowFromEnvironmentAndSettings() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let project = fixture.root.appendingPathComponent("PRIVATE-project/.claude")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let session = "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee"
        var consumed = 0
        func send(_ event: String, entrypoint: String? = "cli", _ variables: [String: String] = [:]) throws -> [NSDictionary] {
            let input: [String: Any] = ["session_id": session, "cwd": project.deletingLastPathComponent().path,
                                        "hook_event_name": event, "prompt_id": "prompt-1"]
            _ = try runScript(home: fixture.home, mode: "hook", input: input, entrypoint: entrypoint, variables: variables)
            let lines = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")).split(separator: 10)
            defer { consumed = lines.count }
            return try lines.dropFirst(consumed).compactMap { line in
                let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(line)) as? [String: Any])
                return row["kind"] as? String == "metadata" ? row["compactWindow"] as? NSDictionary : nil
            }
        }
        XCTAssertEqual(try send("UserPromptSubmit"), [[:]], "Nothing set: Claude's auto window")
        try write(["autoCompactWindow": 300_000, "modelSettings": ["claude-opus-5-5": ["autoCompactWindow": 250_000, "effortLevel": "high"]]],
                  to: fixture.home.appendingPathComponent("settings.json"))
        try write(["modelSettings": ["claude-sonnet-5": ["autoCompactWindow": "auto"], "claude-haiku-5-5": ["autoCompactWindow": 99_999]]],
                  to: project.appendingPathComponent("settings.local.json"))
        XCTAssertEqual(try send("PreToolUse"), [], "Settings are reread at a prompt, not on every tool")
        XCTAssertEqual(try send("UserPromptSubmit"), [["default": 300_000, "models": ["claude-opus-5-5": 250_000, "claude-sonnet-5": "auto"]]])
        try write(["autoCompactWindow": 500_000], to: project.appendingPathComponent("settings.json"))
        XCTAssertEqual(try send("PreCompact"), [["default": 500_000, "models": ["claude-sonnet-5": "auto"]]],
                       "A higher file's top-level window replaces lower files' per-model ones")
        try write(["autoCompactEnabled": false, "oauthAccount": ["emailAddress": "PRIVATE email"]],
                  to: fixture.home.appendingPathComponent(".claude.json"))
        try write([:], to: project.appendingPathComponent("settings.json"))
        try write([:], to: project.appendingPathComponent("settings.local.json"))
        XCTAssertEqual(try send("UserPromptSubmit"), [["off": true, "default": 300_000, "models": ["claude-opus-5-5": 250_000]]])
        try write(["autoCompactEnabled": true], to: project.appendingPathComponent("settings.json"))
        XCTAssertEqual(try send("UserPromptSubmit", ["CLAUDE_CODE_AUTO_COMPACT_WINDOW": "350k", "CLAUDE_CODE_DISABLE_1M_CONTEXT": "1",
            "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "70"]), [["env": 350_000, "no1m": true, "pct": true, "default": 300_000,
            "models": ["claude-opus-5-5": 250_000]]])
        XCTAssertEqual(try send("UserPromptSubmit", entrypoint: "claude-desktop", ["CLAUDE_CODE_AUTO_COMPACT_WINDOW": "150k",
            "DISABLE_COMPACT": "true"]), [["off": true, "default": 300_000, "models": ["claude-opus-5-5": 250_000]]],
            "Claude Desktop ignores a window under 200K")
        XCTAssertEqual(try send("UserPromptSubmit", ["CLAUDE_CODE_AUTO_COMPACT_WINDOW": "20000"]), [["env": 100_000, "default": 300_000,
            "models": ["claude-opus-5-5": 250_000]]], "Below 100K counts as 100K")
        let spool = String(decoding: try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")), as: UTF8.self)
        XCTAssertFalse(spool.contains("PRIVATE email") || spool.contains("effortLevel"))
    }

    func testStatusLineAdapterCachesOnlyQuotaAndPassesOriginalInputToExistingRenderer() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let renderer = fixture.root.appendingPathComponent("renderer.py")
        let script = "import json,sys\nvalue=json.loads(sys.stdin.read())\nprint('existing renderer: '+value['fixture_marker'],end='')\n"
        try Data(script.utf8).write(to: renderer)
        let originalLine: [String: Any] = ["type": "command", "command": "python3 '" + renderer.path + "'", "padding": 3]
        try write(["statusLine": originalLine], to: fixture.home.appendingPathComponent("settings.json"))
        try write(["oauthAccount": ["accountUuid": "fixture-account", "organizationUuid": "fixture-organization", "emailAddress": "PRIVATE email"]],
                  to: fixture.home.appendingPathComponent(".claude.json"))
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let input: [String: Any] = ["fixture_marker": "retained", "workspace": ["cwd": "/PRIVATE/workspace"],
            "model": ["display_name": "PRIVATE model display"], "cost": ["total_cost_usd": 9.0],
            "rate_limits": ["five_hour": ["used_percentage": 22.5, "resets_at": 1_791_532_800, "private": "PRIVATE limit data"],
                            "seven_day": ["used_percentage": 44, "resets_at": "2026-10-10T00:00:00Z"], "private": "PRIVATE quota data"]]
        let result = try runScript(home: fixture.home, mode: "statusline", input: input)
        XCTAssertEqual(String(decoding: result.stdout, as: UTF8.self), "existing renderer: retained")
        XCTAssertTrue(result.stderr.isEmpty)
        let cacheURL = fixture.home.appendingPathComponent("pacer/claude-statusline.json"), bytes = try Data(contentsOf: cacheURL)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
        let envelope = try read(cacheURL)
        XCTAssertEqual(Set(envelope.keys), ["captured_at", "account_scope", "payload"])
        XCTAssertEqual((envelope["account_scope"] as? String)?.count, 64)
        XCTAssertNotEqual(envelope["account_scope"] as? String, "fixture-account")
        let payload = try XCTUnwrap(envelope["payload"] as? [String: Any]), limits = try XCTUnwrap(payload["rate_limits"] as? [String: [String: Any]])
        XCTAssertEqual(Set(payload.keys), ["rate_limits"])
        XCTAssertEqual(Set(limits.keys), ["five_hour", "seven_day"])
        XCTAssertEqual(Set(try XCTUnwrap(limits["five_hour"]).keys), ["used_percentage", "resets_at"])
        XCTAssertEqual(limits["five_hour"]?["used_percentage"] as? Double, 22.5)
        XCTAssertEqual(limits["seven_day"]?["used_percentage"] as? Int, 44)
    }
    func testMessageDisplayEmitsOnlyProvenPartialPresenceAndTypedMarkerBoolean() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let common: [String: Any] = ["session_id": "session-1", "prompt_id": "prompt-1", "cwd": "/PRIVATE/fixture-project"]
        let prompt = common.merging(["hook_event_name": "UserPromptSubmit", "prompt": "[Request interrupted by user]"]) { _, new in new }
        _ = try runScript(home: fixture.home, mode: "hook", input: prompt)
        let initialEvents = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl"))
        let initialState = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/hook-state.json"))
        for (final, index) in [(true, 0), (false, 1), (false, 0)] {
            let event = common.merging(["hook_event_name": "MessageDisplay", "message_id": "message-1", "turn_id": "display-turn-1", "index": index, "final": final, "delta": "PRIVATE generated content"]) { _, new in new }
            let result = try runScript(home: fixture.home, mode: "hook", input: event)
            XCTAssertTrue(result.stdout.isEmpty); XCTAssertTrue(result.stderr.isEmpty)
            if final || index != 0 {
                XCTAssertEqual(try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl")), initialEvents)
                XCTAssertEqual(try Data(contentsOf: fixture.home.appendingPathComponent("pacer/hook-state.json")), initialState)
            }
        }
        let bytes = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl"))
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE")); XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("Request interrupted"))
        let rows = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(rows.first { $0["kind"] as? String == "prompt" }?["typedInterruptMarker"] as? Bool, true)
        let partials = rows.filter { $0["kind"] as? String == "responseDelta" }; XCTAssertEqual(partials.count, 1)
        XCTAssertEqual(partials.first?["hasText"] as? Bool, true); XCTAssertEqual(partials.first?["index"] as? Int, 0)
        XCTAssertEqual(partials.first?["promptOwned"] as? Bool, true)
    }
    func testIneligibleDisplayBatchesExitBeforeFilesystemLockAndCannotAlterOwnership() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let valid: [String: Any] = ["hook_event_name": "MessageDisplay", "session_id": "fixture-session", "prompt_id": "old-prompt",
            "agent_id": "unobserved-agent", "message_id": "message-1", "turn_id": "display-turn-1", "index": 0, "final": false, "delta": "PRIVATE text"]
        let changes: [[String: Any]] = [["final": true], ["index": 1], ["index": 999], ["index": false], ["index": 0.5],
                                       ["delta": ""], ["delta": ["text": "PRIVATE"]], ["message_id": ""],
                                       ["turn_id": "invalid turn"], ["turn_id": "turn\n"], ["message_id": "message\n"], ["session_id": "session\n"]]
        let inputs = changes.map { valid.merging($0) { _, new in new } }
        let file = fixture.root.appendingPathComponent("callbacks.json"); try JSONSerialization.data(withJSONObject: inputs).write(to: file)
        let program = """
        import json,pathlib,sys
        namespace={'__name__':'pacer_fixture'}
        source=pathlib.Path(sys.argv[1]);exec(compile(source.read_text(),str(source),'exec'),namespace)
        def forbidden(*args,**kwargs):raise AssertionError('ineligible callback touched persistence')
        for name in ('private_open','read_object','write_object'):namespace[name]=forbidden
        namespace['fcntl'].flock=forbidden
        invalid=['session\\n','prompt\\n','tool\\n','agent\\n','message\\n']
        for value in invalid:assert namespace['ident'](value) is None
        values=json.loads(pathlib.Path(sys.argv[2]).read_text())
        for value in values:namespace['hook'](pathlib.Path(sys.argv[3]),value)
        print(json.dumps({'callbacks':len(values),'persistenceCalls':0,'rejectedIDs':len(invalid)}))
        """
        let process = Process(), output = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-c", program, fixture.home.appendingPathComponent("pacer/hook.py").path, file.path, fixture.home.path]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = output; process.standardError = errors
        try process.run(); let bytes = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0); XCTAssertTrue(errors.fileHandleForReading.readDataToEndOfFile().isEmpty)
        let observed = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Int])
        XCTAssertEqual(observed["callbacks"], inputs.count); XCTAssertEqual(observed["persistenceCalls"], 0)
        XCTAssertEqual(observed["rejectedIDs"], 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("pacer/events.jsonl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.home.appendingPathComponent("pacer/hook-state.json").path))
    }
    func testEligibleFirstDisplayRequiresOwnedPromptAndKeepsChildParentAttribution() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let common: [String: Any] = ["session_id": "fixture-session", "cwd": "/PRIVATE/fixture-project"]
        _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(["hook_event_name": "UserPromptSubmit", "prompt_id": "owned-prompt"]) { _, new in new })
        _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(["hook_event_name": "SubagentStart", "agent_id": "fixture-child"]) { _, new in new })
        for agent in [String?.none, "fixture-child"] {
            var display = common.merging(["hook_event_name": "MessageDisplay", "prompt_id": "owned-prompt", "message_id": "message-1", "turn_id": "display-turn-1", "index": 0, "final": false, "delta": "PRIVATE displayed text"]) { _, new in new }
            if let agent { display["agent_id"] = agent }
            let result = try runScript(home: fixture.home, mode: "hook", input: display)
            XCTAssertTrue(result.stdout.isEmpty); XCTAssertTrue(result.stderr.isEmpty)
        }
        let bytes = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl"))
        let rows = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let displays = rows.filter { $0["kind"] as? String == "responseDelta" }; XCTAssertEqual(displays.count, 2)
        XCTAssertTrue(displays.allSatisfy { $0["promptId"] as? String == "owned-prompt" && $0["hasText"] as? Bool == true })
        XCTAssertEqual(displays.first { $0["sessionId"] as? String == "fixture-child" }?["parentId"] as? String, "fixture-session")
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
    }
    func testDelayedDisplayWithoutOwnedPromptCannotSeedTheNextTurn() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let common: [String: Any] = ["session_id": "fixture-session"]
        for prompt in ["old-prompt", "next-prompt"] {
            _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(
                ["hook_event_name": "UserPromptSubmit", "prompt_id": prompt]) { _, new in new })
        }
        let spool = fixture.home.appendingPathComponent("pacer/events.jsonl")
        let stateFile = fixture.home.appendingPathComponent("pacer/hook-state.json")
        let before = try Data(contentsOf: spool), beforeState = try Data(contentsOf: stateFile)
        let oldDisplay = common.merging(["hook_event_name": "MessageDisplay", "turn_id": "old-display-turn",
            "message_id": "old-message", "index": 0, "final": false, "delta": "PRIVATE old output"]) { _, new in new }
        for input in [oldDisplay, oldDisplay.merging(["prompt_id": "old-prompt"]) { _, new in new }] {
            _ = try runScript(home: fixture.home, mode: "hook", input: input)
            XCTAssertEqual(try Data(contentsOf: spool), before)
            XCTAssertEqual(try Data(contentsOf: stateFile), beforeState, "A delayed callback must not rewrite current ownership")
        }
        var state = ClaudeActivityState()
        for row in before.split(separator: 10) { state.consume(Data(row)) }
        XCTAssertEqual(state.activities.first?.turnID, "next-prompt")
        XCTAssertNil(state.activities.first?.firstTokenLatency)
        let current = oldDisplay.merging(["prompt_id": "next-prompt", "turn_id": "next-display-turn", "message_id": "next-message"]) { _, new in new }
        _ = try runScript(home: fixture.home, mode: "hook", input: current)
        for row in try Data(contentsOf: spool).dropFirst(before.count).split(separator: 10) { state.consume(Data(row)) }
        XCTAssertNotNil(state.activities.first?.firstTokenLatency, "A proven current partial callback remains usable")
    }
    func testNestedDisplayFieldsCannotDropToolEndOrOwnedAgentCompletion() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let common: [String: Any] = ["session_id": "fixture-session", "prompt_id": "owned-prompt"]
        let events: [[String: Any]] = [
            ["hook_event_name": "UserPromptSubmit"],
            ["hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_use_id": "agent-tool",
                "tool_input": ["kind": "MessageDisplay", "final": true]],
            ["hook_event_name": "SubagentStart", "agent_id": "fixture-child"],
            ["hook_event_name": "PostToolUse", "tool_name": "Agent", "tool_use_id": "agent-tool",
                "tool_response": ["kind": "MessageDisplay", "final": true, "status": "completed", "agentId": "fixture-child", "content": "PRIVATE"]]
        ]
        for event in events { _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(event) { _, new in new }) }
        let bytes = try Data(contentsOf: fixture.home.appendingPathComponent("pacer/events.jsonl"))
        let rows = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        XCTAssertEqual(rows.filter { $0["kind"] as? String == "toolStart" }.count, 1)
        XCTAssertEqual(rows.filter { $0["kind"] as? String == "toolEnd" }.count, 1)
        XCTAssertEqual(rows.filter { $0["kind"] as? String == "agentResult" }.count, 1)
        var state = ClaudeActivityState()
        for row in bytes.split(separator: 10) { state.consume(Data(row)) }
        XCTAssertEqual(state.activities.first { $0.threadID == "fixture-child" }?.phase, .completed)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
    }
    func testAgentResultsKeepOnlyTypedOwnershipAndUnstartedInternalHooksDoNotWrite() throws {
        let fixture = try fixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = try ClaudeHookInstaller.install(home: fixture.home)
        let common: [String: Any] = ["session_id": "fixture-session", "prompt_id": "owned-prompt", "cwd": "/PRIVATE/fixture-project"]
        _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(["hook_event_name": "UserPromptSubmit"]) { _, new in new })
        let spool = fixture.home.appendingPathComponent("pacer/events.jsonl"), state = fixture.home.appendingPathComponent("pacer/hook-state.json")
        let originalSpool = try Data(contentsOf: spool), originalState = try Data(contentsOf: state)
        for input: [String: Any] in [["hook_event_name": "PreToolUse", "agent_id": "internal-agent", "tool_use_id": "internal-tool"],
                                    ["hook_event_name": "SubagentStop", "agent_id": "internal-agent"],
                                    ["hook_event_name": "SubagentStart", "agent_id": "child\n"],
                                    ["hook_event_name": "PreToolUse", "prompt_id": "prompt\n", "tool_use_id": "tool"],
                                    ["hook_event_name": "PreToolUse", "tool_use_id": "tool\n"]] {
            _ = try runScript(home: fixture.home, mode: "hook", input: common.merging(input) { _, new in new })
        }
        XCTAssertEqual(try Data(contentsOf: spool), originalSpool); XCTAssertEqual(try Data(contentsOf: state), originalState)
        for input: [String: Any] in [["hook_event_name": "SubagentStart", "agent_id": "internal-agent"],
                                    ["hook_event_name": "PreToolUse", "tool_name": "Agent", "tool_use_id": "agent-tool"],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Agent", "tool_use_id": "agent-tool", "tool_response": ["status": "async_launched", "agentId": "internal-agent", "outputFile": "/PRIVATE/output"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Agent", "tool_use_id": "agent-tool", "tool_response": ["status": "completed", "agentId": "internal-agent", "content": "PRIVATE response", "prompt": "PRIVATE prompt"]],
                                    // A forked Skill (`/code-review`) reports its sub-agent the same way.
                                    ["hook_event_name": "PreToolUse", "tool_name": "Skill", "tool_use_id": "skill-tool"],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Skill", "tool_use_id": "skill-tool", "tool_response": ["success": true, "commandName": "PRIVATE skill", "status": "inline"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Skill", "tool_use_id": "skill-tool", "tool_response": ["success": false, "commandName": "PRIVATE skill", "status": "forked", "agentId": "internal-agent", "result": "PRIVATE result"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Skill", "tool_use_id": "skill-tool", "tool_response": ["success": true, "commandName": "PRIVATE skill", "status": "forked", "background": true, "agentId": "internal-agent", "result": "PRIVATE launch"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Skill", "tool_use_id": "skill-tool", "tool_response": ["success": true, "commandName": "PRIVATE skill", "status": "forked", "agentId": "internal-agent", "result": "PRIVATE result"]],
                                    // SendMessage revives a stopped agent with no status; the revived run
                                    // reports later. Queued, inline, failed and status replies start none.
                                    ["hook_event_name": "PreToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool"],
                                    ["hook_event_name": "PostToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool", "tool_response": ["success": true, "message": "PRIVATE queued"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool", "tool_response": ["success": true, "message": "PRIVATE report", "inlineHandback": ["content": "PRIVATE report"]]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool", "tool_response": ["success": false, "message": "PRIVATE failure", "revivedAgentId": "internal-agent"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool", "tool_response": ["success": true, "status": "PRIVATE status", "revivedAgentId": "internal-agent"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "Read", "tool_use_id": "read-tool", "tool_response": ["success": true, "revivedAgentId": "internal-agent"]],
                                    ["hook_event_name": "PostToolUse", "tool_name": "SendMessage", "tool_use_id": "send-tool", "tool_response": ["success": true, "message": "PRIVATE resuming", "resumedAgentId": "internal-agent", "revivedAgentId": "internal-agent"]]] {
            let result = try runScript(home: fixture.home, mode: "hook", input: common.merging(input) { _, new in new })
            XCTAssertTrue(result.stdout.isEmpty); XCTAssertTrue(result.stderr.isEmpty)
        }
        let bytes = try Data(contentsOf: spool)
        let rows = try bytes.split(separator: 10).map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0)) as? [String: Any]) }
        let results = rows.filter { $0["kind"] as? String == "agentResult" }
        XCTAssertEqual(results.compactMap { $0["agentStatus"] as? String }, ["async_launched", "completed", "async_launched", "completed", "async_launched"])
        XCTAssertEqual(results.compactMap { $0["itemId"] as? String }, ["agent-tool", "agent-tool", "skill-tool", "skill-tool", "send-tool"])
        XCTAssertTrue(results.allSatisfy { $0["agentId"] as? String == "internal-agent" && $0["promptId"] as? String == "owned-prompt" })
        XCTAssertEqual(rows.filter { $0["kind"] as? String == "toolStart" && $0["agentTool"] as? Bool == true }.count, 3)
        XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains("PRIVATE"))
    }
}
