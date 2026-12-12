import Darwin
import Foundation
import PacerCore

public struct MacFileSystem: CodexHookInspectionFiles {
    public init() {}
    public func resolvedDirectory(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    public func metadata(_ url: URL, followingSymbolicLinks: Bool) -> PlatformFileMetadata? {
        var info = stat()
        guard url.isFileURL else { return nil }
        let result = followingSymbolicLinks ? stat(url.path, &info) : lstat(url.path, &info)
        guard result == 0, info.st_size >= 0 else { return nil }
        return Self.metadata(info, identity: "\(info.st_dev):\(info.st_ino)")
    }

    /// Match LocalActivityReader's attributesOfItem signature exactly: the
    /// directory entry's inode alone (no device prefix) and its byte count.
    package static let codexMetadata: @Sendable (URL) -> PlatformFileMetadata? = { url in
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_size >= 0 else { return nil }
        return metadata(info, identity: String(info.st_ino))
    }

    private static func metadata(_ info: stat, identity: String) -> PlatformFileMetadata {
        PlatformFileMetadata(identity: identity, size: UInt64(info.st_size),
            modified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9),
            created: Date(timeIntervalSince1970: Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9),
            isRegularFile: (info.st_mode & S_IFMT) == S_IFREG, isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            changeTicks: Int64(info.st_ctimespec.tv_sec) * 10_000_000 + Int64(info.st_ctimespec.tv_nsec) / 100)
    }
    public func entries(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
    }
    public func entries(in directory: URL, maximum: Int) throws -> [URL] {
        var failed = false
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil,
            options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles], errorHandler: { _, _ in failed = true; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var entries: [URL] = []
        for case let file as URL in enumerator {
            guard entries.count < maximum else { throw CocoaError(.fileReadTooLarge) }
            entries.append(file)
        }
        guard !failed else { throw CocoaError(.fileReadUnknown) }
        return entries
    }
    public func read(_ url: URL, offset: UInt64, maximumBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: maximumBytes) ?? Data()
        Energy.live?.hit(.fileRead, nil, .init(bytes: data.count))
        return data
    }
    public func readRegularFile(_ url: URL, maximumBytes: Int) throws -> Data {
        let descriptor = try Self.openForInspection(url)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG, before.st_size >= 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        guard before.st_size <= maximumBytes, before.st_size < Int.max else { throw CocoaError(.fileReadTooLarge) }
        let data = try handle.read(upToCount: Int(before.st_size) + 1) ?? Data()
        Energy.live?.hit(.fileRead, nil, .init(bytes: data.count))
        var after = stat()
        guard fstat(descriptor, &after) == 0, data.count == before.st_size, before.st_size == after.st_size,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec, before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec, before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw CocoaError(.fileReadUnknown)
        }
        return data
    }

    public func namesIncludingHidden(in directory: URL, limit: Int) throws -> Set<String> {
        let descriptor = try Self.openForInspection(directory, flags: O_DIRECTORY)
        guard let stream = fdopendir(descriptor) else {
            let failure = Self.inspectionError(errno)
            close(descriptor)
            throw failure
        }
        defer { closedir(stream) }
        var names = Set<String>()
        while names.count < limit {
            errno = 0
            guard let entry = readdir(stream) else {
                if errno != 0 { throw Self.inspectionError(errno) }
                break
            }
            let length = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: &entry.pointee.d_name) { String(bytes: $0.prefix(length), encoding: .utf8) }
            guard let name else { throw CocoaError(.fileReadUnknown) }
            if name != "." && name != ".." { names.insert(name) }
        }
        return names
    }

    private static func openForInspection(_ url: URL, flags: Int32 = 0) throws -> Int32 {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | flags)
        guard descriptor >= 0 else { throw inspectionError(errno) }
        return descriptor
    }

    private static func inspectionError(_ code: Int32) -> Error {
        if code == ENOENT { return CocoaError(.fileReadNoSuchFile) }
        return POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
    }
    public func replace(_ url: URL, with data: Data) -> Bool {
        let directory = url.deletingLastPathComponent()
        let temporary = directory.appendingPathComponent("." + url.lastPathComponent + "-" + UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                attributes: [.posixPermissions: 0o600]) else { return false }
            defer { try? FileManager.default.removeItem(at: temporary) }
            let handle = try FileHandle(forWritingTo: temporary)
            do { try handle.write(contentsOf: data); try handle.close() }
            catch { try? handle.close(); return false }
            return temporary.path.withCString { source in
                url.path.withCString { destination in rename(source, destination) == 0 }
            }
        } catch { return false }
    }
}

extension CompletionDismissalStore {
    public init(fileURL: URL) { self.init(fileURL: fileURL, files: MacFileSystem()) }
    public static var applicationDefault: Self {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CodexPacerIsland", isDirectory: true)
        return Self(fileURL: directory.appendingPathComponent("completion-dismissals-v1.json"))
    }
}
