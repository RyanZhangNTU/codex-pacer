import CWindowsSupport
import Foundation
import PacerCore

struct WindowsKimiQuota: Sendable {
    static let publisher = "NOVASCENT PRIVATE LIMITED"
    static let liveRead: @Sendable (URL) async throws -> Data = { try await WindowsKimiQuota().read(home: $0) }

    struct ProcessImage: Sendable {
        let path: URL
        let started: UInt64
    }
    private struct Instance: Decodable {
        let product: String, host: String, port: UInt16, pid: UInt32
    }

    var process: @Sendable (UInt32) -> ProcessImage? = { pid in
        var identity = pacer_process_identity(), image = [UInt16](repeating: 0, count: 32768)
        guard pacer_process_image(pid, 0, &identity, &image, image.count) != 0 else { return nil }
        return .init(path: URL(fileURLWithPath: String(decoding: image.prefix { $0 != 0 }, as: UTF16.self)), started: identity.started)
    }
    var trusted: @Sendable (URL) -> Bool = { WindowsKimiCode.isInstalledImage($0) && SignatureCache.shared.accepts($0) }
    var ownsListener: @Sendable (UInt32, UInt16) -> Bool = { pacer_loopback_listener($0, $1) != 0 }
    var alive: @Sendable (UInt32, UInt64) -> Bool = { pacer_process_alive($0, $1) != 0 }
    var get: @Sendable (UInt16, String) async throws -> (Int, Data) = { port, token in
        try await WindowsLoopbackHTTP.request(port: port, path: KimiQuota.path,
            headers: ["Authorization": "Bearer " + token], maximumBytes: 64 << 10)
    }

    func read(home: URL) async throws -> Data {
        let storage = WindowsLocalProfileStorage(), files = WindowsFileSystem()
        let directory = home.appendingPathComponent("server/instances", isDirectory: true)
        for folder in [home, directory.deletingLastPathComponent(), directory] {
            guard (try? storage.validate(folder, checksOwner: true, allowsAdministrators: false)) != nil,
                  storage.isDirectory(folder) else { throw URLError(.cannotConnectToHost) }
        }
        guard let names = try? files.namesIncludingHidden(in: directory, limit: 513), names.count <= 512 else {
            throw URLError(.cannotConnectToHost)
        }
        var candidate: (Instance, UInt64)?
        for name in names where name.lowercased().hasSuffix(".json") {
            let file = directory.appendingPathComponent(name, isDirectory: false)
            guard (try? storage.validate(file)) != nil,
                  let bytes = try? files.readRegularFile(file, maximumBytes: 4096, currentUserOnly: true),
                  let item = try? JSONDecoder().decode(Instance.self, from: bytes), item.product == "kimi-code-desktop",
                  item.host == "127.0.0.1", item.port > 0, item.pid > 1,
                  let image = process(item.pid), trusted(image.path), ownsListener(item.pid, item.port), alive(item.pid, image.started)
            else { continue }
            guard candidate == nil else { throw URLError(.cannotConnectToHost) }
            candidate = (item, image.started)
        }
        guard let (instance, started) = candidate else { throw URLError(.cannotConnectToHost) }
        let file = home.appendingPathComponent("server.token")
        guard (try? storage.validate(file)) != nil,
              let bytes = try? files.readRegularFile(file, maximumBytes: 256, currentUserOnly: true),
              let token = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              token.utf8.count == 43, token.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) ||
                  (48...57).contains($0) || $0 == 45 || $0 == 95 }) else { throw URLError(.userAuthenticationRequired) }
        guard ownsListener(instance.pid, instance.port), alive(instance.pid, started) else { throw URLError(.cannotConnectToHost) }
        let (status, body) = try await get(instance.port, token)
        guard status == 200 else { throw URLError(status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse) }
        return body
    }

    static func applicationInstalled() -> Bool {
        WindowsKimiCode.registeredApplications().contains { SignatureCache.shared.accepts($0) }
    }

    final class SignatureCache: @unchecked Sendable {
        static let shared = SignatureCache()
        private let lock = NSLock()
        private var verdicts: [String: (metadata: PlatformFileMetadata, valid: Bool)] = [:]
        private let verify: @Sendable (URL) -> Bool

        init(verify: @escaping @Sendable (URL) -> Bool = {
            pacer_signed_by(WindowsFiles.wide($0), Array(WindowsKimiQuota.publisher.utf16) + [0]) != 0
        }) { self.verify = verify }

        func accepts(_ url: URL) -> Bool {
            let path = WindowsCodexExecutableDiscovery.path(url.standardizedFileURL).lowercased()
            lock.lock(); defer { lock.unlock() }
            let files = WindowsFileSystem()
            guard let stamp = files.metadata(url, followingSymbolicLinks: false), stamp.isRegularFile else { return false }
            if let verdict = verdicts[path], verdict.metadata == stamp { return verdict.valid }
            let valid = verify(url)
            guard files.metadata(url, followingSymbolicLinks: false) == stamp else { return false }
            if verdicts.count >= 8, verdicts[path] == nil { verdicts.removeAll() }
            verdicts[path] = (stamp, valid)
            return valid
        }
    }
}
