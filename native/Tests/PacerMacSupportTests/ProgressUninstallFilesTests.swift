import Foundation
import PacerCore
import XCTest

final class ProgressUninstallFilesTests: XCTestCase {
    private final class Storage: ProgressPluginStorage, @unchecked Sendable {
        var files: [URL: Data] = [:]
        var directories: Set<URL> = []
        var mutations: [URL] = []
        var permissions: [URL: UInt16] = [:]
        var afterReplace: (() -> Void)?

        func validate(_ url: URL) throws {}
        func exists(_ url: URL) -> Bool { files[url] != nil || directories.contains(url) }
        func isDirectory(_ url: URL) -> Bool { directories.contains(url) }
        func isReadable(_ url: URL) -> Bool { files[url] != nil }
        func read(_ url: URL) throws -> Data {
            guard let data = files[url] else { throw CocoaError(.fileReadNoSuchFile) }
            return data
        }
        func names(in directory: URL) throws -> Set<String> {
            guard directories.contains(directory) else { throw CocoaError(.fileReadNoSuchFile) }
            let entries = directories.union(files.keys)
            return Set(entries.filter { $0 != directory && $0.deletingLastPathComponent().path == directory.path }.map(\.lastPathComponent))
        }
        func createDirectory(_ url: URL, permissions: UInt16) throws {
            mutations.append(url)
            directories.insert(url)
        }
        func replace(_ url: URL, with data: Data, permissions: UInt16) throws {
            mutations.append(url)
            files[url] = data
            self.permissions[url] = permissions
            afterReplace?()
        }
        func remove(_ url: URL) throws {
            mutations.append(url)
            files.removeValue(forKey: url)
        }
        func removeEmptyDirectory(_ url: URL) throws {
            guard try names(in: url).isEmpty else { throw CocoaError(.fileWriteUnknown) }
            mutations.append(url)
            directories.remove(url)
        }
    }

    private let root = URL(fileURLWithPath: "/fixture/progress", isDirectory: true)
    private let old = Data([1]), new = Data([2])

    func testChangedOriginalBlocksAllWritesAndRereadingDoesNotRebase() throws {
        let storage = Storage(), first = root.appendingPathComponent("first"), last = root.appendingPathComponent("last")
        storage.files = [first: old, last: old]
        let files = ProgressUninstallFiles(storage)
        try files.replace(first, with: new, permissions: 0o600)
        _ = try files.readIfPresent(last)
        storage.files[last] = new
        XCTAssertThrowsError(try files.readIfPresent(last))
        XCTAssertThrowsError(try files.finish(checkOnly: true))
        XCTAssertThrowsError(try files.finish(checkOnly: false))
        XCTAssertTrue(storage.mutations.isEmpty)
        XCTAssertEqual(storage.files, [first: old, last: new])
    }

    func testCheckOnlyLeavesFilesAndPruneCandidatesIntact() throws {
        let storage = Storage(), receipt = root.appendingPathComponent("receipt"), config = root.deletingLastPathComponent().appendingPathComponent("config")
        storage.files = [receipt: old, config: old]
        storage.directories = [root]
        let files = ProgressUninstallFiles(storage)
        try files.replace(config, with: new, permissions: 0o640)
        try files.remove(receipt)
        XCTAssertFalse(files.exists(receipt))
        try files.pruneIfEmpty(root)
        try files.finish(checkOnly: true)
        XCTAssertTrue(storage.mutations.isEmpty)
        XCTAssertEqual(storage.files, [receipt: old, config: old])
        XCTAssertTrue(storage.isDirectory(root))
        try files.finish(checkOnly: false)
        XCTAssertEqual(storage.mutations, [config, receipt, root])
        XCTAssertEqual(storage.permissions[config], 0o640)
    }

    func testCreationAfterAnAbsentReadBlocksAllEdits() throws {
        let absent = root.appendingPathComponent("missing"), other = root.appendingPathComponent("other")
        for probeOnly in [false, true] {
            let storage = Storage(), files = ProgressUninstallFiles(storage)
            if probeOnly { XCTAssertFalse(files.exists(absent)) }
            else { XCTAssertNil(try files.readIfPresent(absent)) }
            storage.files[other] = old
            try files.remove(other)
            try files.stage(absent, new)
            storage.files[absent] = Data()
            XCTAssertThrowsError(try files.finish(checkOnly: true))
            XCTAssertThrowsError(try files.finish(checkOnly: false))
            XCTAssertTrue(storage.mutations.isEmpty)
            XCTAssertEqual(storage.files[absent], Data())
        }
    }

    func testDeletionAfterReadingAFileBlocksAllEdits() throws {
        let file = root.appendingPathComponent("config"), other = root.appendingPathComponent("other")
        for required in [false, true] {
            let storage = Storage()
            storage.files = [file: old, other: old]
            let files = ProgressUninstallFiles(storage)
            try files.remove(other)
            if required { _ = try files.read(file) }
            else { _ = try files.readIfPresent(file) }
            storage.files.removeValue(forKey: file)
            XCTAssertThrowsError(try files.finish(checkOnly: false))
            XCTAssertTrue(storage.mutations.isEmpty)
        }
    }

    func testVirtualDirectoryAndEqualReplacementsKeepTheirCallerSemantics() throws {
        let storage = Storage(), file = root.appendingPathComponent("config")
        storage.files[file] = old
        let files = ProgressUninstallFiles(storage, assumingProgressDirectory: root)
        XCTAssertTrue(files.exists(root))
        XCTAssertFalse(files.isDirectory(root))
        XCTAssertThrowsError(try files.createDirectory(root, permissions: 0o700))
        XCTAssertThrowsError(try files.read(file, maximumBytes: 0))
        XCTAssertEqual(try files.readIfPresent(file), old)
        try files.stage(file, old)
        try files.replace(file, with: old, permissions: 0o644)
        try files.finish(checkOnly: false)
        XCTAssertEqual(storage.mutations, [file])
        XCTAssertEqual(storage.permissions[file], 0o644)
    }

    func testCommitRechecksEachFileAndRechecksEmptinessBeforePruning() throws {
        let storage = Storage(), first = root.appendingPathComponent("first"), last = root.appendingPathComponent("last")
        storage.files = [first: old, last: old]
        let files = ProgressUninstallFiles(storage)
        try files.replace(first, with: new, permissions: 0o600)
        try files.remove(last)
        storage.afterReplace = { [weak storage] in storage?.files[last] = Data([3]) }
        XCTAssertThrowsError(try files.finish(checkOnly: false))
        XCTAssertEqual(storage.mutations, [first])
        XCTAssertEqual(storage.files[last], Data([3]))

        let prune = ProgressUninstallFiles(storage)
        storage.directories = [root]
        try prune.remove(first)
        try prune.remove(last)
        try prune.pruneExistingDirectory(root)
        let foreign = root.appendingPathComponent("foreign")
        storage.files[foreign] = old
        try prune.finish(checkOnly: false)
        XCTAssertTrue(storage.isDirectory(root))
        XCTAssertEqual(storage.files, [foreign: old])
    }
}
