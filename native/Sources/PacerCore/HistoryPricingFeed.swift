import Foundation

/// Price tables published between releases, so a new model, price or usage
/// allowance reaches installed apps without an update. The published file
/// starts with one line holding this marker and a base64 Ed25519 signature
/// of the exact bytes after that line, which are a complete price table.
/// The update feeds' key signs it.
package enum HistoryPricingFeed {
    package static let marker = "pacer-pricing-ed25519:"
    package static let fileName = "history-pricing-v1.signed"
    /// GitHub first; jsDelivr serves the same branch where GitHub is hard to reach.
    package static let urls = [
        URL(string: "https://raw.githubusercontent.com/RyanZhangNTU/codex-pacer/pricing/history-pricing-v1.signed")!,
        URL(string: "https://cdn.jsdelivr.net/gh/RyanZhangNTU/codex-pacer@pricing/history-pricing-v1.signed")!,
    ]
    /// The table's own limit plus the signature line.
    package static let maximumBytes = 256 * 1024 + 256

    package enum Rejection: Error, Equatable {
        /// Too large, or the first line is not a signature.
        case unsigned
        case signature
        /// The signed bytes are not a valid price table.
        case invalid
        /// Not newer than the table in use.
        case stale
        /// Leaves out a model this build prices, which would unprice older records.
        case dropsModels
    }

    /// The table in a signed file, when it is newer than `current` and keeps
    /// every model of the table this build ships with.
    package static func accept(_ file: Data, bundled: HistoryPricing, current: HistoryPricing,
                               verify: (_ signature: Data, _ message: Data) -> Bool) throws -> HistoryPricing {
        guard file.count <= maximumBytes, let newline = file.firstIndex(of: 0x0A),
              let line = String(data: file[file.startIndex..<newline], encoding: .utf8), line.hasPrefix(marker),
              let signature = Data(base64Encoded: String(line.dropFirst(marker.count))), signature.count == 64
        else { throw Rejection.unsigned }
        let body = Data(file[file.index(after: newline)...])
        guard verify(signature, body) else { throw Rejection.signature }
        let table: HistoryPricing
        do { table = try HistoryPricing(data: body) } catch { throw Rejection.invalid }
        guard table.revision > current.revision else { throw Rejection.stale }
        guard bundled.modelIDs.isSubset(of: table.modelIDs) else { throw Rejection.dropsModels }
        return table
    }
}

extension HistoryPricing {
    private final class Active: @unchecked Sendable {
        let lock = NSLock()
        var table: HistoryPricing?
    }
    private static let active = Active()

    /// The table in use: a newer published one the host installed, otherwise
    /// the one this build ships with. Caches key on its revision.
    package static func current() throws -> HistoryPricing {
        active.lock.lock(); defer { active.lock.unlock() }
        if let table = active.table { return table }
        return try bundled()
    }
    /// Hosts install a table only after `HistoryPricingFeed.accept`.
    package static func use(_ table: HistoryPricing?) {
        active.lock.lock(); active.table = table; active.lock.unlock()
    }
}
