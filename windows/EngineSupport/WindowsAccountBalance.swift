#if os(Windows)
import Foundation
import PacerCore

/// Used by the in-process WPF bridge. The same bounded WinHTTP transport serves Claude reads.
public enum WindowsAccountBalance {
    public static func read(token: String, alertBound: String?, alertBoundUSD: String? = nil) async throws -> NativeAccountRead.Step {
        let timeout = ProviderQuotaRefreshPolicy.replyTimeout
        let client = WindowsHTTPClient(.init(idleTimeout: timeout, totalTimeout: timeout, maximumBytes: 262144,
                                             readsBody: { $0 == 200 || $0 == 403 }))
        defer { client.invalidate() }
        let reader = NativeAccountRead(deepSeekToken: token, alertBound: alertBound, alertBoundUSD: alertBoundUSD)
        return try await reader.read { try await client.data(for: $0) }
    }
}
#endif
