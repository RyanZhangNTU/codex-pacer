import Foundation
import PacerCore

package enum MacMiniMaxQuota {
    private static func credential(home: URL) throws -> MiniMaxQuota.Credential {
        let storage = MacProgressPluginStorage(profile: home)
        let authHome = home.appendingPathComponent("auth")
        var credentials: [MiniMaxQuota.Credential] = []
        for region in MiniMaxQuota.Region.allCases {
            let folder = authHome.appendingPathComponent("prod/" + region.rawValue + "/mcode-public")
            let state = folder.appendingPathComponent("auth-state.json")
            try storage.validate(state)
            guard storage.exists(state) else { continue }
            let stateData = try storage.read(state, maximumBytes: 32768, privateFile: true)
            if try MiniMaxQuota.signedOut(stateData) { continue }
            let record = try storage.read(folder.appendingPathComponent("auth.json"), maximumBytes: 65536, privateFile: true)
            credentials.append(try MiniMaxQuota.credential(state: stateData, record: record, region: region, authHome: authHome, now: Date()))
        }
        guard credentials.count == 1 else { throw URLError(.userAuthenticationRequired) }
        return credentials[0]
    }

    package static func read(home: URL) async throws -> MiniMaxQuota.Reading {
        guard let auth = try? credential(home: home) else { throw URLError(.userAuthenticationRequired) }
        var snapshot: QuotaSnapshot?
        do {
            snapshot = try await MiniMaxQuota.fetch(now: { Date() }) { route in
                // Each step uses the original login. A changed account never inherits its result.
                guard (try? credential(home: home)) == auth else { throw URLError(.userAuthenticationRequired) }
                let signed = try MiniMaxQuota.makeRequest(route, auth: auth, at: Date())
                var request = URLRequest(url: signed.url)
                request.httpMethod = signed.method
                request.httpBody = signed.body
                request.allHTTPHeaderFields = signed.headers
                let configuration = URLSessionConfiguration.ephemeral
                configuration.urlCache = nil; configuration.httpCookieStorage = nil; configuration.urlCredentialStorage = nil
                configuration.httpShouldSetCookies = false; configuration.timeoutIntervalForResource = 5
                let (status, bytes) = try await MacBoundedHTTP.read(request, configuration: configuration,
                                                                    maximumBytes: 128 << 10, serverTrust: true)
                if status == 401 || status == 403 { throw URLError(.userAuthenticationRequired) }
                guard status == 200 else { throw URLError(.badServerResponse) }
                return bytes
            }
        } catch let error as URLError where error.code == .userAuthenticationRequired { throw error }
        catch { snapshot = nil }
        try Task.checkCancellation()
        guard (try? credential(home: home)) == auth else { throw URLError(.userAuthenticationRequired) }
        return .init(scope: auth.scope, snapshot: snapshot)
    }
}
