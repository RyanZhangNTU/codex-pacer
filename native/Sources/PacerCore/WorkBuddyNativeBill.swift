import Foundation

/// The same plan, reward and top-up packages shown on WorkBuddy's usage page.
struct WorkBuddyNativeBill {
    typealias Object = [String: Any]
    typealias Kind = HarnessAccountCredits.Group.Kind
    typealias Expiry = HarnessAccountCredits.Expiration

    private struct Package {
        let kind: Kind
        var remaining = 0.0, total = 0.0
        var used: Double? = 0
        var refresh: Double?
    }
    private let now: Date, china: Bool, subscription: String?, plan: String?, paid: Bool
    private var remaining = 0.0, total = 0.0, reserved = 0.0
    private var packages: [String: Package] = [:], order: [String] = []

    init?(_ root: Object, china: Bool, now: Date) {
        guard Self.success(root), let data = root["data"] as? Object,
              let entries = data["Packages"] as? [Any], entries.count <= 128 else { return nil }
        let credits = entries.compactMap { $0 as? Object }.filter { $0["CapacityUnit"] as? String == "credits" }
        guard !credits.isEmpty else { return nil }
        self.now = now; self.china = china; subscription = data["SubscriptionPackageCode"] as? String
        paid = (data["IsPaidUser"] as? NSNumber) === Self.yes
        plan = (data["SubscriptionPackageName"] as? String).map {
            let clean = $0.replacingOccurrences(of: #"[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]"#, with: "", options: .regularExpression)
            return String(clean.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        }
        var best: (code: String, tier: Int, positive: Bool, total: Double)?
        for item in credits {
            guard let left = Self.amount(item["CycleRemainCapacity"]), let capacity = Self.amount(item["CycleTotalCapacity"]),
                  Self.zeroIfMissing(item["CycleFrozenCapacity"]) != nil else { return nil }
            guard let code = Self.code(item), Self.kind(code, subscription) == .planBase else { continue }
            let tier = [43: 5, 27: 4, 26: 3, 2: 2, 3: 2, 5: 2, 23: 1][Self.number(code)] ?? 0
            if let best, (best.tier, best.positive ? 1 : 0, best.total) >= (tier, left > 0 ? 1 : 0, capacity) { continue }
            best = (code, tier, left > 0, capacity)
        }
        for item in credits {
            let code = Self.code(item)
            if let code, let best, Self.kind(code, subscription) == .planBase, code != best.code { continue }
            let left = Self.amount(item["CycleRemainCapacity"])!, capacity = Self.amount(item["CycleTotalCapacity"])!
            remaining += left; total += capacity; reserved += Self.zeroIfMissing(item["CycleFrozenCapacity"])!
            guard let code else { continue }
            if packages[code] == nil { order.append(code) }
            var package = packages[code] ?? Package(kind: Self.kind(code, subscription))
            package.remaining += left; package.total += capacity
            package.used = package.used.flatMap { before in Self.amount(item["CycleUsedCapacity"]).map { before + $0 } }
            if let date = Self.date(item["CycleEndTime"], china: china, now: now, afterLastSecond: true) {
                package.refresh = min(package.refresh ?? date, date)
            }
            packages[code] = package
        }
    }

    var details: [(kind: String, codes: [String])] {
        let undated = order.filter { packages[$0]?.kind.refreshes == true && packages[$0]?.refresh == nil }
        let lapsing = order.filter { packages[$0]?.kind.refreshes == false && (packages[$0]?.remaining ?? 0) > 0 }
        return ["paid", "free"].compactMap { kind in
            let codes = Array((((kind == "paid") == paid ? undated : []) + lapsing).prefix(24))
            return codes.isEmpty ? nil : (kind, codes)
        }
    }

    static func detailRows(_ root: Object, codes: [String]) -> [Object] {
        guard success(root), let data = root["data"] as? Object, let raw = data["Accounts"] as? [Any],
              raw.count <= 24, amount(data["TotalCount"]).map({ $0 <= Double(raw.count) }) ?? (raw.count < 24) else { return [] }
        return raw.compactMap { $0 as? Object }.filter { codes.contains($0["PackageCode"] as? String ?? "") }
    }

    func credits(rows: [Object]) -> HarnessAccountCredits {
        var dated = packages, batches: [String: [Expiry]] = [:]
        for code in order {
            guard var package = dated[code] else { continue }
            let matching = rows.filter { $0["PackageCode"] as? String == code }
            if package.kind.refreshes {
                let dates = matching.map { Self.date($0["CycleEndTime"], china: china, now: now, afterLastSecond: true) }
                if package.refresh == nil, let first = dates.first ?? nil, dates.allSatisfy({ $0 == first }) {
                    package.refresh = first; dated[code] = package
                }
            } else {
                var seen = Set<String>(), sum = 0.0, valid = true, expiries: [Expiry] = []
                for row in matching {
                    if let id = row["ResourceId"] as? String, !seen.insert(id).inserted { continue }
                    guard let amount = Self.amount(row["CycleCapacityRemainPrecise"]) else { valid = false; break }
                    sum += amount
                    if amount > 0, let at = Self.date(row["DeductionEndTime"], china: china, now: now) {
                        expiries.append(.init(credits: amount, at: at))
                    }
                }
                if valid && abs(sum - package.remaining) <= 0.01 { batches[code] = expiries }
            }
        }
        let groups: [HarnessAccountCredits.Group] = Kind.allCases.compactMap { kind in
            let codes = order.filter { dated[$0]?.kind == kind }
            guard !codes.isEmpty else { return nil }
            let entries = codes.compactMap { dated[$0] }, left = entries.map(\.remaining).reduce(0, +)
            if kind.refreshes {
                return .init(kind: kind, remaining: left, total: entries.map(\.total).reduce(0, +),
                             refresh: entries.compactMap(\.refresh).min())
            }
            let expiries = codes.flatMap { batches[$0] ?? [] }.sorted { $0.at < $1.at }
            return .init(kind: kind, remaining: left, expiries: Array(expiries.prefix(24)))
        }
        let cycle = subscription.flatMap { dated[$0] }.map {
            HarnessAccountCredits.Cycle(total: $0.total, remaining: $0.remaining, used: $0.used, reset: $0.refresh)
        }
        let expiries = groups.flatMap { $0.expiries ?? [] }
        let expiration = expiries.map(\.at).min().map { date in
            Expiry(credits: expiries.filter { $0.at == date }.map(\.credits).reduce(0, +), at: date)
        }
        return .init(state: .ready, remaining: remaining, total: total, reserved: reserved,
                     plan: plan, cycle: cycle, expiration: expiration, groups: groups)
    }

    static func enterprise(_ root: Object, china: Bool, now: Date) -> HarnessAccountCredits? {
        guard root["code"] == nil || root["code"] is NSNull || success(root) else { return nil }
        let data = root["data"] as? Object ?? root
        guard var used = zeroIfMissing(data["credit"]), var total = amount(data["limitNum"]) else { return nil }
        var left = max(0, total - used)
        let reset = date(data["cycleEndTime"], china: china, now: now, afterLastSecond: true)
        var groups: [HarnessAccountCredits.Group] = [.init(kind: .planBase, remaining: left, total: total, refresh: reset)]
        if let gift = data["exclusiveGift"] as? Object, (gift["hasGift"] as? NSNumber) === yes {
            guard let spent = zeroIfMissing(gift["usedCredits"]), let limit = zeroIfMissing(gift["totalCredits"]) else { return nil }
            let balance = amount(gift["remainCredits"]) ?? max(0, limit - spent)
            used += spent; total += limit; left += balance
            groups.append(.init(kind: .planBonus, remaining: balance, total: limit,
                                refresh: date(gift["nextResetAt"], china: china, now: now, afterLastSecond: true)))
        }
        return .init(state: .ready, remaining: left, total: total, reserved: 0, plan: china ? "企业版" : "Enterprise",
                     cycle: .init(total: total, remaining: left, used: used, reset: reset), expiration: nil, groups: groups)
    }

    private static func code(_ item: Object) -> String? {
        (item["PackageCode"] as? String).flatMap {
            $0.range(of: #"^[A-Za-z0-9_-]{1,80}\z"#, options: .regularExpression) != nil ? $0 : nil
        }
    }
    private static func number(_ code: String) -> Int {
        guard code.hasPrefix("TCACA_code_") else { return -1 }
        let suffix = code.dropFirst(11)
        guard suffix.dropFirst(3).first == "_" else { return -1 }
        return Int(suffix.prefix(3)) ?? -1
    }
    private static func kind(_ code: String, _ subscription: String?) -> Kind {
        switch number(code) {
        case 1, 2, 3, 5, 6, 8, 23, 26, 27, 35, 39, 40, 43: return .planBase
        case 28, 37: return .planBonus
        case 7, 29, 30: return .reward
        case 9, 36, 38: return .topUp
        default: return code == subscription ? .planBase : .reward
        }
    }
    private static let yes = NSNumber(value: true), no = NSNumber(value: false)
    private static func success(_ root: Object) -> Bool {
        guard let number = root["code"] as? NSNumber, number !== yes, number !== no else { return false }
        return number.doubleValue == 0
    }
    private static func zeroIfMissing(_ value: Any?) -> Double? { value == nil || value is NSNull ? 0 : amount(value) }
    private static func amount(_ value: Any?) -> Double? {
        let number: Double?
        if let text = value as? String, text.range(of: #"^\d+(\.\d+)?\z"#, options: .regularExpression) != nil { number = Double(text) }
        else if let n = value as? NSNumber, n !== yes, n !== no { number = n.doubleValue }
        else { return nil }
        return number.flatMap { (0...1e12).contains($0) ? $0 : nil }
    }
    private static func date(_ value: Any?, china: Bool, now: Date, afterLastSecond: Bool = false) -> Double? {
        var seconds: Double?
        if let number = value as? NSNumber { seconds = number.doubleValue / 1000 }
        else if let text = value as? String {
            if text.count == 13 && text.allSatisfy(\.isNumber) { seconds = Double(text).map { $0 / 1000 } }
            else {
                var iso = text.replacingOccurrences(of: " ", with: "T")
                if china && text.count == 19 && text.contains(" ") { iso += "+08:00" }
                seconds = ISO8601DateFormatter().date(from: iso)?.timeIntervalSince1970
            }
        }
        guard let at = seconds.map({ $0 + (afterLastSecond ? 1 : 0) }), at > now.timeIntervalSince1970, at < 4102444800 else { return nil }
        return at
    }
}
