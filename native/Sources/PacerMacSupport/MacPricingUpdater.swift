import CryptoKit
import Foundation
import PacerCore

/// Keeps the API price table current between releases. It installs the saved
/// published table at launch when that is still newer than this build's own,
/// then checks the published one a minute after launch and once a day.
package final class MacPricingUpdater: @unchecked Sendable {
    package typealias Fetch = @Sendable (URL) async throws -> Data
    package enum Outcome: Equatable { case updated(String), current, failed }

    private let root: URL
    private let directory: URL
    private let key: Curve25519.Signing.PublicKey?
    private let urls: [URL]
    private let fetch: Fetch
    private let install: @Sendable (HistoryPricing) -> Void
    private let lock = NSLock()
    private var installed: HistoryPricing?
    private var task: Task<Void, Never>?

    /// - Parameters:
    ///   - publicKey: the update feeds' Ed25519 key, base64; without one nothing is installed.
    ///   - install: production installs into `HistoryPricing.use`.
    package init(root: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("CodexPacerIsland", isDirectory: true),
                 publicKey: String? = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
                 urls: [URL] = HistoryPricingFeed.urls,
                 fetch: @escaping Fetch = MacPricingUpdater.download,
                 install: @escaping @Sendable (HistoryPricing) -> Void = { HistoryPricing.use($0) }) {
        self.root = root
        directory = root.appendingPathComponent("Pricing", isDirectory: true)
        key = publicKey.flatMap { Data(base64Encoded: $0) }.flatMap { try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }
        self.urls = urls
        self.fetch = fetch
        self.install = install
        loadSaved()
    }

    deinit { task?.cancel() }

    private var files: MacProgressPluginStorage { MacProgressPluginStorage(profile: root) }
    private var file: URL { directory.appendingPathComponent(HistoryPricingFeed.fileName) }

    private func verify(_ signature: Data, _ message: Data) -> Bool {
        key?.isValidSignature(signature, for: message) ?? false
    }

    /// A newer app ships a newer table, so an older saved one is removed.
    private func loadSaved() {
        guard files.exists(file), let bundled = try? HistoryPricing.bundled() else { return }
        do {
            let table = try HistoryPricingFeed.accept(try files.read(file), bundled: bundled, current: bundled, verify: verify)
            lock.withLock { installed = table }
            install(table)
        } catch {
            try? files.remove(file)
        }
    }

    /// Fetches the published table and installs it when it is newer. A host
    /// that fails or serves a bad copy hands over to the next one.
    @discardableResult package func check() async -> Outcome {
        guard key != nil, let bundled = try? HistoryPricing.bundled() else { return .failed }
        for url in urls {
            guard let data = try? await fetch(url) else { continue }
            do {
                let current = lock.withLock { installed } ?? bundled
                let table = try HistoryPricingFeed.accept(data, bundled: bundled, current: current, verify: verify)
                lock.withLock { installed = table }
                install(table)
                // Without the saved copy the next launch starts from the bundled table and checks again.
                if !files.exists(directory) { try? files.createDirectory(directory, permissions: 0o700) }
                try? files.replace(file, with: data, permissions: 0o600)
                return .updated(table.revision)
            } catch HistoryPricingFeed.Rejection.stale {
                return .current
            } catch {
                continue
            }
        }
        return .failed
    }

    /// Checks while `allowed` says so, which follows the automatic update
    /// check setting. A failed check retries after an hour.
    package func start(allowed: @escaping @Sendable () async -> Bool) {
        lock.withLock {
            guard task == nil else { return }
            // The continuous clock counts time asleep, so a day means a day.
            task = Task.detached(priority: .utility) { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                while !Task.isCancelled {
                    var failed = false
                    if await allowed() {
                        guard let self else { return }
                        failed = await self.check() == .failed
                    }
                    try? await Task.sleep(for: .seconds(failed ? 3_600 : 86_400))
                }
            }
        }
    }

    /// HTTPS only, no cookies or cache, redirects only within the same host,
    /// 20 seconds, and no more bytes than a signed table can have.
    package static let download: Fetch = { url in
        guard url.scheme == "https", let host = url.host else { throw URLError(.unsupportedURL) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url, delegate: SameHostRedirects(host: host))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.expectedContentLength <= Int64(HistoryPricingFeed.maximumBytes) else { throw URLError(.badServerResponse) }
        var data = Data()
        for try await byte in bytes {
            data.append(byte)
            guard data.count <= HistoryPricingFeed.maximumBytes else { throw URLError(.dataLengthExceedsMaximum) }
        }
        return data
    }

    /// GitHub redirects a renamed repository within its own host.
    package static func followsRedirect(from host: String, to url: URL?) -> Bool {
        url?.scheme == "https" && url?.host?.lowercased() == host.lowercased()
    }

    private final class SameHostRedirects: NSObject, URLSessionTaskDelegate {
        let host: String
        init(host: String) { self.host = host }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            MacPricingUpdater.followsRedirect(from: host, to: request.url) ? request : nil
        }
    }
}
