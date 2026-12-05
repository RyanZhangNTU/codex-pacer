import Foundation
import PacerCore

public enum MacNativeAccountHTTP {
    public static let transport: ClaudeWebQuotaClient.Transport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForResource = ProviderQuotaRefreshPolicy.replyTimeout
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        return { request in
            guard request.url?.scheme == "https" else { throw URLError(.unsupportedURL) }
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, response)
        }
    }()

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }
}

public struct MacAccountCookie: Codable, Equatable, Sendable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let expires: Date?
    public let secure: Bool
    public let httpOnly: Bool
    public let sameSite: String?

    public init(_ cookie: HTTPCookie) {
        name = cookie.name
        value = cookie.value
        domain = cookie.domain.lowercased()
        path = cookie.path
        expires = cookie.expiresDate
        secure = cookie.isSecure
        httpOnly = cookie.isHTTPOnly
        sameSite = cookie.sameSitePolicy?.rawValue
    }

    public var httpCookie: HTTPCookie? {
        var fields: [HTTPCookiePropertyKey: Any] = [.name: name, .value: value, .domain: domain, .path: path]
        if let expires { fields[.expires] = expires }
        if secure { fields[.secure] = "TRUE" }
        if httpOnly { fields[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { fields[.sameSitePolicy] = sameSite }
        return HTTPCookie(properties: fields)
    }

    public struct Key: Hashable {
        let name, domain, path: String
    }

    public var key: Key { Key(name: name, domain: domain, path: path) }

    public func belongs(to origin: URL) -> Bool {
        guard let host = origin.host?.lowercased() else { return false }
        guard domain.hasPrefix(".") else { return host == domain }
        let suffix = domain.dropFirst()
        return suffix.contains(".") && (host == suffix || host.hasSuffix(domain))
    }

    func matches(_ url: URL, at now: Date) -> Bool {
        guard belongs(to: url), expires.map({ $0 > now }) ?? true, !secure || url.scheme == "https",
              !name.contains("="), !(name + value).unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0 == ";"
              }) else { return false }
        let requestPath = url.path.isEmpty ? "/" : url.path
        return requestPath == path || requestPath.hasPrefix(path.hasSuffix("/") ? path : path + "/")
    }
}

@MainActor
final class MacAccountCookieJar {
    private(set) var credential: MacAccountCredential
    private let origin: URL

    init(_ credential: MacAccountCredential, origin: URL) {
        self.credential = credential
        self.origin = origin
    }

    func attach(to request: URLRequest, at now: Date) -> URLRequest {
        guard let url = request.url, url.host == origin.host, url.scheme == origin.scheme, url.port == origin.port else { return request }
        let cookies = credential.cookies.filter { $0.matches(url, at: now) }
            .sorted { $0.path.utf8.count > $1.path.utf8.count }
        guard !cookies.isEmpty else { return request }
        var request = request
        request.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        return request
    }

    func receive(_ response: HTTPURLResponse, for request: URLRequest, at now: Date) -> Bool {
        // Login redirects and rejections can replace or expire the browser's session cookies.
        guard response.statusCode == 200,
              response.mimeType?.lowercased().contains("application/json") == true,
              response.value(forHTTPHeaderField: "x-amzn-waf-action") == nil,
              response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() != "challenge",
              let url = request.url, url.host == origin.host, url.scheme == origin.scheme, url.port == origin.port,
              let header = response.value(forHTTPHeaderField: "Set-Cookie") else { return false }
        let rotations = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
            .map(MacAccountCookie.init).filter { $0.belongs(to: origin) }
        guard !rotations.isEmpty else { return false }
        for cookie in rotations {
            if let index = credential.cookies.firstIndex(where: { $0.key == cookie.key }) {
                if cookie.expires.map({ $0 <= now }) == true { credential.cookies.remove(at: index) }
                else { credential.cookies[index] = cookie }
            } else if cookie.expires.map({ $0 > now }) ?? true {
                credential.cookies.append(cookie)
            }
        }
        credential.rotated = true
        return true
    }
}

/// One bounded response, with redirects and credential challenges disabled.
enum MacBoundedHTTP {
    static func read(_ request: URLRequest, configuration: URLSessionConfiguration, maximumBytes: Int, serverTrust: Bool = false) async throws -> (Int, Data) {
        let (responses, completion) = AsyncThrowingStream<(Int, Data), Error>.makeStream()
        let delegate = Delegate(maximumBytes: maximumBytes, serverTrust: serverTrust, completion: completion)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        try Task.checkCancellation()
        task.resume()
        var iterator = responses.makeAsyncIterator()
        guard let response = try await iterator.next() else { throw CancellationError() }
        return response
    }

    // One request per session. Its serial delegate queue owns the buffer and
    // delivers just one bounded result to the waiting task.
    private final class Delegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let serverTrust: Bool
        let maximumBytes: Int
        let completion: AsyncThrowingStream<(Int, Data), Error>.Continuation
        private var data = Data()
        private var result: Result<(Int, Data), Error>?
        init(maximumBytes: Int, serverTrust: Bool, completion: AsyncThrowingStream<(Int, Data), Error>.Continuation) {
            self.serverTrust = serverTrust
            self.maximumBytes = maximumBytes
            self.completion = completion
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            if let http = response as? HTTPURLResponse {
                if http.statusCode != 200 {
                    result = .success((http.statusCode, Data()))
                } else if http.expectedContentLength > maximumBytes ||
                    (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() != "identity" {
                    result = .failure(URLError(.dataLengthExceedsMaximum))
                }
            } else { result = .failure(URLError(.badServerResponse)) }
            completionHandler(result == nil ? .allow : .cancel)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
            guard result == nil else { return }
            guard chunk.count <= maximumBytes - data.count else {
                result = .failure(URLError(.dataLengthExceedsMaximum))
                dataTask.cancel()
                return
            }
            data.append(chunk)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            switch result ?? error.map({ .failure($0) }) ?? .success((200, data)) {
            case .success(let response): completion.yield(response); completion.finish()
            case .failure(let error): completion.finish(throwing: error)
            }
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let tls = serverTrust && challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(tls ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }
    }
}
