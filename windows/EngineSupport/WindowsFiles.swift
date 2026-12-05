#if os(Windows)
import Foundation
import PacerCore
import CWindowsSupport
import WinSDK

enum WindowsFiles {
    // Win32 IO gets the extended path; stored URLs and source identities stay
    // canonical. This also works in hosts that have not opted out of MAX_PATH.
    static func extendedPath(_ path: String) -> String {
        let value = path.replacingOccurrences(of: "/", with: "\\")
        if value.hasPrefix("\\\\?\\") { return value }
        if value.hasPrefix("\\\\") { return "\\\\?\\UNC\\" + value.dropFirst(2) }
        if value.count >= 3, value[value.index(after: value.startIndex)] == ":" { return "\\\\?\\" + value }
        return value
    }
    static func wide(_ url: URL) -> [UInt16] { Array(extendedPath(WindowsCodexExecutableDiscovery.path(url)).utf16) + [0] }
    static func replace(_ source: URL, with destination: URL) -> Bool {
        let from = wide(source), to = wide(destination)
        return pacer_replace_file(from, to) != 0
    }
}

/// Addresses only Pacer's own Credential Manager item.
struct WindowsCredentialStore: PlatformCredentialStore {
    private let name = Array("CodexPacer/DeepSeek/api-key".utf16) + [0]
    func read() -> Data? {
        var bytes = [UInt8](repeating: 0, count: 2560)
        let count = pacer_read_credential(name, &bytes, bytes.count)
        defer { _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        guard count > 0 else { return nil }
        return Data(bytes.prefix(Int(count)))
    }
    var exists: Bool { read() != nil }
    func save(_ data: Data) -> Bool {
        var bytes = Array(data)
        defer { _ = bytes.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
        guard !bytes.isEmpty, bytes.count <= 2560 else { return false }
        return pacer_write_credential(name, bytes, bytes.count) != 0
    }
    func remove() { _ = removeChecked() }
    func removeChecked() -> Bool { pacer_remove_credential(name) != 0 }
}

extension DeepSeekAPIKeyStore {
    private static var applicationStore: Self { Self(store: WindowsCredentialStore()) }
    public static func read() -> String? { applicationStore.read() }
    public static var exists: Bool { applicationStore.hasKey }
    @discardableResult public static func save(_ value: String) -> Bool { applicationStore.save(value) }
    @discardableResult public static func remove() -> Bool { WindowsCredentialStore().removeChecked() }
}

public struct WindowsFileSystem: CodexHookInspectionFiles {
    public init() {}
    public func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        guard url.isFileURL else { return nil }
        var info = pacer_file_metadata()
        guard pacer_read_file_metadata(WindowsFiles.wide(url), followingSymbolicLinks ? 1 : 0, &info) != 0 else { return nil }
        return Self.metadata(info)
    }

    private static func metadata(_ info: pacer_file_metadata) -> PlatformFileMetadata {
        func date(_ ticks: UInt64) -> Date { Date(timeIntervalSince1970: Double(ticks) / 10_000_000 - 11_644_473_600) }
        return .init(identity: "\(info.volume):\(info.file_low):\(info.file_high)", size: info.size,
            modified: date(info.modified), created: date(info.created), isRegularFile: info.regular != 0, isDirectory: info.directory != 0,
            changeTicks: info.changed > 0 ? info.changed - 116_444_736_000_000_000 : nil)
    }
    public func entries(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }
    public func entries(in directory: URL, maximum: Int) throws -> [URL] {
        var files: [URL] = []
        var visited = 0
        try enumerate(directory) { name, attributes in
            guard visited < maximum else { throw CocoaError(.fileReadTooLarge) }
            visited += 1
            if attributes & DWORD(FILE_ATTRIBUTE_HIDDEN) == 0, !name.hasPrefix(".") {
                files.append(directory.appendingPathComponent(name, isDirectory: attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0))
            }
            return true
        }
        return files
    }

    public func namesIncludingHidden(in directory: URL, limit: Int) throws -> Set<String> {
        var names = Set<String>()
        guard let attributes = try Self.attributes(directory) else { throw CocoaError(.fileReadNoSuchFile) }
        guard attributes & DWORD(FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == DWORD(FILE_ATTRIBUTE_DIRECTORY) else {
            throw CocoaError(.fileReadUnknown)
        }
        if limit > 0 {
            try enumerate(directory) { name, _ in
                names.insert(name)
                return names.count < limit
            }
        }
        return names
    }

    static func attributes(_ url: URL) throws -> DWORD? {
        let attributes = GetFileAttributesW(WindowsFiles.wide(url))
        if attributes != INVALID_FILE_ATTRIBUTES { return attributes }
        let error = GetLastError()
        if error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND { return nil }
        throw CocoaError(.fileReadUnknown)
    }

    private func enumerate(_ directory: URL, visit: (String, DWORD) throws -> Bool) throws {
        var entry = WIN32_FIND_DATAW()
        let pattern = directory.appendingPathComponent("*", isDirectory: false)
        let search = FindFirstFileW(WindowsFiles.wide(pattern), &entry)
        guard search != INVALID_HANDLE_VALUE else {
            let error = GetLastError()
            if error == ERROR_FILE_NOT_FOUND { return } // Empty directory.
            if error == ERROR_PATH_NOT_FOUND { throw CocoaError(.fileReadNoSuchFile) }
            throw CocoaError(.fileReadUnknown)
        }
        defer { FindClose(search) }
        repeat {
            let name = withUnsafeBytes(of: &entry.cFileName) {
                String(decoding: $0.bindMemory(to: UInt16.self).prefix { $0 != 0 }, as: UTF16.self)
            }
            if name != ".", name != "..", try !visit(name, entry.dwFileAttributes) { return }
        } while FindNextFileW(search, &entry)
        guard GetLastError() == ERROR_NO_MORE_FILES else { throw CocoaError(.fileReadUnknown) }
    }

    public func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        try readRegularFile(url, from: 0, maximumBytes: maximumBytes)
    }

    public func readRegularFile(_ url: URL, from offset: UInt64, maximumBytes: Int) throws -> Data {
        try readRegularFile(url, from: offset, maximumBytes: maximumBytes, currentUserOnly: false)
    }
    func readRegularFile(_ url: URL, from offset: UInt64 = 0, maximumBytes: Int, currentUserOnly: Bool,
                         afterRead: () throws -> Void = {}) throws -> Data {
        let access = DWORD(GENERIC_READ) | (currentUserOnly ? DWORD(READ_CONTROL) : 0)
        let file = CreateFileW(WindowsFiles.wide(url), access, DWORD(FILE_SHARE_READ | FILE_SHARE_DELETE),
            nil, DWORD(OPEN_EXISTING), DWORD(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_BACKUP_SEMANTICS), nil)
        guard let file, file != INVALID_HANDLE_VALUE else {
            let error = GetLastError()
            if error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND { throw CocoaError(.fileReadNoSuchFile) }
            throw CocoaError(.fileReadUnknown)
        }
        defer { CloseHandle(file) }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileType(file) == FILE_TYPE_DISK, GetFileInformationByHandle(file, &info),
              info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT | FILE_ATTRIBUTE_DIRECTORY) == 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        if currentUserOnly {
            guard info.nNumberOfLinks == 1 else { throw CocoaError(.fileReadUnknown) }
            var owner: PSID?, descriptor: PSECURITY_DESCRIPTOR?
            guard GetSecurityInfo(file, SE_FILE_OBJECT, DWORD(OWNER_SECURITY_INFORMATION), &owner, nil, nil, nil, &descriptor) == ERROR_SUCCESS
            else { throw CocoaError(.fileReadNoPermission) }
            defer { if let descriptor { _ = LocalFree(descriptor) } }
            guard let owner else { throw CocoaError(.fileReadNoPermission) }
            try WindowsLocalProfileOwner.validate(owner, allowsAdministrators: false)
        }
        var raw = pacer_file_metadata()
        guard pacer_handle_metadata(file, 0, &raw) != 0, raw.regular != 0, raw.size >= offset else {
            throw CocoaError(.fileReadUnknown)
        }
        let before = Self.metadata(raw), length = raw.size - offset
        guard maximumBytes >= 0, length <= UInt64(maximumBytes), let count = DWORD(exactly: length),
              let position = Int64(exactly: offset) else { throw CocoaError(.fileReadTooLarge) }
        if offset > 0 {
            var distance = LARGE_INTEGER()
            distance.QuadPart = position
            guard SetFilePointerEx(file, distance, nil, DWORD(FILE_BEGIN)) else { throw CocoaError(.fileReadUnknown) }
        }
        var bytes = Data(count: Int(count)), received: DWORD = 0
        if count > 0 {
            guard bytes.withUnsafeMutableBytes({ ReadFile(file, $0.baseAddress, count, &received, nil) }), received == count else {
                throw CocoaError(.fileReadUnknown)
            }
        }
        try afterRead()
        guard let after = metadata(url, followingSymbolicLinks: false), before == after, before.changeTicks == after.changeTicks else {
            throw CocoaError(.fileReadUnknown)
        }
        return bytes
    }

    public func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: WindowsFiles.extendedPath(WindowsCodexExecutableDiscovery.path(url))))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return try handle.read(upToCount: maximumBytes) ?? Data()
    }
    public func replace(_ url: URL, with data: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent("." + url.lastPathComponent + "-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: temporary) }
            try data.write(to: temporary, options: .withoutOverwriting)
            return WindowsFiles.replace(temporary, with: url)
        } catch { return false }
    }
}

extension CompletionDismissalStore {
    public init(fileURL: URL) { self.init(fileURL: fileURL, files: WindowsRecoveringHistoryFiles(kind: .dismissals), preservesDamagedFile: true) }
    public static var applicationDefault: Self {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexPacerIsland", isDirectory: true)
        return Self(fileURL: directory.appendingPathComponent("completion-dismissals-v1.json"))
    }
}

#endif
