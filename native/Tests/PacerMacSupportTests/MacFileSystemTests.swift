import Darwin
import Foundation
import PacerMacSupport
import XCTest
@testable import PacerCore

final class MacFileSystemTests: XCTestCase {
    private func fixture() -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pacer-files-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func testCodexProbeMatchesFoundationAcrossReplacementAndBrokenLinks() throws {
        let home = fixture(), manager = FileManager.default
        let file = home.appendingPathComponent("sessions/rollout-测试.jsonl")
        let link = home.appendingPathComponent("sessions/link.jsonl")
        func check(_ url: URL) throws {
            let original = try manager.attributesOfItem(atPath: url.path)
            let actual = try XCTUnwrap(MacFileSystem.codexMetadata(url))
            XCTAssertEqual(actual.identity, String(try XCTUnwrap(original[.systemFileNumber] as? NSNumber).uint64Value))
            XCTAssertEqual(actual.size, try XCTUnwrap(original[.size] as? NSNumber).uint64Value)
        }
        XCTAssertNil(MacFileSystem.codexMetadata(file))
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([1, 2]).write(to: file)
        try manager.createSymbolicLink(at: link, withDestinationURL: file)
        try check(file); try check(link)
        let first = MacFileSystem.codexMetadata(file)
        try Data([3, 4]).write(to: file, options: .atomic)
        try check(file)
        XCTAssertNotEqual(first?.identity, MacFileSystem.codexMetadata(file)?.identity)
        try manager.removeItem(at: file)
        XCTAssertNil(MacFileSystem.codexMetadata(file))
        try check(link)
    }

    func testIndexNameFilterAllowsLinkResolutionAcrossParentSegments() throws {
        let home = fixture(), manager = FileManager.default
        let sessions = home.appendingPathComponent("sessions", isDirectory: true)
        try manager.createDirectory(at: sessions.appendingPathComponent("day"), withIntermediateDirectories: true)
        let file = sessions.appendingPathComponent("target.jsonl")
        try Data().write(to: file)
        try manager.createSymbolicLink(at: sessions.appendingPathComponent("alias.jsonl"), withDestinationURL: file)
        let path = sessions.path + "/day/../alias.jsonl"
        let resolved = try XCTUnwrap(CodexHookSpool.transcript(path, home: home))
        XCTAssertEqual(CodexHookSpool.TranscriptRoot(home).transcript(path, matchingNames: [resolved.lastPathComponent]), resolved)
    }

    func testMetadataDescribesTheLinkUnlessFollowingIsRequested() throws {
        let directory = fixture(), files = MacFileSystem()
        let target = directory.appendingPathComponent("target.json"), link = directory.appendingPathComponent("auth.json")
        XCTAssertTrue(files.replace(target, with: Data("synthetic".utf8)))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let entry = try XCTUnwrap(files.metadata(link)), destination = try XCTUnwrap(files.metadata(target))
        XCTAssertFalse(entry.isRegularFile)
        XCTAssertNotEqual(entry.identity, destination.identity)
        XCTAssertEqual(files.metadata(link, followingSymbolicLinks: true), destination)
        let attributes = try FileManager.default.attributesOfItem(atPath: link.path)
        XCTAssertEqual(entry.size, (attributes[.size] as? NSNumber)?.uint64Value)
        let created = try XCTUnwrap(link.resourceValues(forKeys: [.creationDateKey]).creationDate)
        XCTAssertEqual(try XCTUnwrap(entry.created).timeIntervalSince1970, created.timeIntervalSince1970, accuracy: 0.001)

        let fingerprint = CodexClient.authenticationFingerprint(home: directory, files: files)
        try Data("a longer synthetic destination".utf8).write(to: target)
        XCTAssertEqual(CodexClient.authenticationFingerprint(home: directory, files: files), fingerprint,
            "Authentication metadata describes the link, as attributesOfItem does")
        try FileManager.default.removeItem(at: target)
        XCTAssertNotNil(files.metadata(link), "A dangling link still has directory-entry metadata")
        XCTAssertNil(files.metadata(link, followingSymbolicLinks: true))
    }

    func testReplacementKeepsPrivatePermissionsAndCleansUpAfterRenameFailure() throws {
        let directory = fixture(), files = MacFileSystem(), original = Data("previous synthetic value".utf8)
        let target = directory.appendingPathComponent("settings.json")
        XCTAssertTrue(files.replace(target, with: original))
        XCTAssertEqual(try Data(contentsOf: target), original)
        let directoryMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber)
        let fileMode = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(directoryMode.intValue & 0o777, 0o700)
        XCTAssertEqual(fileMode.intValue & 0o777, 0o600)
        XCTAssertTrue(files.replace(target, with: Data("next synthetic value".utf8)))
        XCTAssertEqual(try Data(contentsOf: target), Data("next synthetic value".utf8))

        let blocked = directory.appendingPathComponent("blocked.json")
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        let preserved = blocked.appendingPathComponent("previous.json")
        try original.write(to: preserved)
        XCTAssertFalse(files.replace(blocked, with: Data("replacement".utf8)))
        XCTAssertEqual(try Data(contentsOf: preserved), original)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: directory.path)), ["settings.json", "blocked.json"])
    }

    func testHookReadsAreBoundedAndRefuseLinks() throws {
        let directory = fixture(), files: any CodexHookInspectionFiles = MacFileSystem()
        let target = directory.appendingPathComponent(".settings"), link = directory.appendingPathComponent("link")
        let contents = Data("synthetic".utf8)
        XCTAssertTrue(files.replace(target, with: contents))
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertEqual(try files.readRegularFile(target, maximumBytes: contents.count), contents)
        XCTAssertThrowsError(try files.readRegularFile(target, maximumBytes: contents.count - 1)) {
            XCTAssertEqual(($0 as? CocoaError)?.code, .fileReadTooLarge)
        }
        XCTAssertThrowsError(try files.readRegularFile(link, maximumBytes: contents.count))
        XCTAssertEqual(try files.namesIncludingHidden(in: directory, limit: 3), [".settings", "link"])
        XCTAssertEqual(try files.namesIncludingHidden(in: directory, limit: 1).count, 1)
        let folder = directory.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let alias = directory.appendingPathComponent("alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        XCTAssertThrowsError(try files.namesIncludingHidden(in: alias, limit: 1))
    }

    func testHookReadRejectsFIFOWithoutAWriter() async throws {
        let directory = fixture(), files = MacFileSystem()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fifo = directory.appendingPathComponent("config.toml")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        let rejected = expectation(description: "FIFO rejected without waiting for a writer")
        DispatchQueue.global().async {
            defer { rejected.fulfill() }
            do {
                _ = try files.readRegularFile(fifo, maximumBytes: 1024)
                XCTFail("A FIFO is not a regular file")
            } catch {}
        }
        await fulfillment(of: [rejected], timeout: 1)
    }

    @MainActor
    func testHookWatchFollowsAReplacedPluginVersionDirectory() async throws {
        let home = fixture(), files = FileManager.default
        let hooks = CodexHookPlugin.Layout(home: home).cachedHooks
        let version = hooks.deletingLastPathComponent().deletingLastPathComponent()
        let relativeHooks = hooks.path.dropFirst(version.path.count + 1)
        let replacement = home.appendingPathComponent("replacement", isDirectory: true)
        let replacementHooks = replacement.appendingPathComponent(String(relativeHooks))
        XCTAssertTrue(MacFileSystem().replace(hooks, with: Data("original".utf8)))
        XCTAssertTrue(MacFileSystem().replace(replacementHooks, with: Data("replacement".utf8)))
        var changes: [Set<URL>] = []
        let watch = MacCodexHookFileWatch(home: home, inputs: [hooks]) { changes.append($0) }
        defer { withExtendedLifetime(watch) {} }

        try files.moveItem(at: version, to: home.appendingPathComponent("old-version"))
        try files.moveItem(at: replacement, to: version)
        let replaced = try await TestWait.until { changes.count == 1 }
        XCTAssertTrue(replaced)
        XCTAssertEqual(changes.first, [hooks])

        let handle = try FileHandle(forWritingTo: hooks)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([10]))
        try handle.close()
        let edited = try await TestWait.until { changes.count == 2 }
        XCTAssertTrue(edited)
        XCTAssertEqual(changes.last, [hooks])
    }

    func testChangeTicksTrackStatusChangesIndependentlyOfModificationTime() throws {
        let directory = fixture(), files = MacFileSystem()
        let cli = directory.appendingPathComponent("codex")
        XCTAssertTrue(files.replace(cli, with: Data([1])))
        let before = try XCTUnwrap(files.metadata(cli))
        Thread.sleep(forTimeInterval: 0.01)
        XCTAssertEqual(chmod(cli.path, 0o700), 0)
        let after = try XCTUnwrap(files.metadata(cli))
        var info = stat()
        XCTAssertEqual(lstat(cli.path, &info), 0)
        XCTAssertEqual(after.changeTicks, Int64(info.st_ctimespec.tv_sec) * 10_000_000 + Int64(info.st_ctimespec.tv_nsec) / 100)
        XCTAssertGreaterThan(try XCTUnwrap(after.changeTicks), try XCTUnwrap(before.changeTicks))
        XCTAssertEqual(before.modified, after.modified)
        XCTAssertEqual(before.identity, after.identity)
    }
}
