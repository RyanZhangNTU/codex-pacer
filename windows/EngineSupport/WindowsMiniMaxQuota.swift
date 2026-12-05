import Foundation
import FoundationNetworking
import PacerCore

struct WindowsMiniMaxQuota: Sendable {
    static let liveRead: @Sendable (URL) async throws -> MiniMaxQuota.Reading = { try await Self().read(home: $0) }
    var now: @Sendable () -> Date = { Date() }
    var send: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse) = { request in
        let reader = WindowsURLSessionRead(.init(idleTimeout: 5, totalTimeout: 5, maximumBytes: 128 << 10,
                                                readsBody: { $0 == 200 }))
        return try await reader.run(request)
    }

    private func credential(home: URL) throws -> MiniMaxQuota.Credential {
        let storage = WindowsProgressPluginStorage(profile: home, requiresOwnedRoot: true)
        let authHome = home.appendingPathComponent("auth")
        var selected: MiniMaxQuota.Credential?
        for region in MiniMaxQuota.Region.allCases {
            let folder = authHome.appendingPathComponent("prod/" + region.rawValue + "/mcode-public")
            let state = folder.appendingPathComponent("auth-state.json")
            try storage.validate(state)
            guard storage.exists(state) else { continue }
            let bytes = try storage.readCurrentUserFile(state, maximumBytes: 32 << 10)
            if try MiniMaxQuota.signedOut(bytes) { continue }
            guard selected == nil else { throw URLError(.userAuthenticationRequired) }
            let record = try storage.readCurrentUserFile(folder.appendingPathComponent("auth.json"), maximumBytes: 64 << 10)
            // MiniMax binds the record key to the native spelling of the auth directory.
            let authPath = WindowsCodexExecutableDiscovery.path(authHome)
            selected = try MiniMaxQuota.credential(state: bytes, record: record, region: region, authPath: authPath, now: now())
        }
        guard let selected else { throw URLError(.userAuthenticationRequired) }
        return selected
    }

    func read(home: URL) async throws -> MiniMaxQuota.Reading {
        guard let auth = try? credential(home: home) else { throw URLError(.userAuthenticationRequired) }
        func checkLogin() throws {
            guard (try? credential(home: home)) == auth else { throw URLError(.userAuthenticationRequired) }
        }
        let snapshot: QuotaSnapshot?
        do {
            snapshot = try await MiniMaxQuota.fetch(now: now) { route in
                try checkLogin()
                let signed = try MiniMaxQuota.makeRequest(route, auth: auth, at: now())
                var request = URLRequest(url: signed.url)
                request.httpMethod = signed.method
                request.httpBody = signed.body
                request.allHTTPHeaderFields = signed.headers
                let (bytes, response) = try await send(request)
                if [401, 403].contains(response.statusCode) { throw URLError(.userAuthenticationRequired) }
                guard response.statusCode == 200 else { throw URLError(.badServerResponse) }
                return bytes
            }
        } catch let error as URLError where error.code == .userAuthenticationRequired { throw error }
        catch { snapshot = nil }
        try Task.checkCancellation()
        try checkLogin()
        return .init(scope: auth.scope, snapshot: snapshot)
    }
}
