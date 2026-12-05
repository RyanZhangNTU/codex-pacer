import Foundation
import WinSDK

enum WindowsLoopbackHTTP {
    static func request(port: UInt16, path: String, headers: [String: String], body: Data? = nil,
                        maximumBytes: Int) async throws -> (Int, Data) {
        let deadline = GetTickCount64() + 2000
        guard let stream = WindowsHTTPStream() else { throw URLError(.cannotConnectToHost) }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let started = WindowsThread.start(name: "Pacer local service") {
                    defer { stream.close() }
                    do {
                        let response = try Self.read(port: port, path: path, headers: headers, body: body, maximumBytes: maximumBytes,
                                                     stream: stream, deadline: deadline)
                        guard GetTickCount64() < deadline else { throw WindowsHTTPStream.Failure.timedOut }
                        continuation.resume(returning: response)
                    } catch {
                        if GetTickCount64() >= deadline || (error as? WindowsHTTPStream.Failure) == .timedOut {
                            continuation.resume(throwing: URLError(.timedOut))
                        } else {
                            continuation.resume(throwing: error)
                        }
                    }
                }
                if !started { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
            }
        } onCancel: { stream.cancel() }
    }

    private static func read(port: UInt16, path: String, headers: [String: String], body: Data?, maximumBytes: Int,
                             stream: WindowsHTTPStream, deadline: UInt64) throws -> (Int, Data) {
        var fields = headers
        fields["Accept-Encoding"] = "identity"
        let status = try stream.openLocal(port: port, path: path, headers: fields, body: body, deadline: deadline)
        guard status == 200 else { return (status, Data()) }
        guard let headers = stream.headers() else { throw URLError(.badServerResponse) }
        for (name, value) in headers {
            if name.lowercased() == "content-length", UInt64(value).map({ $0 <= maximumBytes }) != true {
                throw URLError(.dataLengthExceedsMaximum)
            }
            if name.lowercased() == "content-encoding", value.lowercased() != "identity" { throw URLError(.dataLengthExceedsMaximum) }
        }
        var data = Data(), buffer = [UInt8](repeating: 0, count: 16384)
        while true {
            let now = GetTickCount64()
            guard now < deadline else { throw WindowsHTTPStream.Failure.timedOut }
            let count = try stream.read(into: &buffer, timeout: TimeInterval(deadline - now) / 1000).get()
            if count == 0 { return (status, data) }
            guard count <= maximumBytes - data.count else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}
