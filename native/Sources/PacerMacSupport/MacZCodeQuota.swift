import Foundation
import PacerCore

package enum MacZCodeQuota {
    package static func read(home: URL) async throws -> ZCodeQuota.Reading {
        var profile = home
        if home.standardizedFileURL == ZCodeHarness.definition.defaultHome().standardizedFileURL,
           let base = ProcessInfo.processInfo.environment["ZCODE_DATA_BASE_DIR"], base.hasPrefix("/") {
            profile = URL(fileURLWithPath: base, isDirectory: true).appendingPathComponent(".zcode", isDirectory: true)
        }
        let storage = MacProgressPluginStorage(profile: profile)
        let file = profile.appendingPathComponent("v2/provider_config.json")
        func credential() throws -> ZCodeQuota.Credential {
            guard let data = try? storage.read(file), let value = try? ZCodeQuota.credential(in: data) else { throw URLError(.userAuthenticationRequired) }
            return value
        }
        let auth = try credential()
        var request = URLRequest(url: auth.endpoint)
        request.setValue(auth.key, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let result = try? await MacNativeAccountHTTP.transport(request)
        try Task.checkCancellation()
        guard try credential() == auth, result?.1.statusCode != 401, result?.1.statusCode != 403 else {
            throw URLError(.userAuthenticationRequired)
        }
        let body = result.flatMap { data, response in response.statusCode == 200 && data.count <= 64 << 10 ? data : nil }
        return .init(scope: auth.scope, body: body)
    }
}
