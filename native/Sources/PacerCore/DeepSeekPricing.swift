import Foundation

/// Token counts from one DeepSeek response. `input` excludes cache reads.
public struct DeepSeekUsage: Equatable, Sendable {
    public let input: Int
    public let cacheRead: Int
    public let cacheWrite: Int
    public let output: Int
    public init?(input: Int, cacheRead: Int, cacheWrite: Int = 0, output: Int) {
        let limit = 1 << 32
        guard [input, cacheRead, cacheWrite, output].allSatisfy({ (0..<limit).contains($0) }) else { return nil }
        self.input = input; self.cacheRead = cacheRead; self.cacheWrite = cacheWrite; self.output = output
    }
}

public enum DeepSeekCurrency: String, Codable, Sendable, CaseIterable {
    case cny, usd

    public var symbol: String { self == .usd ? "$" : "¥" }
    public var defaultLowLine: Double { self == .usd ? 2 : 10 }
    public var minimumSpikeLimit: Double { self == .usd ? 1 : 5 }
    public var searchCallPrice: Double { self == .usd ? 0.00075 : 0.005 }
    public var searchPriceText: String {
        symbol + String(format: self == .usd ? "%.2f" : "%.0f", searchCallPrice * 1000)
    }
    public func budgetAverage(_ average: Double?) -> Double? {
        guard let average, average.isFinite, self == .usd ? average > 0 : average >= 0.01 else { return nil }
        return average
    }
    var budgetSteps: (day: Double, week: Double) { self == .usd ? (1, 2) : (5, 10) }
    var initialBudgets: DeepSeekBudgets {
        self == .usd ? .init(daily: 2, weekly: 10) : .init(daily: 10, weekly: 50)
    }

    // Published off-peak prices per million tokens.
    private static let prices: [Self: [String: DeepSeekPricing.Rate]] = [
        .cny: [
            "deepseek-flash": .init(cacheHit: 0.02, cacheMiss: 1, output: 4),
            "deepseek-v4-pro": .init(cacheHit: 0.15, cacheMiss: 4.5, output: 13.5)
        ],
        .usd: [
            "deepseek-flash": .init(cacheHit: 0.003, cacheMiss: 0.15, output: 0.6),
            "deepseek-v4-pro": .init(cacheHit: 0.022, cacheMiss: 0.66, output: 1.98)
        ]
    ]
    func rate(for model: String) -> DeepSeekPricing.Rate? {
        let name = model.lowercased()
        guard let prices = Self.prices[self] else { return nil }
        return prices[name] ?? prices.first { name.hasPrefix($0.key + "-") }?.value
    }

    /// All token kinds share one ratio within each model family.
    func estimate(nanoCNY: Int, model: String?) -> Double? {
        let yuan = Double(nanoCNY) / 1e9
        if self == .cny { return yuan }
        guard let model, let rate = rate(for: model), let base = Self.cny.rate(for: model) else { return nil }
        return yuan * (rate.cacheMiss / base.cacheMiss)
    }
}

/// Beijing weekdays 09–12 and 14–18 cost twice the off-peak price. Weekends and public
/// holidays are off-peak; the calendar covers through `calendarYear`, and make-up working days
/// on weekends are treated as weekends, so peak hours are an estimate.
public enum DeepSeekPricing {
    struct Rate: Equatable { let cacheHit: Double; let cacheMiss: Double; let output: Double }
    public static let beijing = TimeZone(identifier: "Asia/Shanghai")!
    private static let peakHours: [Range<Int>] = [9..<12, 14..<18]
    /// Weekday public holidays in the State Council's 2026 and 2027 schedules (Beijing dates).
    static let holidays: Set<String> = [
        "2026-01-01", "2026-01-02", "2026-02-16", "2026-02-17", "2026-02-18", "2026-02-19", "2026-02-20", "2026-02-23",
        "2026-04-06", "2026-05-01", "2026-05-04", "2026-05-05", "2026-06-19", "2026-09-25",
        "2026-10-01", "2026-10-02", "2026-10-05", "2026-10-06", "2026-10-07",
        "2027-01-01", "2027-02-05", "2027-02-08", "2027-02-09", "2027-02-10", "2027-02-11", "2027-02-12",
        "2027-04-05", "2027-05-03", "2027-05-04", "2027-05-05", "2027-06-09", "2027-09-15",
        "2027-10-01", "2027-10-04", "2027-10-05", "2027-10-06", "2027-10-07"
    ]
    /// The last Beijing year whose holidays are known. A test fails once Beijing
    /// reaches the next year, so add that year's State Council schedule first.
    public static let calendarYear = 2027
    static let searchBillingStart = Date(timeIntervalSince1970: 1_793_462_400)
    private static let freeServerSearch = Date(timeIntervalSince1970: 1_794_974_400) // 2026-11-18 12:00 Beijing
    static let searchTools: Set<String> = ["web_search", "search"]
    /// Harness's own DeepSeek providers; third-party channels bill differently and get no estimate.
    static let officialProviders: Set<String> = ["deepseek", "deepseek-account", "deepseek-official", "deepseek-api-key"]
    public static func isOfficial(provider: String?) -> Bool { provider.map { officialProviders.contains($0.lowercased()) } ?? true }
    /// Successful web searches: always paid through the Search API, on DeepSeek's server only until `freeServerSearch`.
    static func searchCost(_ requests: Int, serverSide: Bool, at date: Date) -> (cny: Double, usd: Double)? {
        guard requests > 0, date >= searchBillingStart, !serverSide || date < freeServerSearch else { return nil }
        return (Double(requests) * DeepSeekCurrency.cny.searchCallPrice, Double(requests) * DeepSeekCurrency.usd.searchCallPrice)
    }

    /// Searches waiting for their result. A server request names no call, so it marks every open one.
    struct Searches: Codable, Sendable {
        private struct Call: Codable, Sendable {
            let queries: Int
            var serverSide = false
        }
        private var calls: [String: Call] = [:]

        mutating func start(_ id: String, queries: Int) {
            if calls.count < 128 { calls[id] = Call(queries: queries) }
        }
        mutating func serverRequest() {
            for id in calls.keys { calls[id]?.serverSide = true }
        }
        mutating func finish(_ id: String, isError: Bool, at date: Date) -> (cny: Double, usd: Double)? {
            guard let call = calls.removeValue(forKey: id), !isError else { return nil }
            return searchCost(call.queries, serverSide: call.serverSide, at: date)
        }
    }

    public static func cost(model: String?, usage: DeepSeekUsage, at date: Date, currency: DeepSeekCurrency = .cny) -> Double? {
        guard let model, let rate = currency.rate(for: model) else { return nil }
        let multiplier = isPeak(at: date) ? 2.0 : 1.0
        let missed = Double(usage.input + usage.cacheWrite), hit = Double(usage.cacheRead), output = Double(usage.output)
        return (missed * rate.cacheMiss + hit * rate.cacheHit + output * rate.output) * multiplier / 1_000_000
    }

    public static func isPeak(at date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = beijing
        let parts = calendar.dateComponents([.weekday, .hour], from: date)
        guard let weekday = parts.weekday, let hour = parts.hour, (2...6).contains(weekday),
              peakHours.contains(where: { $0.contains(hour) }) else { return false }
        return !isHoliday(date, calendar: calendar)
    }
    static func isHoliday(_ date: Date, calendar: Calendar) -> Bool {
        let day = calendar.dateComponents([.year, .month, .day], from: date)
        guard let year = day.year, let month = day.month, let value = day.day else { return false }
        return holidays.contains(String(format: "%04d-%02d-%02d", year, month, value))
    }

    /// The next instant the price multiplier changes, at most eight days ahead.
    public static func nextChange(after date: Date) -> Date? {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = beijing
        let current = isPeak(at: date)
        guard var hour = calendar.dateInterval(of: .hour, for: date)?.end else { return nil }
        for _ in 0..<(24 * 8) {
            if isPeak(at: hour) != current { return hour }
            hour = hour.addingTimeInterval(3600)
        }
        return nil
    }

    /// Peak spans that overlap a local day, for drawing the day dial's bezel.
    public static func peakIntervals(overlapping day: DateInterval) -> [DateInterval] {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = beijing
        var result: [DateInterval] = []
        guard var start = calendar.dateInterval(of: .hour, for: day.start)?.start else { return [] }
        var open: Date?
        while start < day.end {
            if isPeak(at: start) { open = open ?? max(start, day.start) }
            else if let begin = open { result.append(DateInterval(start: begin, end: start)); open = nil }
            start = start.addingTimeInterval(3600)
        }
        if let begin = open { result.append(DateInterval(start: begin, end: day.end)) }
        return result
    }
}
