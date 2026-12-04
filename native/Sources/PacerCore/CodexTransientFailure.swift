import Foundation

extension CodexClientError {
    // reqwest and hyper use these phrases when an HTTP request cannot complete.
    private static let networkFailurePhrases = [
        "error sending request for url",
        "error trying to connect",
        "dns error",
        "failed to lookup address",
        "connection refused",
        "connection reset",
        "connection closed before message completed",
        "operation timed out",
        "tcp connect error"
    ]

    /// Codex returned JSON-RPC -32603 because its own HTTP request could not complete.
    public var isNetworkFailure: Bool {
        guard case let .server(_, code, message) = self, code == -32603 else { return false }
        let reason = message.lowercased()
        guard Self.networkFailurePhrases.contains(where: { reason.contains($0) }) else { return false }

        // Check the cause outside the URL. A port or path component can look like an HTTP status.
        let detail = reason.replacingOccurrences(of: #"https?://[^\s)]+"#, with: "", options: .regularExpression)
        let persistentCause = #"\b(401|403|unauthorized|forbidden)\b|certificate|\bunknown[ _]?(issuer|ca)\b|tls (validation|verification)"#
        return detail.range(of: persistentCause, options: .regularExpression) == nil
    }

    /// Pacer's wait expired, the app-server went away, or Codex reported a network failure.
    /// These failures say nothing about the account or Pacer's setup.
    public var isTransient: Bool {
        switch self {
        case .timeout, .disconnected, .processExited: return true
        default: return isNetworkFailure
        }
    }
}
