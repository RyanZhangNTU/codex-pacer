import Foundation

/// What the account was charged, from successive balance readings. A drop
/// between two readings is spend wherever it happened (this Mac, another
/// device, server-side tools); a rise is a top-up and is ignored. Amounts, times and a locally salted
/// credential tag are kept for eight local days; no credential or account identity is stored.
public struct DeepSeekBalanceHistory: Codable, Equatable, Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        public let at: Date
        public let total: Double
    }
    public static let defaultsKey = "deepseekBalanceHistory"
    static let retention: TimeInterval = 8 * 86_400
    static let sampleRetention: TimeInterval = 2 * 3600
    /// Recent readings, for spend over the last minutes.
    public private(set) var samples: [Sample] = []
    /// Charges per local day, keyed by the day's start.
    private var charged: [Date: Double] = [:]
    /// The first reading; earlier spend was never seen by the account side.
    public private(set) var since: Date?
    /// The balance source; readings from another source may be another account.
    public private(set) var source: String?
    /// A locally salted credential tag; the credential itself is never stored.
    public private(set) var credentialFingerprint: String?
    // Missing on older histories and on accounts still billed in yuan.
    private var storedCurrency: DeepSeekCurrency?
    public var currency: DeepSeekCurrency { storedCurrency ?? .cny }
    private enum CodingKeys: String, CodingKey { case samples, charged, since, source, credentialFingerprint, storedCurrency = "currency" }
    public init(currency: DeepSeekCurrency = .cny) { storedCurrency = currency == .cny ? nil : currency }
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        storedCurrency = try container.decodeIfPresent(DeepSeekCurrency.self, forKey: .storedCurrency)
        samples = try container.decode([Sample].self, forKey: .samples)
        charged = try container.decode([Date: Double].self, forKey: .charged)
        since = try container.decodeIfPresent(Date.self, forKey: .since)
        source = try container.decodeIfPresent(String.self, forKey: .source)
        credentialFingerprint = try container.decodeIfPresent(String.self, forKey: .credentialFingerprint)
        if let credentialFingerprint, !DeepSeekHistoryCredential.isValid(credentialFingerprint) {
            throw DecodingError.dataCorruptedError(forKey: .credentialFingerprint, in: container,
                debugDescription: "Invalid balance history credential fingerprint")
        }
    }

    public var last: Sample? { samples.last }

    public mutating func record(total: Double, at date: Date, source: String? = nil, credentialFingerprint: String? = nil,
                                currency: DeepSeekCurrency = .cny, calendar: Calendar = .current) {
        guard total.isFinite, total >= 0 else { return }
        if let credentialFingerprint, !DeepSeekHistoryCredential.isValid(credentialFingerprint) { return }
        let changedCredential = self.credentialFingerprint != nil && credentialFingerprint != nil && self.credentialFingerprint != credentialFingerprint
        if self.source != source || changedCredential || self.currency != currency {
            self = Self(currency: currency); self.source = source
        }
        if let credentialFingerprint { self.credentialFingerprint = credentialFingerprint }
        if let last, date <= last.at { return }
        if let last {
            let drop = last.total - total
            if drop > 0 { charge(drop, from: last.at, to: date, calendar: calendar) }
        } else { since = date }
        samples.append(Sample(at: date, total: total))
        let keep = date.addingTimeInterval(-Self.sampleRetention)
        samples.removeAll { $0.at < keep }
        if samples.count > 512 { samples.removeFirst(samples.count - 512) }
        let cutoff = date.addingTimeInterval(-Self.retention)
        charged = charged.filter { $0.key >= cutoff }
        if let since, since < cutoff { self.since = cutoff }
    }

    /// A drop over a gap that crosses midnight is shared by time between the days.
    private mutating func charge(_ amount: Double, from start: Date, to end: Date, calendar: Calendar) {
        let span = end.timeIntervalSince(start)
        var cursor = start
        while cursor < end {
            guard let day = calendar.dateInterval(of: .day, for: cursor) else { return }
            let stop = min(end, day.end)
            charged[day.start, default: 0] += span > 0 ? amount * stop.timeIntervalSince(cursor) / span : amount
            cursor = stop
        }
    }

    /// Charges in a local day, from `since` to the last reading. A day recorded
    /// before a time zone change starts at another midnight and counts toward
    /// the local day it starts in.
    public func charged(in day: DateInterval) -> Double {
        charged.reduce(0) { day.start <= $1.key && $1.key < day.end ? $0 + $1.value : $0 }
    }

    /// What the account charged beyond this computer's own spend (`local`),
    /// shared into a local day. Each recorded day is compared with `local`
    /// over the part of it the account side has seen, and only the excess is
    /// shared by time, so a day recorded before a time zone change neither
    /// counts a charge twice nor drops it.
    public func beyond(_ local: (DateInterval) -> Double, in day: DateInterval, calendar: Calendar) -> Double {
        charged.reduce(0) { sum, entry in
            let recorded = calendar.dateInterval(of: .day, for: entry.key).flatMap { $0.start == entry.key ? $0 : nil }
                ?? DateInterval(start: entry.key, duration: 86_400)
            guard let seen = coverage(of: recorded), seen.duration > 0,
                  let shared = seen.intersection(with: day), shared.duration > 0 else { return sum }
            return sum + max(0, entry.value - local(seen)) * shared.duration / seen.duration
        }
    }

    /// The interval the account side has seen of a local day: nil before the first reading.
    public func coverage(of day: DateInterval) -> DateInterval? {
        guard let since, let last, since < day.end, last.at > day.start else { return nil }
        return DateInterval(start: max(day.start, since), end: min(day.end, last.at))
    }

    /// Charges in `count` spans of `span` seconds ending at `now`, oldest first.
    /// A drop between two readings is shared by time across the spans it covers.
    public func spent(_ count: Int, of span: TimeInterval, endingAt now: Date) -> [Double] {
        var result = [Double](repeating: 0, count: max(1, count))
        let start = now.addingTimeInterval(-span * Double(result.count))
        for (previous, next) in zip(samples, samples.dropFirst()) {
            let drop = previous.total - next.total, length = next.at.timeIntervalSince(previous.at)
            guard drop > 0, length > 0, next.at > start, previous.at < now else { continue }
            for index in result.indices {
                let from = start.addingTimeInterval(span * Double(index))
                let overlap = min(from.addingTimeInterval(span), next.at).timeIntervalSince(max(from, previous.at))
                if overlap > 0 { result[index] += drop * overlap / length }
            }
        }
        return result
    }

    public static func load(from defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: defaultsKey), data.count <= 64 * 1024,
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }
    public func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
