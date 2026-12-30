import Foundation
import PacerCore

struct EngineHistoryFixture: Sendable {
    let root: URL

    static func parse(_ arguments: [String], reference: Bool) throws -> Self? {
        let flags = arguments.indices.filter { arguments[$0] == "--history-fixture" }
        guard let index = flags.first else { return nil }
        guard reference, flags.count == 1, arguments.indices.contains(index + 1),
              WindowsURLHandler.localDrivePath(arguments[index + 1]) else { throw EngineCommand.Failure.invalid }
        let root = URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        let manager = FileManager.default
        var data = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        if let local = WindowsEnvironment.value("LOCALAPPDATA", in: ProcessInfo.processInfo.environment) {
            data.append(URL(fileURLWithPath: local, isDirectory: true))
        }
        return try Self(root: root, profile: manager.homeDirectoryForCurrentUser, data: data)
    }

    init(root: URL, profile: URL, data: [URL]) throws {
        let root = root.standardizedFileURL
        let files = WindowsFileSystem()
        let storage = WindowsLocalProfileStorage()
        guard root.isFileURL, files.metadata(root)?.isDirectory == true else { throw EngineCommand.Failure.invalid }
        try storage.validate(root)
        for child in ["store", "antigravity-cli"] + HarnessRegistry.ids.map(\.rawValue) {
            try storage.validate(root.appendingPathComponent(child, isDirectory: true))
        }
        var excluded = [".codex", ".claude", ".dsh", ".gemini", ".workbuddy", ".workbuddy-ai"].map { profile.appendingPathComponent($0, isDirectory: true) }
        for folder in data {
            for name in ["CodexPacer", "CodexPacerIsland"] { excluded.append(folder.appendingPathComponent(name, isDirectory: true)) }
        }
        let paths = Set(excluded.map { $0.standardizedFileURL.path.lowercased() })
        // Also catch drive and short-name aliases of an existing directory.
        let identities = Set(excluded.compactMap { files.metadata($0, followingSymbolicLinks: true)?.identity })
        var current = root
        while current.path.count > 3 {
            if paths.contains(current.path.lowercased()) { throw EngineCommand.Failure.invalid }
            if let id = files.metadata(current)?.identity, identities.contains(id) { throw EngineCommand.Failure.invalid }
            let parent = current.deletingLastPathComponent()
            if current == parent { break }
            current = parent
        }
        self.root = root
    }
}

// A test can create its logs after the fixed reference clock. Use the first record's timestamp.
extension EngineHistoryFixture: HistoryOriginalFiles {
    func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        guard let value = WindowsFileSystem().metadata(url, followingSymbolicLinks: false) else { return nil }
        return .init(identity: value.identity, size: value.size, modified: value.modified, created: nil,
                     isRegularFile: value.isRegularFile, isDirectory: value.isDirectory, changeTicks: value.changeTicks)
    }

    func entries(in directory: URL) throws -> [URL] { try WindowsFileSystem().entries(in: directory) }

    func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        guard let file = metadata(url), file.isRegularFile else { throw CocoaError(.fileReadNoPermission) }
        return try original(url, under: root, identity: file.identity, offset: offset, limit: maximumBytes)
    }

    func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data {
        try WindowsFileSystem().original(file, under: root, identity: identity, offset: offset, limit: limit)
    }

    func replace(_ url: URL, with data: Data) -> Bool { false }
}
