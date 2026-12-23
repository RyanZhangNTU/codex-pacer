import Foundation

/// USD-equivalent weight. Keep unpriced volume in the denominator, including
/// internal reviews. Incomplete input counters have no reliable denominator.
struct HistoryWeight: Sendable {
    var raw = 0
    var scopedRaw = 0
    var unknown = 0
    var usd = 0.0
    /// API dollars as plan usage counts them: a model with more included
    /// usage per dollar, such as GPT-6.3 Astra, counts for less, and so does
    /// everything during a usage promotion.
    var quota = 0.0
    var incomplete = 0
    var requests = 0
    var partial: Bool { unknown != 0 || incomplete != 0 }
    static func + (a: Self, b: Self) -> Self {
        .init(raw: a.raw + b.raw, scopedRaw: a.scopedRaw + b.scopedRaw, unknown: a.unknown + b.unknown,
              usd: a.usd + b.usd, quota: a.quota + b.quota, incomplete: a.incomplete + b.incomplete,
              requests: a.requests + b.requests)
    }
    static func - (a: Self, b: Self) -> Self {
        .init(raw: a.raw - b.raw, scopedRaw: a.scopedRaw - b.scopedRaw, unknown: a.unknown - b.unknown,
              usd: a.usd - b.usd, quota: a.quota - b.quota, incomplete: a.incomplete - b.incomplete,
              requests: a.requests - b.requests)
    }
}

/// What one point of an account's weekly quota is worth, in API dollars as
/// plan usage counts them.
package struct HistoryQuotaPoint: Sendable, Equatable {
    let scope: String?
    let dollars: Double
}

/// A price at official API rates in US dollars, split by token type.
/// Input includes cache writes. Saved is the extra cost of the cache reads
/// at the uncached input price. Unpriced tokens have no known rate.
package struct HistoryValue: Codable, Sendable, Equatable {
    package var read = 0.0, input = 0.0, output = 0.0, saved = 0.0
    package var unpriced = 0
    package var total: Double { read + input + output }
    package init(read: Double = 0, input: Double = 0, output: Double = 0, saved: Double = 0, unpriced: Int = 0) {
        self.read = read; self.input = input; self.output = output; self.saved = saved; self.unpriced = unpriced
    }
    package mutating func add(_ other: Self) {
        read += other.read; input += other.input; output += other.output
        saved += other.saved; unpriced += other.unpriced
    }
    /// Shown only when unpriced tokens stay within 2% of all tokens.
    package func shown(tokens: Int) -> Double? {
        total > 0 && unpriced <= tokens / 50 ? total : nil
    }
}

package struct HistoryPricing: Sendable {
    package let revision: String
    private let models: [AgentProvider: [String: Model]]
    private let latest: [AgentProvider: [(id: String, model: Model)]]
    private let promotions: [AgentProvider: [(range: Range<Int>, times: Double)]]
    enum Failure: Error { case unavailable, invalid, duplicate }
    private struct Source: Decodable { let provider: AgentProvider; let url: String; let checked: String }
    /// The page of a retired model, which the service's price list leaves out.
    private struct ModelSource: Decodable { let url, checked: String }
    private struct Catalog: Decodable {
        let schema: Int
        let revision, currency, unit: String
        let sources: [Source]
        /// Up to three of each service's newest models, newest first.
        let latest: [String: [String]]
        let promotions: [Promotion]?
        let models: [Model]
    }
    /// How many times as much included plan usage a model gets as its API
    /// price suggests, from the service's own announcement. Claude only says
    /// that Fable uses limits faster, so its factor is a measured one.
    private struct Allowance: Decodable, Sendable {
        let times: Double
        /// False when long prompts count at the usual rate, whatever the API charges.
        let longPrompt: Bool?
        let url, checked: String
    }
    /// A limited time in which a service gives more included usage on every model.
    private struct Promotion: Decodable {
        let provider: AgentProvider
        let from, until: Date
        let allowance: Allowance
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
        let allowance: Allowance?
        let source: ModelSource?
        enum CodingKeys: String, CodingKey { case provider, ids, fastMultiplier, longPrompt, allowance, source }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            provider = try container.decode(AgentProvider.self, forKey: .provider)
            ids = try container.decode([String].self, forKey: .ids)
            rates = try Rates(from: decoder)
            fastMultiplier = try container.decodeIfPresent(Double.self, forKey: .fastMultiplier)
            longPrompt = try container.decodeIfPresent(Rates.self, forKey: .longPrompt)
            allowance = try container.decodeIfPresent(Allowance.self, forKey: .allowance)
            source = try container.decodeIfPresent(ModelSource.self, forKey: .source)
        }
    }

    private static let resource = Result<HistoryPricing, Error> {
        guard let url = Bundle.module.url(forResource: "history-pricing-v1", withExtension: "json") else { throw Failure.unavailable }
        return try HistoryPricing(data: Data(contentsOf: url))
    }
    package static func bundled() throws -> HistoryPricing { try resource.get() }

    init(data: Data) throws {
        guard data.count <= 256 * 1024 else { throw Failure.invalid }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let table = try decoder.decode(Catalog.self, from: data)
        func date(_ value: String) -> Bool {
            guard value.utf8.count == 10, value.range(of: #"^\d{4}-\d\d-\d\d$"#, options: .regularExpression) != nil else { return false }
            let parts = value.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return false }
            return DateComponents(calendar: Calendar(identifier: .gregorian), year: parts[0], month: parts[1], day: parts[2]).isValidDate
        }
        guard table.schema == 1, table.currency == "USD", table.unit == "perMillionTokens",
              date(table.revision), !table.models.isEmpty else { throw Failure.invalid }
        func official(_ address: String, checked: String, host: String) -> Bool {
            guard date(checked), checked <= table.revision, let url = URL(string: address), url.scheme == "https",
                  url.user == nil, url.password == nil, url.host == host else { return false }
            return !url.path.isEmpty
        }
        func priceHost(_ provider: AgentProvider) -> String { provider == .codex ? "developers.openai.com" : "platform.claude.com" }
        var providers = Set<AgentProvider>()
        for source in table.sources {
            guard [.codex, .claude].contains(source.provider),
                  official(source.url, checked: source.checked, host: priceHost(source.provider)),
                  providers.insert(source.provider).inserted else { throw Failure.invalid }
        }
        func validate(_ allowance: Allowance, _ provider: AgentProvider) throws {
            guard allowance.times.isFinite, allowance.times > 0, allowance.times <= 100,
                  official(allowance.url, checked: allowance.checked,
                           host: provider == .codex ? "help.openai.com" : "support.claude.com") else { throw Failure.invalid }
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
            if let allowance = model.allowance { try validate(allowance, model.provider) }
            if let source = model.source, !official(source.url, checked: source.checked, host: priceHost(model.provider)) { throw Failure.invalid }
            for id in model.ids {
                guard HistoryMetadata.identifier(id) == id, id == id.lowercased(), Self.canonical(id) == id else { throw Failure.invalid }
                guard lookup[model.provider]?[id] == nil else { throw Failure.duplicate }
                lookup[model.provider, default: [:]][id] = model
            }
        }
        guard Set(lookup.keys) == providers else { throw Failure.invalid }
        var latest: [AgentProvider: [(id: String, model: Model)]] = [:]
        for (key, ids) in table.latest {
            guard let provider = AgentProvider(rawValue: key), providers.contains(provider), (1...3).contains(ids.count),
                  Set(ids).count == ids.count else { throw Failure.invalid }
            latest[provider] = try ids.map { id in
                guard let model = lookup[provider]?[id] else { throw Failure.invalid }
                return (id, model)
            }
        }
        var promotions: [AgentProvider: [(range: Range<Int>, times: Double)]] = [:]
        for promotion in table.promotions ?? [] {
            let provider = promotion.provider, from = promotion.from.historyMS, until = promotion.until.historyMS
            guard providers.contains(provider), from < until,
                  !(promotions[provider] ?? []).contains(where: { $0.range.overlaps(from..<until) }) else { throw Failure.invalid }
            try validate(promotion.allowance, provider)
            promotions[provider, default: []].append((from..<until, promotion.allowance.times))
        }
        revision = table.revision; models = lookup; self.latest = latest; self.promotions = promotions
    }

    /// Every priced model, by service.
    var modelIDs: Set<String> {
        Set(models.flatMap { provider, ids in ids.keys.map { provider.rawValue + "/" + $0 } })
    }

    /// The service's newest models, newest first, with how many times as
    /// much included plan usage each gets at a time as its API price suggests.
    func newest(_ provider: AgentProvider, at: Int) -> [(id: String, times: Double)] {
        (latest[provider] ?? []).map { ($0.id, times($0.model, provider: provider, at: at)) }
    }
    private func times(_ model: Model, provider: AgentProvider, at: Int) -> Double {
        (model.allowance?.times ?? 1) * (promotions[provider]?.first { $0.range.contains(at) }?.times ?? 1)
    }

    private func model(_ raw: String?, provider: AgentProvider) -> Model? {
        guard let raw else { return nil }
        return models[provider]?[raw] ?? models[provider]?[Self.canonical(raw)]
    }

    private static func canonical(_ raw: String) -> String {
        var id = raw.lowercased()
        if id.hasSuffix("[1m]") { id.removeLast(4) }
        if let end = id.split(separator: "-").last, end.count == 8, end.allSatisfy(\.isNumber), id.count > 9 { id.removeLast(9) }
        return id
    }

    private struct Price {
        let read, input, output, saved, premium: Double
        var usd: Double { read + input + output }
    }
    /// Return the price of this request by token type, what its cache reads
    /// saved against uncached input, and the marginal premium for writing
    /// one cache token instead of reading it at the same tier.
    private func price(_ r: HistoryRequest, provider: AgentProvider) -> Price? {
        model(r.model, provider: provider).flatMap { price(r, as: $0, provider: provider) }
    }
    /// The request's tokens at a model's rates, which need not be its own.
    /// `plan`: at the rates plan usage counts, which can leave out the higher
    /// API price of long prompts.
    private func price(_ r: HistoryRequest, as model: Model, provider: AgentProvider, plan: Bool = false) -> Price? {
        let t = r.tokens
        guard t.valid, let input = t.input, let read = t.read, let write = t.write, let output = t.output else { return nil }
        var rate = model.rates
        if let tier = model.longPrompt, input + read + write > (tier.aboveTokens ?? Int.max),
           !plan || model.allowance?.longPrompt != false { rate = tier }
        let multiplier = (r.speed == .fast ? model.fastMultiplier ?? 1 : 1) / 1_000_000
        var writePrice = rate.input
        if provider == .claude, write > 0 {
            let short = t.write5m ?? 0, long = t.write1h ?? 0
            guard short + long == write, let five = rate.cacheWrite5m, let hour = rate.cacheWrite1h else { return nil }
            writePrice = (Double(short) * five + Double(long) * hour) / Double(write)
        }
        return Price(read: Double(read) * rate.cacheRead * multiplier,
                     input: (Double(input) * rate.input + Double(write) * writePrice) * multiplier,
                     output: Double(output) * rate.output * multiplier,
                     saved: Double(read) * max(0, rate.input - rate.cacheRead) * multiplier,
                     premium: max(0, writePrice - rate.cacheRead) * multiplier)
    }
    func weight(_ r: HistoryRequest, provider: AgentProvider) -> HistoryWeight {
        guard r.tokens.valid, let raw = r.tokens.total else { return .init(incomplete: 1) }
        guard let model = model(r.model, provider: provider), let p = price(r, as: model, provider: provider) else {
            return .init(raw: raw, unknown: raw, incomplete: r.partial ? 1 : 0)
        }
        let counted = model.allowance?.longPrompt == false ? price(r, as: model, provider: provider, plan: true)?.usd ?? p.usd : p.usd
        return .init(raw: raw, usd: p.usd, quota: counted / times(model, provider: provider, at: r.at), incomplete: r.partial ? 1 : 0)
    }
    /// The request against a weekly quota whose point is worth this much.
    func share(_ r: HistoryRequest, provider: AgentProvider, point: Double?) -> HistoryShare {
        let w = weight(r, provider: provider)
        guard let point else { return .init(tokens: w.raw, unpriced: w.raw) }
        return .init(points: w.quota / point, tokens: w.raw, unpriced: w.unknown)
    }
    /// The request's tokens at each of the service's newest models' prices, as
    /// plan usage counts them. Nil when its own model has no price.
    func newestPrices(_ r: HistoryRequest, provider: AgentProvider) -> SIMD3<Double>? {
        guard let own = model(r.model, provider: provider), price(r, as: own, provider: provider) != nil else { return nil }
        var result = SIMD3<Double>()
        for (k, entry) in (latest[provider] ?? []).enumerated() {
            guard let p = price(r, as: entry.model, provider: provider, plan: true) else { return nil }
            result[k] = p.usd
        }
        return result
    }
    /// The request at official API prices in US dollars. DeepSeek uses its own
    /// CNY price for the same tokens, converted at its USD price list's ratio.
    func value(_ r: HistoryRequest, provider: AgentProvider) -> HistoryValue {
        let raw = r.tokens.valid ? r.tokens.total ?? 0 : 0
        if provider == .deepseek {
            let t = r.tokens
            guard let model = r.model, let rate = DeepSeekPricing.rate(for: model), t.valid else {
                guard let cost = r.costNanoCNY else { return .init(unpriced: raw) }
                return .init(input: Double(cost) / 1e9 * Self.usdPerCNY)
            }
            let scale = (DeepSeekPricing.isPeak(at: r.at.historyDate) ? 2 : 1) * Self.usdPerCNY / 1_000_000
            let read = Double(t.read ?? 0)
            return .init(read: read * rate.cacheHit * scale,
                         input: Double((t.input ?? 0) + (t.write ?? 0)) * rate.cacheMiss * scale,
                         output: Double(t.output ?? 0) * rate.output * scale,
                         saved: read * max(0, rate.cacheMiss - rate.cacheHit) * scale)
        }
        guard let p = price(r, provider: provider) else { return .init(unpriced: raw) }
        return .init(read: p.read, input: p.input, output: p.output, saved: p.saved)
    }
    /// DeepSeek lists its US dollar prices at 0.14 of its CNY prices.
    static let usdPerCNY = 0.14
    /// What rewriting reused cache cost beyond reading it: DeepSeek's own
    /// price in US dollars, otherwise API dollars as plan usage counts them.
    func rewritePremium(_ request: HistoryRequest, provider: AgentProvider, reused: Int) -> Double? {
        if provider == .deepseek {
            guard request.costNanoCNY != nil, let model = request.model, let rate = DeepSeekPricing.rate(for: model) else { return nil }
            let date = Date(timeIntervalSince1970: Double(request.at) / 1000)
            return Double(reused) * (rate.cacheMiss - rate.cacheHit) * (DeepSeekPricing.isPeak(at: date) ? 2 : 1) / 1_000_000
        }
        // Against the plan, a model with extra included usage costs less.
        guard let model = model(request.model, provider: provider) else { return nil }
        let times = times(model, provider: provider, at: request.at)
        return price(request, as: model, provider: provider, plan: true).map { $0.premium * Double(reused) / times }
    }
}
