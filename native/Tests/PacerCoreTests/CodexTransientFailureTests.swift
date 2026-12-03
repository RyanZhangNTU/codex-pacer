import XCTest
@testable import PacerCore

final class CodexTransientFailureTests: XCTestCase {
    private let method = "account/rateLimits/read"
    private let reportedMessage = "failed to fetch codex rate limits: error sending request for url (https://chatgpt.com/backend-api/wham/usage)"

    func testReportedRateLimitFailureRequiresInternalErrorCode() {
        let reported = CodexClientError.server(method: method, code: -32603, message: reportedMessage)
        XCTAssertTrue(reported.isNetworkFailure)
        XCTAssertTrue(reported.isTransient)

        for code: Int? in [-32600, nil] {
            let error = CodexClientError.server(method: method, code: code, message: reportedMessage)
            XCTAssertFalse(error.isNetworkFailure)
            XCTAssertFalse(error.isTransient)
        }
    }

    func testTransportPhrasesInServerMessages() {
        for message in ["error trying to connect", "DNS error", "failed to lookup address information",
                        "Connection refused", "connection reset by peer", "connection closed before message completed",
                        "TLS handshake: operation timed out", "tcp connect error",
                        "error sending request for url (https://example.invalid:401/usage)"] {
            let error = CodexClientError.server(method: "initialize", code: -32603, message: message)
            XCTAssertTrue(error.isNetworkFailure, message)
            XCTAssertTrue(error.isTransient, message)
        }
    }

    func testUnrelatedAndPersistentServerErrorsAreNotTransient() {
        for message in ["-32603", "connection", "timeout", "failed to read config", "unauthorized", "401", "403",
                        reportedMessage + ": unauthorized", reportedMessage + ": HTTP 401", reportedMessage + ": HTTP 403",
                        "error trying to connect: invalid peer certificate: UnknownIssuer",
                        "tcp connect error: TLS validation failed"] {
            let error = CodexClientError.server(method: method, code: -32603, message: message)
            XCTAssertFalse(error.isNetworkFailure, message)
            XCTAssertFalse(error.isTransient, message)
        }
    }

    func testLocalTimeoutAndAppServerLossAreTransient() {
        let errors: [CodexClientError] = [.timeout(method: method, seconds: 8), .disconnected,
                                         .processExited(status: 1, detail: "")]
        for error in errors {
            XCTAssertFalse(error.isNetworkFailure, String(describing: error))
            XCTAssertTrue(error.isTransient, String(describing: error))
        }
    }

    func testAccountAndResponseErrorsAreNotTransient() {
        for error in [CodexClientError.notLoggedIn, .accountMismatch, .invalidResponse] {
            XCTAssertFalse(error.isNetworkFailure, String(describing: error))
            XCTAssertFalse(error.isTransient, String(describing: error))
        }
    }
}
