import Foundation
import WinSDK
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport
@testable import WindowsInstallerSupport

final class WindowsCodexHookPlatformTests: XCTestCase {
    func testExpectedBatchAndWrappedProgramUseThePinnedReporterRuntime() throws {
        let f = try EngineHookFixture(self)
        let root = f.root.appendingPathComponent("CodexPacer/CodexProgressRuntime", isDirectory: true)
        let environment = ["LOCALAPPDATA": f.root.path]
        var platform = try XCTUnwrap(WindowsCodexHookRuntime.platform(root: root, environment: environment) as? WindowsCodexHookPlatform)
        platform.programData = f.platform.programData
        platform.requirementsPath = { _ in nil }

        let id = try WindowsPythonPin.load().reporterIdentifier(sha256: WindowsClaudeRuntimeStore.digest(WindowsCodexProgressRuntime.reporter()))
        let python = root.appendingPathComponent(id + "/python.exe")
        let cmd = WindowsCodexHookLauncher.launcher(home: f.home)
        let bytes = try WindowsCodexHookRuntime.launcher(python: python, environment: environment)
        let program = try WindowsCodexHookRuntime.program()
        try EngineHookFixture.write(bytes, cmd)
        try EngineHookFixture.write(program, CodexHookProgram.script(home: f.home))
        let missing = try XCTUnwrap(platform.hostFacts(home: f.home))
        XCTAssertFalse(missing.runtimeAvailable)
        XCTAssertFalse(missing.launcherUsable)

        try EngineHookFixture.write(Data([0]), python)
        let ready = try XCTUnwrap(platform.hostFacts(home: f.home))
        XCTAssertTrue(ready.runtimeAvailable)
        XCTAssertTrue(ready.launcherUsable)
        XCTAssertTrue(ready.programCurrent)
        XCTAssertEqual(ready.launcherSHA256, ClaudeQuotaDecoder.digest(bytes))
        XCTAssertEqual(ready.programSHA256, ClaudeQuotaDecoder.digest(program))
        try EngineHookFixture.write(bytes + Data([13, 10]), cmd)
        let changed = try XCTUnwrap(platform.hostFacts(home: f.home))
        XCTAssertFalse(changed.launcherUsable)
        XCTAssertTrue(changed.runtimeAvailable)
        XCTAssertNotEqual(changed.launcherSHA256, ready.launcherSHA256)

        try EngineHookFixture.write(Data("old bootstrap".utf8), CodexHookProgram.script(home: f.home))
        XCTAssertEqual(platform.hostFacts(home: f.home)?.programCurrent, false)
    }

    func testPolicySnapshotIncludesPresenceRawBytesAndThe64BitRegistryPath() throws {
        let f = try EngineHookFixture(self)
        var platform = f.platform
        let folder = URL(fileURLWithPath: try XCTUnwrap(platform.programData), isDirectory: true).appendingPathComponent("OpenAI/Codex")
        func snapshot() throws -> Data { try XCTUnwrap(platform.hostFacts(home: f.home)).policySnapshot }
        let absent = try snapshot()
        try EngineHookFixture.write(Data(), folder.appendingPathComponent("requirements.toml"))
        let empty = try snapshot()
        XCTAssertNotEqual(empty, absent)
        try EngineHookFixture.write(Data("policy".utf8), folder.appendingPathComponent("requirements.toml"))
        let required = try snapshot()
        XCTAssertNotEqual(required, empty)
        try EngineHookFixture.write(Data(), folder.appendingPathComponent("config.toml"))
        let both = try snapshot()
        XCTAssertNotEqual(both, required)

        let file = f.root.appendingPathComponent("managed.toml")
        platform.requirementsPath = { flags in
            XCTAssertEqual(flags, DWORD(RRF_SUBKEY_WOW6464KEY))
            return .init(value: file.path)
        }
        let pointer = try snapshot()
        XCTAssertNotEqual(pointer, both)
        try EngineHookFixture.write(Data(), file)
        let present = try snapshot()
        XCTAssertNotEqual(present, pointer)
        try EngineHookFixture.write(Data("changed".utf8), file)
        XCTAssertNotEqual(try snapshot(), present)
        platform.requirementsPath = { _ in .init(value: #"\\server.invalid\share\managed.toml"#) }
        let remote = try snapshot()
        XCTAssertNotEqual(remote, both)
        XCTAssertEqual(Array(remote.suffix(9)), Array(repeating: UInt8(0), count: 9))

        platform.requirementsPath = { _ in throw CocoaError(.fileReadNoPermission) }
        XCTAssertNil(platform.hostFacts(home: f.home))
    }

    func testListingIncludesHiddenFilesAndDistinguishesMissingFromNonDirectory() throws {
        let f = try EngineHookFixture(self), files = WindowsFileSystem()
        let dir = f.root.appendingPathComponent("cache", isDirectory: true)
        XCTAssertThrowsError(try files.namesIncludingHidden(in: dir, limit: 3)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        let manifest = dir.appendingPathComponent(".codex-plugin", isDirectory: true)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        let extra = dir.appendingPathComponent("other")
        try EngineHookFixture.write(Data([1, 2]), extra)
        XCTAssertTrue(SetFileAttributesW(WindowsFiles.wide(extra), DWORD(FILE_ATTRIBUTE_HIDDEN)))
        XCTAssertEqual(try files.namesIncludingHidden(in: dir, limit: 3), [".codex-plugin", "other"])
        XCTAssertEqual(try files.namesIncludingHidden(in: dir, limit: 1).count, 1)
        XCTAssertEqual(try files.namesIncludingHidden(in: manifest, limit: 1), [])
        XCTAssertThrowsError(try files.namesIncludingHidden(in: extra, limit: 1)) {
            XCTAssertNotEqual(($0 as? CocoaError)?.code, .fileReadNoSuchFile)
        }
        XCTAssertThrowsError(try files.readRegularFile(manifest, maximumBytes: 2))
        XCTAssertThrowsError(try files.readRegularFile(extra, maximumBytes: 1))
        XCTAssertEqual(try files.readRegularFile(extra, maximumBytes: 2), Data([1, 2]))
    }

    func testFailureLogKeepsOnlyEnumNamesNumbersAndTimeWithinItsCap() throws {
        let f = try EngineHookFixture(self)
        let directory = f.root.appendingPathComponent("Diagnostics", isDirectory: true)
        let file = directory.appendingPathComponent("codex-hook-failures.jsonl")
        let line = Data(#"{"attempt":2,"category":"network","code":-32603,"elapsedMs":30000,"stage":"hooksList","type":"codexHookFailure"}"#.utf8)
        WindowsCodexHookPlatform.append(line, to: directory, now: Date(timeIntervalSince1970: 0))
        let first = try String(decoding: Data(contentsOf: file), as: UTF8.self)
        XCTAssertEqual(first, #"{"at":"1970-01-01T00:00:00Z","attempt":2,"category":"network","code":-32603,"elapsedMs":30000,"stage":"hooksList","type":"codexHookFailure"}"# + "\n")
        for _ in 0..<1000 { WindowsCodexHookPlatform.append(line, to: directory) }
        let kept = try Data(contentsOf: file)
        XCTAssertLessThanOrEqual(kept.count, 64 * 1024)
        XCTAssertEqual(kept.last, 10)
        for row in String(decoding: kept, as: UTF8.self).split(separator: "\n") {
            XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(row.utf8)) as? [String: Any], "every kept line is whole")
        }
        XCTAssertNil(WindowsCrashReport.diagnosticsDirectory(["PacerEngine.exe"]))
        XCTAssertEqual(WindowsCrashReport.diagnosticsDirectory(["PacerEngine.exe", "--crash-log-directory", #"C:\Data\CodexPacer\CrashLogs"#])?.lastPathComponent,
                       "Diagnostics")
    }

    func testInstallerPreflightAndSingleAttemptRemoval() async throws {
        let f = try EngineHookFixture(self), layout = CodexHookPlugin.Layout(home: f.home)
        func remove(checkOnly: Bool = false) async -> Bool {
            await WindowsCodexProgressRuntime.removeHooks(home: f.home, executable: "", checkOnly: checkOnly,
                platform: f, deadline: ProcessInfo.processInfo.systemUptime + 15)
        }
        try f.writeLauncher(f.home)
        try EngineHookFixture.write(Data("foreign".utf8), layout.owner)
        let foreign = await remove(checkOnly: true)
        XCTAssertFalse(foreign)
        try EngineHookFixture.write(CodexHookPlugin.ownerMarker, layout.owner)
        let owned = await remove(checkOnly: true)
        XCTAssertTrue(owned)
        XCTAssertTrue(f.storage.exists(WindowsCodexHookLauncher.launcher(home: f.home)))

        try EngineHookFixture.config(home: f.home, set: .legacy)
        let failed = await remove()
        XCTAssertFalse(failed, "The registration needs Codex, but this fixture has no CLI")
        XCTAssertEqual(f.failures.map(\.attempt), [1])
        XCTAssertTrue(f.storage.exists(layout.owner))
        try EngineHookFixture.write(Data(), CodexHookTrustWatch.trustFile(home: f.home))
        let removed = await remove()
        XCTAssertTrue(removed)
        XCTAssertFalse(f.storage.exists(layout.root))
        XCTAssertFalse(f.storage.exists(WindowsCodexHookLauncher.launcher(home: f.home)))
        XCTAssertFalse(f.storage.exists(CodexHookProgram.script(home: f.home)))
        XCTAssertEqual(f.helperCount, 0)
    }
}
