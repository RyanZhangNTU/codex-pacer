import Foundation

/// USD-equivalent weight. Keep unpriced volume in the denominator, including
/// internal reviews. Incomplete input counters have no reliable denominator.
struct HistoryWeight: Sendable {
    var raw = 0
    var scopedRaw = 0
    var unknown = 0
    var usd = 0.0
    /// Cost at the plan's speed and prompt rates, adjusted for allowances and promotions.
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
    private let latest: [HistoryQuotaMeter: [(id: String, model: Model)]]
    private let fastCreditsOnly: AgentProvider?
    private let promotions: [AgentProvider: [(range: Range<Int>, times: Double)]]
    enum Failure: Error { case unavailable, invalid, duplicate }
    private struct Source: Decodable { let provider: AgentProvider; let url: String; let checked: String }
    /// The page of a retired model, which the service's price list leaves out.
    private struct ModelSource: Decodable { let url, checked: String }
    private struct Catalog: Decodable {
        let schema: Int
        let revision, currency, unit: String
        let sources: [Source]
        /// Up to three of each service's newest models, newest first. A
        /// service with several quotas has a list for each, "service/quota".
        let latest: [String: [String]]
        let fastCreditsOnly: Source?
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
    /// Included usage can have a different speed premium from API requests.
    private struct PlanSpeed: Decodable, Sendable {
        let fast: Double
        let ultrafast: Double?
        let url, checked: String
    }
    private struct Rates: Decodable, Sendable {
        let input, cacheRead, output: Double
        let cacheWrite5m, cacheWrite1h: Double?
        let ultrafastMultiplier: Double?
        let aboveTokens: Int?
        let countsCache: Bool?
        func validate(_ provider: AgentProvider) throws {
            let values = [input, cacheRead, output] + [cacheWrite5m, cacheWrite1h].compactMap { $0 }
            guard values.allSatisfy({ $0.isFinite && $0 > 0 && $0 < 1_000_000 }),
                  provider != .claude || values.count == 5 else { throw Failure.invalid }
        }
    }
    /// Prices that take effect later, such as at the end of an introduction.
    private struct Change: Decodable, Sendable {
        let from: Date
        let rates: Rates
        enum CodingKeys: String, CodingKey { case from }
        init(from decoder: Decoder) throws {
            from = try decoder.container(keyedBy: CodingKeys.self).decode(Date.self, forKey: .from)
            rates = try Rates(from: decoder)
        }
    }
    private struct Model: Decodable, Sendable {
        /// Who lists it: services that offer several vendors' models find
        /// them under the vendor's own service.
        let provider: AgentProvider
        let ids: [String]
        private let rates: Rates
        /// In time order.
        let changes: [Change]?
        /// CNY for a vendor that lists no US dollar price; dollars otherwise.
        private let currency: String?
        let planSpeed: PlanSpeed?
        let fastMultiplier: Double?
        let longPrompt: Rates?
        let allowance: Allowance?
        let source: ModelSource?
        enum CodingKeys: String, CodingKey { case provider, ids, changes, currency, fastMultiplier, planSpeed, longPrompt, allowance, source }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            provider = try container.decode(AgentProvider.self, forKey: .provider)
            ids = try container.decode([String].self, forKey: .ids)
            rates = try Rates(from: decoder)
            changes = try container.decodeIfPresent([Change].self, forKey: .changes)
            currency = try container.decodeIfPresent(String.self, forKey: .currency)
            fastMultiplier = try container.decodeIfPresent(Double.self, forKey: .fastMultiplier)
            planSpeed = try container.decodeIfPresent(PlanSpeed.self, forKey: .planSpeed)
            longPrompt = try container.decodeIfPresent(Rates.self, forKey: .longPrompt)
            allowance = try container.decodeIfPresent(Allowance.self, forKey: .allowance)
            source = try container.decodeIfPresent(ModelSource.self, forKey: .source)
        }
        func validate() throws {
            guard currency == nil || currency == "CNY",
                  zip(changes ?? [], (changes ?? []).dropFirst()).allSatisfy({ $0.from < $1.from }) else { throw Failure.invalid }
            for rates in [rates] + (changes ?? []).map(\.rates) {
                try rates.validate(provider)
                guard (1...100).contains(rates.ultrafastMultiplier ?? 1),
                      (rates.ultrafastMultiplier != nil) == (planSpeed?.ultrafast != nil) else { throw Failure.invalid }
            }
        }
        func rates(at: Int) -> Rates { changes?.last { $0.from.historyMS <= at }?.rates ?? rates }
        /// US dollars for one unit of the listed currency.
        var dollars: Double { currency == nil ? 1 : HistoryPricing.usdPerCNY }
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
        func official(_ address: String, checked: String, host: Set<String>) -> Bool {
            guard date(checked), checked <= table.revision, let url = URL(string: address), url.scheme == "https",
                  url.user == nil, url.password == nil, url.host.map(host.contains) == true else { return false }
            return !url.path.isEmpty
        }
        let priceHosts: [AgentProvider: Set<String>] = [
            .codex: ["developers.openai.com"], .claude: ["platform.claude.com"],
            .antigravity: ["aistudio.google.com", "ai.google.dev", "cloud.google.com"],
            .workbuddy: ["cloud.tencent.com", "docs.z.ai"]]
        let allowanceHosts: [AgentProvider: Set<String>] = [
            .codex: ["help.openai.com"], .claude: ["support.claude.com"], .antigravity: ["antigravity.google"]]
        var providers = Set<AgentProvider>()
        for source in table.sources {
            guard let hosts = priceHosts[source.provider], official(source.url, checked: source.checked, host: hosts),
                  providers.insert(source.provider).inserted else { throw Failure.invalid }
        }
        if let source = table.fastCreditsOnly {
            guard source.provider == .claude, providers.contains(source.provider),
                  official(source.url, checked: source.checked, host: ["code.claude.com"]) else { throw Failure.invalid }
        }
        fastCreditsOnly = table.fastCreditsOnly?.provider
        func validate(_ allowance: Allowance, _ provider: AgentProvider) throws {
            guard allowance.times.isFinite, allowance.times > 0, allowance.times <= 100,
                  official(allowance.url, checked: allowance.checked, host: allowanceHosts[provider] ?? []) else { throw Failure.invalid }
        }
        var lookup: [AgentProvider: [String: Model]] = [:]
        for model in table.models {
            guard providers.contains(model.provider), !model.ids.isEmpty,
                  (1...100).contains(model.fastMultiplier ?? 1) else { throw Failure.invalid }
            try model.validate()
            if let speed = model.planSpeed {
                guard model.provider == .codex, model.fastMultiplier != nil, (1...100).contains(speed.fast),
                      (1...100).contains(speed.ultrafast ?? 1),
                      official(speed.url, checked: speed.checked, host: ["learn.chatgpt.com"]) else { throw Failure.invalid }
            }
            if let tier = model.longPrompt {
                guard let threshold = tier.aboveTokens, threshold > 0, tier.countsCache == true, tier.ultrafastMultiplier == nil else { throw Failure.invalid }
                try tier.validate(model.provider)
            }
            if let allowance = model.allowance { try validate(allowance, model.provider) }
            if let source = model.source, !official(source.url, checked: source.checked, host: priceHosts[model.provider] ?? []) { throw Failure.invalid }
            for id in model.ids {
                guard HistoryMetadata.identifier(id) == id, id == id.lowercased(), Self.canonical(id) == id else { throw Failure.invalid }
                guard lookup[model.provider]?[id] == nil else { throw Failure.duplicate }
                lookup[model.provider, default: [:]][id] = model
            }
        }
        guard Set(lookup.keys) == providers else { throw Failure.invalid }
        var latest: [HistoryQuotaMeter: [(id: String, model: Model)]] = [:]
        for (key, ids) in table.latest {
            let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
            guard let provider = parts.first.flatMap(AgentProvider.init), providers.contains(provider), (1...3).contains(ids.count),
                  Set(ids).count == ids.count else { throw Failure.invalid }
            let meter = HistoryQuotaMeter(provider, group: parts.count > 1 ? parts[1] : nil)
            latest[meter] = try ids.map { id in
                guard let model = Self.find(id, provider: provider, in: lookup), HistoryQuotaMeter(provider, model: id) == meter else { throw Failure.invalid }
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

    /// A quota's newest models, newest first, with how many times as much
    /// included plan usage each gets at a time as its API price suggests.
    func newest(_ meter: HistoryQuotaMeter, at: Int) -> [(id: String, times: Double)] {
        (latest[meter] ?? []).map { ($0.id, times($0.model, provider: meter.provider, at: at)) }
    }
    private func times(_ model: Model, provider: AgentProvider, at: Int) -> Double {
        (model.allowance?.times ?? 1) * (promotions[provider]?.first { $0.range.contains(at) }?.times ?? 1)
    }

    private func model(_ raw: String?, provider: AgentProvider) -> Model? {
        raw.flatMap { Self.find($0, provider: provider, in: models) }
    }
    /// Another vendor's model costs what it costs at that vendor.
    private static let vendors: [AgentProvider] = [.claude, .codex, .antigravity, .workbuddy]
    private static func find(_ raw: String, provider: AgentProvider, in models: [AgentProvider: [String: Model]]) -> Model? {
        if let own = models[provider]?[raw] ?? models[provider]?[canonical(raw)] { return own }
        guard provider.mixesVendors else { return nil }
        let id = canonical(raw), dashed = id.replacingOccurrences(of: ".", with: "-")
        return vendors.lazy.compactMap { models[$0]?[id] ?? models[$0]?[dashed] }.first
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
    /// Included usage can differ in both speed and long-prompt rates.
    private func price(_ r: HistoryRequest, as model: Model, provider: AgentProvider, plan: Bool = false) -> Price? {
        let t = r.tokens
        guard t.valid, let input = t.input, let read = t.read, let write = t.write, let output = t.output else { return nil }
        var rate = model.rates(at: r.at)
        // The same speed factor applies to short and long rates.
        let included = plan ? model.planSpeed : nil
        let speed: Double = switch r.speed {
        case .unspecified, .standard: 1
        case .fast: included?.fast ?? model.fastMultiplier ?? 1
        case .ultrafast: included?.ultrafast ?? rate.ultrafastMultiplier ?? 1
        }
        if let tier = model.longPrompt, input + read + write > (tier.aboveTokens ?? Int.max),
           !plan || model.allowance?.longPrompt != false { rate = tier }
        let multiplier = speed * model.dollars / 1_000_000
        // Only Claude Code says how long a write lasts; the API's own default is five minutes.
        var writePrice = rate.cacheWrite5m ?? rate.input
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
    /// The service and recorded speed decide this even when the model is unknown.
    func creditsOnly(_ r: HistoryRequest, provider: AgentProvider) -> Bool {
        r.speed == .fast && provider == fastCreditsOnly
    }
    func weight(_ r: HistoryRequest, provider: AgentProvider) -> HistoryWeight {
        guard r.tokens.valid, let raw = r.tokens.total else { return .init(incomplete: 1) }
        guard let model = model(r.model, provider: provider), let p = price(r, as: model, provider: provider) else {
            return .init(raw: raw, unknown: raw, incomplete: r.partial ? 1 : 0)
        }
        let different = model.allowance?.longPrompt == false || model.planSpeed != nil && (r.speed == .fast || r.speed == .ultrafast)
        let counted = different ? price(r, as: model, provider: provider, plan: true)?.usd ?? p.usd : p.usd
        let quota = creditsOnly(r, provider: provider) ? 0 : counted / times(model, provider: provider, at: r.at)
        return .init(raw: raw, usd: p.usd, quota: quota, incomplete: r.partial ? 1 : 0)
    }
    /// The request against a weekly quota whose point is worth this much.
    func share(_ r: HistoryRequest, provider: AgentProvider, point: Double?) -> HistoryShare {
        if creditsOnly(r, provider: provider) { return .init() }
        let w = weight(r, provider: provider)
        let group = HistoryQuotaMeter(provider, model: r.model).group
        guard let point else { return .init(tokens: w.raw, unpriced: w.raw, group: group) }
        return .init(points: w.quota / point, tokens: w.raw, unpriced: w.unknown, group: group)
    }
    /// The request's tokens at each of the service's newest models' prices, as
    /// plan usage counts them. Nil for credits or when its own model has no price.
    func newestPrices(_ r: HistoryRequest, provider: AgentProvider) -> SIMD3<Double>? {
        guard !creditsOnly(r, provider: provider), let own = model(r.model, provider: provider),
              price(r, as: own, provider: provider) != nil else { return nil }
        var result = SIMD3<Double>()
        for (k, entry) in (latest[HistoryQuotaMeter(provider, model: r.model)] ?? []).enumerated() {
            guard let p = price(r, as: entry.model, provider: provider, plan: true) else { return nil }
            result[k] = p.usd
        }
        return result
    }
    /// The request at official API prices in US dollars. DeepSeek uses its own
    /// CNY price for the same tokens, converted at its USD price list's ratio.
    func value(_ r: HistoryRequest, provider: AgentProvider) -> HistoryValue {
        let raw = r.tokens.valid ? r.tokens.total ?? 0 : 0
        // WorkBuddy offers DeepSeek's models under their version, such as `deepseek-v4.1-flash`.
        let deepSeek = r.model.flatMap { model in
            provider == .deepseek ? DeepSeekPricing.rate(for: model) : [.workbuddy, .workbuddyAI].contains(provider)
                ? DeepSeekPricing.rate(for: model.replacingOccurrences(of: #"^deepseek-v[\d.]+-flash"#, with: "deepseek-flash", options: .regularExpression)) : nil
        }
        if provider == .deepseek || deepSeek != nil {
            let t = r.tokens
            guard let rate = deepSeek, t.valid else {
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
        if creditsOnly(request, provider: provider) { return 0 }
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
