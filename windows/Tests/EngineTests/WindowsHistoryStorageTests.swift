import Foundation
import WinSDK
import XCTest
@testable import PacerCore
@testable import PacerEngineSupport

final class WindowsHistoryStorageTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testRoundTripFullShardAndManifest() throws {
        let store = WindowsHistoryStorage(root: try directory())
        try store.prepare()
        let shard = Data(repeating: 7, count: HistoryShard.maximum)
        try store.replace("day.json", with: shard)
        try store.replace("manifest.json", with: shard + Data([1, 2]))
        XCTAssertEqual(try store.read("day.json"), shard)
        XCTAssertEqual(try store.read("manifest.json"), shard + Data([1, 2]))
        try store.replace("day.json", with: Data([3]))
        XCTAssertEqual(try store.read("day.json"), Data([3]))
        try store.remove("day.json")
        XCTAssertEqual(try store.names(), ["manifest.json"])
        XCTAssertThrowsError(try store.read("day.json"))
    }

    func testOnlyPlainNames() throws {
        let store = WindowsHistoryStorage(root: try directory())
        try store.prepare()
        for name in ["", ".", "..", ".hidden", "a/b", "a\\b", "a:stream", "a\0b", "a\tb", "a\u{7f}b", "end ", "end.",
                     "CON", "con.json", "aux", "PRN .bin", "NuL.txt", "com1", "LPT9.log", "Lpt²", "CONIN$", "conout$.txt"] {
            XCTAssertThrowsError(try store.replace(name, with: Data()))
            XCTAssertThrowsError(try store.read(name))
            XCTAssertThrowsError(try store.remove(name))
        }
        XCTAssertTrue(try store.names().isEmpty)
    }

    func testPrepareRejectsAFileAndRemovesOnlyReplacementLeftovers() throws {
        let root = try directory(), folder = root.appendingPathComponent("History")
        let store = WindowsHistoryStorage(root: root)
        try Data([1]).write(to: folder)
        XCTAssertThrowsError(try store.prepare())
        try FileManager.default.removeItem(at: folder)
        try store.prepare()
        let temporary = folder.appendingPathComponent(".manifest.json-" + UUID().uuidString)
        let other = folder.appendingPathComponent(".manifest.json-unrelated")
        try Data([2]).write(to: temporary)
        try Data([3]).write(to: other)
        XCTAssertTrue(try store.names().isEmpty)
        try store.prepare()
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporary.path))
        XCTAssertEqual(try Data(contentsOf: other), Data([3]))
    }

    func testFailedRenamePreservesTheOldBytesAndLeavesNoTemporaryFile() throws {
        let root = try directory(), folder = root.appendingPathComponent("History")
        let store = WindowsHistoryStorage(root: root)
        try store.prepare()
        try store.replace("day", with: Data([42]))
        let file = folder.appendingPathComponent("day")
        let reader = try XCTUnwrap(CreateFileW(WindowsFiles.wide(file), DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ),
            nil, DWORD(OPEN_EXISTING), 0, nil))
        guard reader != INVALID_HANDLE_VALUE else { return XCTFail("Cannot hold the old file open") }
        defer { CloseHandle(reader) }
        XCTAssertThrowsError(try store.replace("day", with: Data([7])))
        XCTAssertEqual(try store.read("day"), Data([42]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["day"])
    }

    func testHardLinksAreRejectedByStorageAndOriginalLookup() throws {
        let root = try directory(), store = WindowsHistoryStorage(root: root)
        try store.prepare()
        try store.replace("day", with: Data([42]))
        let file = root.appendingPathComponent("History/day"), link = root.appendingPathComponent("link")
        let files = WindowsFileSystem()
        let id = try XCTUnwrap(files.metadata(file)?.identity)
        XCTAssertTrue(CreateHardLinkW(WindowsFiles.wide(link), WindowsFiles.wide(file), nil))
        XCTAssertThrowsError(try store.read("day"))
        XCTAssertThrowsError(try store.replace("day", with: Data()))
        XCTAssertThrowsError(try store.remove("day"))
        XCTAssertThrowsError(try files.original(file, under: root, identity: id, offset: 0, limit: 1))
        XCTAssertEqual(try Data(contentsOf: link), Data([42]))
    }

    func testSharingViolationLeavesImportAvailableUntilTheWriterCloses() async throws {
        let root = try directory(), projects = root.appendingPathComponent("projects", isDirectory: true)
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let file = projects.appendingPathComponent("demo.jsonl")
        let stamp = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-60))
        let line = #"{"type":"user","timestamp":"\#(stamp)","sessionId":"demo","promptId":"turn","origin":{"kind":"human"},"message":{"role":"user"}}"#
        try Data((line + "\n").utf8).write(to: file)
        let now = Date().addingTimeInterval(1)
        let storage = WindowsHistoryStorage(root: root)
        let sources = HistoryImportSources(homes: [.claude: [root]], files: WindowsFileSystem())
        do {
            let writer = try XCTUnwrap(CreateFileW(WindowsFiles.wide(file), DWORD(GENERIC_WRITE), 0,
                nil, DWORD(OPEN_EXISTING), 0, nil))
            guard writer != INVALID_HANDLE_VALUE else { return XCTFail("Cannot open the writer") }
            defer { CloseHandle(writer) }
            let reader = HistoryRecorder(storage: storage, clock: { now })
            let result = try await reader.startImport(sources)
            XCTAssertTrue(result.stopped)
            let estimate = try await reader.estimateImport(sources)
            let retry = try XCTUnwrap(EngineHistoryImport(estimate))
            XCTAssertEqual(retry.state, .stopped)
            XCTAssertEqual(retry.failures, 1)
        }
        let reader = HistoryRecorder(storage: storage, clock: { now })
        let result = try await reader.startImport(sources)
        XCTAssertFalse(result.stopped)
        XCTAssertTrue(result.skippedFiles.isEmpty)
        XCTAssertEqual(result.tasks, 1)
    }

    func testOriginalUsesTheOpenFileIdentityAndAllowsAWriter() throws {
        let root = try directory(), home = root.appendingPathComponent("home", isDirectory: true)
        let files = WindowsFileSystem(), file = home.appendingPathComponent("log")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: file)
        let id = try XCTUnwrap(files.metadata(file)?.identity)
        let writer = try XCTUnwrap(CreateFileW(WindowsFiles.wide(file), DWORD(GENERIC_WRITE),
            DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE), nil, DWORD(OPEN_EXISTING), 0, nil))
        guard writer != INVALID_HANDLE_VALUE else { return XCTFail("Cannot open the writer") }
        defer { CloseHandle(writer) }
        XCTAssertEqual(try files.original(file, under: home, identity: id, offset: 1, limit: 2), Data([2, 3]))
        XCTAssertEqual(try files.original(file, under: home, identity: id, offset: 3, limit: 8 << 20), Data([4]))
        XCTAssertThrowsError(try files.original(file, under: home, identity: "wrong", offset: 0, limit: 1))
        XCTAssertThrowsError(try files.original(file, under: file, identity: id, offset: 0, limit: 1))
        XCTAssertThrowsError(try files.original(file, under: home, identity: id, offset: .max, limit: 1))
        for limit in [-1, 0, (8 << 20) + 1] {
            XCTAssertThrowsError(try files.original(file, under: home, identity: id, offset: 0, limit: limit))
        }
        let outside = root.appendingPathComponent("home-other")
        try Data([5]).write(to: outside)
        let outsideID = try XCTUnwrap(files.metadata(outside)?.identity)
        XCTAssertThrowsError(try files.original(outside, under: home, identity: outsideID, offset: 0, limit: 1))
    }

    func testJunctionAllowedOnlyAtTheSelectedOriginalHome() throws {
        let root = try directory(), home = root.appendingPathComponent("actual", isDirectory: true)
        let link = root.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        let file = home.appendingPathComponent("log"), files = WindowsFileSystem()
        try Data([8]).write(to: file)
        let id = try XCTUnwrap(files.metadata(file)?.identity)
        let system = WindowsEnvironment.value("SystemRoot", in: ProcessInfo.processInfo.environment) ?? "C:\\Windows"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: system).appendingPathComponent("System32/WindowsPowerShell/v1.0/powershell.exe")
        process.arguments = ["-NoProfile", "-NonInteractive", "-Command",
            "$ErrorActionPreference='Stop'; New-Item -ItemType Junction -Path $env:PACER_LINK -Target $env:PACER_TARGET | Out-Null"]
        process.environment = WindowsEnvironment.replacing("PACER_LINK", with: WindowsCodexExecutableDiscovery.path(link), in:
            WindowsEnvironment.replacing("PACER_TARGET", with: WindowsCodexExecutableDiscovery.path(home), in: ProcessInfo.processInfo.environment))
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        try process.run()
        TestWait.whileRunning(process)
        if process.isRunning { process.terminate(); return XCTFail("Junction setup timed out") }
        XCTAssertEqual(process.terminationStatus, 0)
        defer { _ = RemoveDirectoryW(WindowsFiles.wide(link)) }
        XCTAssertThrowsError(try WindowsHistoryStorage(root: root).prepare())
        let viaLink = link.appendingPathComponent("log")
        XCTAssertThrowsError(try files.original(viaLink, under: root, identity: id, offset: 0, limit: 1))
        XCTAssertEqual(try files.original(viaLink, under: link, identity: id, offset: 0, limit: 1), Data([8]))
    }
}
