import Foundation

/// USD-equivalent weight. Keep unpriced volume in the denominator, including
/// internal reviews. Incomplete input counters have no reliable denominator.
struct HistoryWeight: Sendable {
    var raw = 0
    var scopedRaw = 0
    var unknown = 0
    var usd = 0.0
    var incomplete = 0
    var requests = 0, uncertainRaw = 0
    // Unscoped or incomplete requests invalidate their crossing. At cycle
    // scale allow a small minority, using count too for missing token totals.
    var comparable: Bool {
        raw > 0 && usd > 0 && unknown + uncertainRaw <= raw / 50 && incomplete <= requests / 50
    }
    var eligible: Bool { incomplete == 0 && raw > 0 && unknown <= raw / 50 && usd > 0 }
    var partial: Bool { unknown != 0 || incomplete != 0 }
    static func + (a: Self, b: Self) -> Self {
        .init(raw: a.raw + b.raw, scopedRaw: a.scopedRaw + b.scopedRaw,
              unknown: a.unknown + b.unknown, usd: a.usd + b.usd, incomplete: a.incomplete + b.incomplete,
              requests: a.requests + b.requests, uncertainRaw: a.uncertainRaw + b.uncertainRaw)
    }
    static func - (a: Self, b: Self) -> Self {
        .init(raw: a.raw - b.raw, scopedRaw: a.scopedRaw - b.scopedRaw,
              unknown: a.unknown - b.unknown, usd: a.usd - b.usd, incomplete: a.incomplete - b.incomplete,
              requests: a.requests - b.requests, uncertainRaw: a.uncertainRaw - b.uncertainRaw)
    }
}

package struct HistoryPricing: Sendable {
    package let revision: String
    private let models: [AgentProvider: [String: Model]]
    enum Failure: Error { case unavailable, invalid, duplicate }
    private struct Source: Decodable { let provider: AgentProvider; let url: String; let checked: String }
    private struct Catalog: Decodable {
        let schema: Int
        let revision, currency, unit: String
        let sources: [Source]
        let models: [Model]
    }
    private struct Rates: Decodable, Sendable {
        let input, cacheRead, output: Double
        let cacheWrite5m, cacheWrite1h: Double?
        let aboveTokens: Int?
        let countsCache: Bool?
        func validate(_ provider: AgentProvider) throws {
            let values = [input, cacheRead, output] + [cacheWrite5m, cacheWrite1h].compactMap { $0 }
            guard values.allSatisfy({ $0.isFinite && $0 > 0 && $0 < 1_000_000 }),
                  provider != .claude || values.count == 5 else { throw Failure.invalid }
        }
    }
    private struct Model: Decodable, Sendable {
        let provider: AgentProvider
        let ids: [String]
        let rates: Rates
        let fastMultiplier: Double?
        let longPrompt: Rates?
        enum CodingKeys: String, CodingKey { case provider, ids, fastMultiplier, longPrompt }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            provider = try container.decode(AgentProvider.self, forKey: .provider)
            ids = try container.decode([String].self, forKey: .ids)
            rates = try Rates(from: decoder)
            fastMultiplier = try container.decodeIfPresent(Double.self, forKey: .fastMultiplier)
            longPrompt = try container.decodeIfPresent(Rates.self, forKey: .longPrompt)
        }
    }

    private static let resource = Result<HistoryPricing, Error> {
        guard let url = Bundle.module.url(forResource: "history-pricing-v1", withExtension: "json") else { throw Failure.unavailable }
        return try HistoryPricing(data: Data(contentsOf: url))
    }
    package static func bundled() throws -> HistoryPricing { try resource.get() }

    init(data: Data) throws {
        guard data.count <= 256 * 1024 else { throw Failure.invalid }
        let table = try JSONDecoder().decode(Catalog.self, from: data)
        func date(_ value: String) -> Bool {
            guard value.utf8.count == 10, value.range(of: #"^\d{4}-\d\d-\d\d$"#, options: .regularExpression) != nil else { return false }
            let parts = value.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return false }
            return DateComponents(calendar: Calendar(identifier: .gregorian), year: parts[0], month: parts[1], day: parts[2]).isValidDate
        }
        guard table.schema == 1, table.currency == "USD", table.unit == "perMillionTokens",
              date(table.revision), !table.models.isEmpty else { throw Failure.invalid }
        var providers = Set<AgentProvider>()
        for source in table.sources {
            guard [.codex, .claude].contains(source.provider), date(source.checked), source.checked <= table.revision,
                  let url = URL(string: source.url), url.scheme == "https", url.user == nil, url.password == nil,
                  url.host == (source.provider == .codex ? "developers.openai.com" : "platform.claude.com"),
                  !url.path.isEmpty, providers.insert(source.provider).inserted else { throw Failure.invalid }
        }
        var lookup: [AgentProvider: [String: Model]] = [:]
        for model in table.models {
            guard providers.contains(model.provider), !model.ids.isEmpty,
                  (1...100).contains(model.fastMultiplier ?? 1) else { throw Failure.invalid }
            try model.rates.validate(model.provider)
            if let tier = model.longPrompt {
                guard let threshold = tier.aboveTokens, threshold > 0, tier.countsCache == true else { throw Failure.invalid }
                try tier.validate(model.provider)
            }
            for id in model.ids {
                guard HistoryMetadata.identifier(id) == id, id == id.lowercased(), Self.canonical(id) == id else { throw Failure.invalid }
                guard lookup[model.provider]?[id] == nil else { throw Failure.duplicate }
                lookup[model.provider, default: [:]][id] = model
            }
        }
        guard Set(lookup.keys) == providers else { throw Failure.invalid }
        revision = table.revision; models = lookup
    }

    private static func canonical(_ raw: String) -> String {
        var id = raw.lowercased()
        if id.hasSuffix("[1m]") { id.removeLast(4) }
        if let end = id.split(separator: "-").last, end.count == 8, end.allSatisfy(\.isNumber), id.count > 9 { id.removeLast(9) }
        return id
    }

    /// Return the price of this request and the marginal premium for writing
    /// one cache token instead of reading it at the same tier.
    private func price(_ r: HistoryRequest, provider: AgentProvider) -> (usd: Double, premium: Double)? {
        let t = r.tokens
        guard let raw = r.model, let model = models[provider]?[raw] ?? models[provider]?[Self.canonical(raw)],
              t.valid, let input = t.input, let read = t.read, let write = t.write, let output = t.output else { return nil }
        var rate = model.rates
        if let tier = model.longPrompt, input + read + write > (tier.aboveTokens ?? Int.max) { rate = tier }
        let multiplier = (r.speed == .fast ? model.fastMultiplier ?? 1 : 1) / 1_000_000
        var writePrice = rate.input
        if provider == .claude, write > 0 {
            let short = t.write5m ?? 0, long = t.write1h ?? 0
            guard short + long == write, let five = rate.cacheWrite5m, let hour = rate.cacheWrite1h else { return nil }
            writePrice = (Double(short) * five + Double(long) * hour) / Double(write)
        }
        let dollars = Double(input) * rate.input + Double(read) * rate.cacheRead + Double(write) * writePrice + Double(output) * rate.output
        return (dollars * multiplier, max(0, writePrice - rate.cacheRead) * multiplier)
    }
    func weight(_ r: HistoryRequest, provider: AgentProvider) -> HistoryWeight {
        guard r.tokens.valid, let raw = r.tokens.total else { return .init(incomplete: 1) }
        guard let p = price(r, provider: provider) else { return .init(raw: raw, unknown: raw, incomplete: r.partial ? 1 : 0) }
        return .init(raw: raw, usd: p.usd, incomplete: r.partial ? 1 : 0)
    }
    func rewritePremium(_ request: HistoryRequest, provider: AgentProvider, reused: Int) -> Double? {
        if provider == .deepseek {
            guard request.costNanoCNY != nil, let model = request.model, let rate = DeepSeekPricing.rate(for: model) else { return nil }
            let date = Date(timeIntervalSince1970: Double(request.at) / 1000)
            return Double(reused) * (rate.cacheMiss - rate.cacheHit) * (DeepSeekPricing.isPeak(at: date) ? 2 : 1) / 1_000_000
        }
        return price(request, provider: provider).map { $0.premium * Double(reused) }
    }
}
