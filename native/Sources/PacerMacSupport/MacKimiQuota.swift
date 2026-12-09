import Darwin
import Foundation
import PacerCore

package enum MacKimiQuota {
    private struct Instance: Decodable {
        let product: String?
        let host: String
        let port: UInt16
        let pid: Int32
    }

    /// Desktop embeds KAP in its signed main process. File discovery alone
    /// cannot establish which process currently owns a stale instance's port.
    package static func read(home: URL) async throws -> Data {
        let storage = MacClaudeHookStorage(), files = MacFileSystem()
        let directory = home.appendingPathComponent("server/instances")
        for url in [home, directory.deletingLastPathComponent(), directory] { try storage.validate(url) }
        let trusted = #"anchor apple generic and identifier "com.kimi.code.desktop" and certificate leaf[subject.OU] = "2J9472RW75""#
        var candidate: Instance?
        for url in try files.entries(in: directory, maximum: 512) where url.pathExtension == "json" {
            guard (try? storage.validate(url)) != nil, let bytes = try? files.readRegularFile(url, maximumBytes: 4096),
                  let item = try? JSONDecoder().decode(Instance.self, from: bytes), item.product == "kimi-code-desktop",
                  item.host == "127.0.0.1", item.port > 0, item.pid > 1 else { continue }
            var proc = proc_bsdinfo()
            let size = Int32(MemoryLayout.size(ofValue: proc))
            guard proc_pidinfo(item.pid, PROC_PIDTBSDINFO, 0, &proc, size) == size, proc.pbi_uid == geteuid(),
                  MacAntigravityLocalHost.trustedServer(item.pid, requirement: trusted),
                  MacAntigravityLocalHost.ownsListener(item.pid, port: item.port) else { continue }
            guard candidate == nil else { throw URLError(.cannotConnectToHost) }
            candidate = item
        }
        guard let candidate, let url = URL(string: "http://127.0.0.1:\(candidate.port)" + KimiQuota.path) else { throw URLError(.cannotConnectToHost) }
        let tokenFile = home.appendingPathComponent("server.token")
        let fd = open(tokenFile.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw URLError(.userAuthenticationRequired) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0, info.st_uid == geteuid(),
              let data = try handle.read(upToCount: 257), data.count <= 256,
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              token.utf8.count == 43, token.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (status, body) = try await MacAntigravityLocalHost.read(request, configuration: MacAntigravityLocalHost.localConfiguration(), maximumBytes: 64 << 10)
        guard status == 200 else { throw URLError(status == 401 || status == 403 ? .userAuthenticationRequired : .badServerResponse) }
        return body
    }
}
