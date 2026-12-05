import Foundation

/// One synchronous uninstall stages every edit here before it changes the profile.
package final class ProgressUninstallFiles: ClaudeHookStorage, @unchecked Sendable {
    private enum Original {
        case required(Data)
        case optional(Data?)

        var bytes: Data? {
            switch self {
            case .required(let bytes): return bytes
            case .optional(let bytes): return bytes
            }
        }
    }

    private struct Edit {
        let file: URL
        let bytes: Data?
        let permissions: UInt16
    }

    private let storage: any ProgressPluginStorage
    private let assumedProgressDirectory: URL?
    private var originals: [URL: Original] = [:]
    private var edits: [Edit] = []
    private var removed: Set<URL> = []
    private var directories: [URL] = []

    package init(_ storage: any ProgressPluginStorage, assumingProgressDirectory directory: URL? = nil) {
        self.storage = storage
        assumedProgressDirectory = directory?.standardizedFileURL
    }

    package func validate(_ file: URL) throws { try storage.validate(file) }
    package func isDirectory(_ file: URL) -> Bool { storage.isDirectory(file) }
    package func isReadable(_ file: URL) -> Bool { storage.isReadable(file) }

    package func exists(_ file: URL) -> Bool {
        // Kimi must inspect mcp.json even after the progress directory was deleted.
        if let assumedProgressDirectory, file.standardizedFileURL.path == assumedProgressDirectory.path { return true }
        if removed.contains(file) { return false }
        let present = storage.exists(file)
        if !present, originals[file] == nil { originals[file] = .optional(nil) }
        return present
    }

    private func record(_ file: URL, _ original: Original) throws {
        if let previous = originals[file] {
            guard previous.bytes == original.bytes else { throw ClaudeHookInstaller.Failure.changedSettings }
        } else { originals[file] = original }
    }

    private func currentIfPresent(_ file: URL) throws -> Data? {
        try validate(file)
        return try storage.exists(file) ? storage.read(file) : nil
    }

    package func readIfPresent(_ file: URL) throws -> Data? {
        let bytes = try currentIfPresent(file)
        try record(file, .optional(bytes))
        return bytes
    }

    package func read(_ file: URL) throws -> Data { try read(file, maximumBytes: Int.max) }

    package func read(_ file: URL, maximumBytes: Int) throws -> Data {
        try validate(file)
        let bytes: Data
        do { bytes = try storage.read(file) }
        catch {
            if originals[file] == nil, !storage.exists(file) { originals[file] = .optional(nil) }
            throw error
        }
        guard bytes.count <= maximumBytes else { throw ClaudeHookInstaller.Failure.invalidSettings }
        try record(file, .required(bytes))
        return bytes
    }

    package func createDirectory(_ url: URL, permissions: UInt16) throws { throw ClaudeHookInstaller.Failure.changedSettings }

    package func replace(_ file: URL, with data: Data, permissions: UInt16) throws {
        if originals[file]?.bytes == nil { _ = try read(file) }
        edits.append(Edit(file: file, bytes: data, permissions: permissions))
    }

    package func remove(_ file: URL) throws {
        if originals[file]?.bytes == nil { _ = try read(file) }
        edits.append(Edit(file: file, bytes: nil, permissions: 0))
        removed.insert(file)
    }

    /// Stage a change to a file already inspected, including one observed to be absent.
    package func stage(_ file: URL, _ bytes: Data?) throws {
        guard let original = originals[file] else { throw ClaudeHookInstaller.Failure.changedSettings }
        if bytes == nil { removed.insert(file) }
        guard bytes != original.bytes else { return }
        edits.append(Edit(file: file, bytes: bytes, permissions: 0o600))
    }

    package func pruneIfEmpty(_ directory: URL) throws {
        if try storage.names(in: directory).allSatisfy({ removed.contains(directory.appendingPathComponent($0)) }) {
            directories.append(directory)
        }
    }

    package func pruneExistingDirectory(_ directory: URL) throws {
        try validate(directory)
        guard isDirectory(directory) else { return }
        let path = directory.standardizedFileURL.path
        let children = removed.filter { $0.deletingLastPathComponent().standardizedFileURL.path == path }.map(\.lastPathComponent)
        if try storage.names(in: directory).isSubset(of: children) { directories.append(directory) }
    }

    private func recheck(_ file: URL, _ original: Original) throws {
        let bytes: Data?
        switch original {
        case .required:
            try validate(file)
            bytes = try storage.read(file)
        case .optional:
            bytes = try currentIfPresent(file)
        }
        guard bytes == original.bytes else { throw ClaudeHookInstaller.Failure.changedSettings }
    }

    package func finish(checkOnly: Bool) throws {
        for (file, original) in originals { try recheck(file, original) }
        guard !checkOnly else { return }
        for edit in edits {
            guard let original = originals[edit.file] else { throw ClaudeHookInstaller.Failure.changedSettings }
            try recheck(edit.file, original)
            if let bytes = edit.bytes { try storage.replace(edit.file, with: bytes, permissions: edit.permissions) }
            else { try storage.remove(edit.file) }
        }
        for directory in directories where try storage.names(in: directory).isEmpty {
            try storage.removeEmptyDirectory(directory)
        }
    }
}
