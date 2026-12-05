import Foundation
import FoundationNetworking
import PacerCore

struct WindowsZCodeQuota: Sendable {
    static let liveRead: @Sendable (URL) async throws -> ZCodeQuota.Reading = { try await Self().read(home: $0) }
    var userHome = FileManager.default.homeDirectoryForCurrentUser
    var environment = ProcessInfo.processInfo.environment
    var get: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = { request in
        let client = WindowsHTTPClient(.init(idleTimeout: 10, totalTimeout: 20, maximumBytes: 64 << 10,
            readsBody: { $0 == 200 }, proxy: { host in
                let route = WindowsHTTPProxy.forHTTPS(host: host)
                if case .success(.urlSession) = route { return .failure(.failed) }
                return route
            }))
        return try await client.data(for: request)
    }

    func read(home: URL) async throws -> ZCodeQuota.Reading {
        var profile = home.standardizedFileURL
        let defaultHome = ZCodeHarness.definition.defaultHome(userHome: userHome).standardizedFileURL
        if profile.path.caseInsensitiveCompare(defaultHome.path) == .orderedSame,
           let base = WindowsEnvironment.value("ZCODE_DATA_BASE_DIR", in: environment), !base.isEmpty {
            guard WindowsURLHandler.localDrivePath(base) else { throw URLError(.userAuthenticationRequired) }
            profile = ZCodeHarness.definition.defaultHome(userHome: URL(fileURLWithPath: base, isDirectory: true))
        }
        let storage = WindowsProgressPluginStorage(profile: profile, requiresOwnedRoot: true)
        let file = profile.appendingPathComponent("v2/provider_config.json")
        func credential() throws -> ZCodeQuota.Credential {
            do {
                let bytes = try storage.readCurrentUserFile(file, maximumBytes: 2 << 20)
                return try ZCodeQuota.credential(in: bytes)
            } catch { throw URLError(.userAuthenticationRequired) }
        }
        let auth = try credential()
        var request = URLRequest(url: auth.endpoint)
        request.setValue(auth.key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try? await get(request)
        try Task.checkCancellation()
        guard try credential() == auth, result?.1.statusCode != 401, result?.1.statusCode != 403 else {
            throw URLError(.userAuthenticationRequired)
        }
        let body = result.flatMap { data, response in response.statusCode == 200 && data.count <= 64 << 10 ? data : nil }
        return .init(scope: auth.scope, body: body)
    }
}
