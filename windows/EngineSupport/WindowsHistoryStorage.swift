import CWindowsSupport
import Foundation
import PacerCore
import WinSDK

/// History inherits access for the user, SYSTEM and Administrators from Local AppData.
struct WindowsHistoryStorage: HistoryStorage {
    // Shards stop at 2 MiB. The manifest and import checkpoints can be larger.
    private static let maximumBytes = 64 << 20
    private static let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: #"\/:*?"<>|"#))
    private let directory: URL
    private let files: WindowsProgressPluginStorage

    init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("CodexPacerIsland", isDirectory: true)) {
        directory = root.appendingPathComponent("History", isDirectory: true)
        files = WindowsProgressPluginStorage(profile: root)
    }

    init(fixture: EngineHistoryFixture) {
        directory = fixture.root.appendingPathComponent("store", isDirectory: true)
        files = WindowsProgressPluginStorage(profile: fixture.root)
    }

    func prepare() throws {
        try files.validate(directory)
        if !files.exists(directory) { try files.createDirectory(directory, permissions: 0o700) }
        try requireDirectory()
        for name in try files.names(in: directory) where Self.temporary(name) {
            try? files.remove(directory.appendingPathComponent(name))
        }
    }

    private func requireDirectory() throws {
        try files.validate(directory)
        guard files.isDirectory(directory) else { throw CocoaError(.fileWriteNoPermission) }
    }

    private static func plain(_ name: String) -> Bool {
        guard !name.isEmpty, name.unicodeScalars.first != ".", name.unicodeScalars.last != ".",
              name.unicodeScalars.last != " ", name.rangeOfCharacter(from: forbidden) == nil else { return false }
        let stem = name.prefix { $0 != "." }.trimmingCharacters(in: .whitespaces).uppercased()
        if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$", "CLOCK$"].contains(stem) { return false }
        if stem.count == 4, stem.hasPrefix("COM") || stem.hasPrefix("LPT"),
           let digit = stem.last, "0123456789¹²³".contains(digit) { return false }
        return true
    }

    private static func temporary(_ name: String) -> Bool {
        guard name.hasPrefix("."), name.dropLast(36).last == "-", UUID(uuidString: String(name.suffix(36))) != nil else { return false }
        return plain(String(name.dropFirst().dropLast(37)))
    }

    private func file(_ name: String) throws -> URL {
        guard Self.plain(name) else { throw CocoaError(.fileReadInvalidFileName) }
        try requireDirectory()
        return directory.appendingPathComponent(name)
    }

    func names() throws -> Set<String> {
        try requireDirectory()
        return try files.names(in: directory).filter(Self.plain)
    }

    func read(_ name: String) throws -> Data {
        let url = try file(name)
        try files.validate(url)
        return try WindowsFileSystem().readRegularFile(url, maximumBytes: Self.maximumBytes)
    }

    func replace(_ name: String, with bytes: Data) throws {
        guard bytes.count <= Self.maximumBytes else { throw CocoaError(.fileWriteUnknown) }
        try files.replace(file(name), with: bytes, permissions: 0o600)
    }

    func remove(_ name: String) throws { try files.remove(file(name)) }
}

extension WindowsFileSystem: HistoryOriginalFiles {
    package func original(_ file: URL, under home: URL, identity: String, offset: UInt64, limit: Int) throws -> Data {
        let root = home.standardizedFileURL, path = file.standardizedFileURL
        let parts = path.pathComponents, base = root.pathComponents
        guard home.isFileURL, file.isFileURL, !root.path.utf8.contains(0), !path.path.utf8.contains(0),
              parts.starts(with: base), parts.count > base.count, offset <= UInt64(Int64.max), (1...8 << 20).contains(limit)
        else { throw CocoaError(.fileReadNoPermission) }

        // Follow a junction at the selected home only. Keep that directory open for the final path check.
        let sharing = DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE)
        guard let parent = CreateFileW(WindowsFiles.wide(root), DWORD(FILE_READ_ATTRIBUTES), sharing, nil,
            DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_BACKUP_SEMANTICS), nil), parent != INVALID_HANDLE_VALUE
        else { throw CocoaError(.fileReadNoPermission) }
        defer { CloseHandle(parent) }
        let relative = parts.dropFirst(base.count)
        guard relative.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains(":") && !$0.contains("\\") })
        else { throw CocoaError(.fileReadNoPermission) }
        var current = root
        for part in relative.dropLast() {
            current.appendPathComponent(part, isDirectory: true)
            guard let attributes = try Self.attributes(current),
                  attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == DWORD(FILE_ATTRIBUTE_DIRECTORY)
            else { throw CocoaError(.fileReadNoPermission) }
        }
        guard let handle = CreateFileW(WindowsFiles.wide(path), DWORD(GENERIC_READ), sharing, nil,
            DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_OPEN_REPARSE_POINT), nil), handle != INVALID_HANDLE_VALUE
        else { throw CocoaError(.fileReadNoPermission) }
        defer { CloseHandle(handle) }
        var before = pacer_file_metadata(), after = pacer_file_metadata()
        guard pacer_read_handle_metadata(handle, 0, &before) != 0, before.regular != 0, before.links == 1,
              before.identity == identity, pacer_handle_under(handle, parent) != 0 else { throw CocoaError(.fileReadNoPermission) }
        var position = LARGE_INTEGER()
        position.QuadPart = Int64(offset)
        var bytes = Data(count: limit), received: DWORD = 0
        guard SetFilePointerEx(handle, position, nil, DWORD(FILE_BEGIN)),
              bytes.withUnsafeMutableBytes({ ReadFile(handle, $0.baseAddress, DWORD(limit), &received, nil) }),
              pacer_read_handle_metadata(handle, 0, &after) != 0, after.changed == before.changed, after.regular != 0, after.links == 1
        else { throw CocoaError(.fileReadUnknown) }
        bytes.count = Int(received)
        return bytes
    }
}
