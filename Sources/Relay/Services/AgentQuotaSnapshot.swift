import Foundation

/// GET /api/accounts/usage/snapshot is a cache read. Never follow query jobs,
/// accept lastUsage on an error, or persist the raw provider-specific payload.
struct AgentQuotaSnapshot: Decodable {
    private let rows: [String: [ResultRow]]
    private let burns: [String: Isolated<Burn>]

    private enum CodingKeys: String, CodingKey { case results, dailyBurn }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let results = try fields.decode([ResultRow].self, forKey: .results)
        var identified: [String: [ResultRow]] = [:]
        for row in results {
            if let id = row.id { identified[id, default: []].append(row) }
        }
        rows = identified
        burns = (try? fields.decode([String: Isolated<Burn>].self, forKey: .dailyBurn)) ?? [:]
    }

    // Malformed data from one plugin must not suppress other accounts.
    private struct Isolated<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }

    private struct ResultRow: Decodable {
        let id: String?
        let value: Row?

        init(from decoder: Decoder) {
            id = try? Identifier(from: decoder).id
            value = try? Row(from: decoder)
        }

        private struct Identifier: Decodable { let id: String }
    }

    private struct Row: Decodable {
        let id: String
        let usage: Isolated<Usage>?
        let error: String?
        let stale: Bool?
        let lastSuccessAt, at: Int64?
    }

    private struct Burn: Decodable {
        let status, unit: String
        let used: Reading
        let firstAt, currentAt: Int64
        let resets: Int?
    }

    private struct Reading: Decodable {
        let number: Decimal?
        init(number: Decimal?) { self.number = number }
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let number = try? value.decode(Decimal.self) {
                self.number = number
            } else if let raw = try? value.decode(String.self) {
                let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                number = text.count <= 64 && text.range(of: #"^-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?$"#,
                    options: .regularExpression) != nil ? Decimal(string: text, locale: Locale(identifier: "en_US_POSIX")) : nil
            } else {
                number = nil
            }
        }
    }

    private struct ItemSlot: Decodable {
        let value: Item?
        let malformedObject: Bool

        init(from decoder: Decoder) {
            value = try? Item(from: decoder)
            malformedObject = value == nil && (try? decoder.container(keyedBy: ItemKey.self)) != nil
        }

        private enum ItemKey: String, CodingKey { case id }
    }

    private struct Usage: Decodable {
        struct Subscription: Decodable { let planName: String? }
        let unit: String?
        let unlimited, empty: Bool?
        let totalLeft, available: Reading?
        let quotaSources, windows: Isolated<[ItemSlot]>?

        private enum CodingKeys: String, CodingKey {
            case unit, unlimited, empty, totalLeft, available, quotaSources, windows, credits, packages, subscription
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            unit = try fields.decodeIfPresent(String.self, forKey: .unit)
            unlimited = try fields.decodeIfPresent(Bool.self, forKey: .unlimited)
            empty = try fields.decodeIfPresent(Bool.self, forKey: .empty)
            // A present null is an explicit unknown, distinct from an omitted field.
            totalLeft = fields.contains(.totalLeft) ? (try fields.decodeIfPresent(Reading.self, forKey: .totalLeft) ?? Reading(number: nil)) : nil
            available = fields.contains(.available) ? (try fields.decodeIfPresent(Reading.self, forKey: .available) ?? Reading(number: nil)) : nil
            quotaSources = try fields.decodeIfPresent(Isolated<[ItemSlot]>.self, forKey: .quotaSources)
            windows = try fields.decodeIfPresent(Isolated<[ItemSlot]>.self, forKey: .windows)
            credits = try fields.decodeIfPresent(Isolated<[Isolated<Item>]>.self, forKey: .credits)
            packages = try fields.decodeIfPresent(Isolated<[Isolated<Item>]>.self, forKey: .packages)
            subscription = try fields.decodeIfPresent(Isolated<Subscription>.self, forKey: .subscription)
        }
        let credits, packages: Isolated<[Isolated<Item>]>?
        let subscription: Isolated<Subscription>?

        var packs: [Item] {
            if let credits = credits?.value, !credits.isEmpty { return credits.compactMap(\.value) }
            return packages?.value?.compactMap(\.value) ?? []
        }

        var scalar: (item: Item, window: Bool)? {
            if quotaSources != nil && quotaSources?.value == nil { return nil }
            let sources = (quotaSources?.value ?? []).compactMap(\.value).filter { $0.localOnly != true && $0.localEstimate != true }
            if quotaSources?.value?.contains(where: \.malformedObject) == true { return nil }
            if let account = sources.first(where: { $0.id == "account" }) { return (account, false) }
            if !sources.isEmpty { return sources.count == 1 && (sources[0].unlimited == true || !sources[0].isRolling) ? (sources[0], false) : nil }
            if windows?.value?.contains(where: \.malformedObject) == true { return nil }
            let primary = (windows?.value ?? []).compactMap(\.value).filter { $0.aside != true }
            return primary.count == 1 && primary[0].scalar ? (primary[0], true) : nil
        }
    }

    private struct Item: Decodable {
        let id, key, unit, group, window: String?
        let remaining, remain, balance, total, used, remainingPercent: Reading?
        let localOnly, localEstimate, aside, unlimited, snapshot, record, daily, rolling: Bool?
        let resetsAt, startAt, grantedAt, expireAt, expiresAt: Int64?

        var isRolling: Bool { (resetsAt ?? 0) > 0 || rolling == true }

        var scalar: Bool {
            (group ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && (window ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && remainingPercent?.number == nil
                && !isRolling && localOnly != true && localEstimate != true
        }

        func expiry(at now: Date) -> Date? {
            guard snapshot != true, record != true, daily != true, rolling != true, unlimited != true,
                  total?.number != -1, let end = date(expireAt ?? expiresAt), end > now,
                  (date(startAt ?? grantedAt) ?? .distantPast) <= now else { return nil }
            if let left = (remain ?? remaining ?? balance)?.number { return left > 0 ? end : nil }
            if let used = used?.number, let total = total?.number, used >= total { return nil }
            return (remainingPercent?.number ?? 100) > 0 ? end : nil
        }
    }

    func quota(for id: String, now: Date, calendar: Calendar, safe: (String?) -> String?) -> Agent2APIQuota {
        func unit(_ raw: String?) -> String? {
            let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }

        func amount(_ reading: Reading?, _ raw: String?) -> AgentQuotaAmount? {
            guard let value = reading?.number else { return nil }
            let label = safe(unit(raw)) ?? ""
            guard unit(raw) == nil || !label.isEmpty else { return nil }
            let result = AgentQuotaAmount(value: value, unit: label.lowercased() == "credits" ? "积分" : label)
            return result.valid ? result : nil
        }

        var burn: AgentDailyBurn?
        if let row = burns[id]?.value, row.status == "normal", let used = amount(row.used, row.unit),
           let start = date(row.firstAt), let end = date(row.currentAt) {
            let sample = AgentDailyBurn(amount: used, firstAt: start, currentAt: end, resets: row.resets ?? 0)
            if sample.applies(at: now, calendar: calendar) { burn = sample }
        }
        guard let matches = rows[id] else { return Agent2APIQuota(state: .missing, burn: burn) }
        guard matches.count == 1, let row = matches[0].value else { return Agent2APIQuota(state: .unavailable) }
        if row.stale == true { return Agent2APIQuota(state: .stale, burn: burn) }
        if row.error != nil { return Agent2APIQuota(state: .failed, burn: burn) }
        guard let usage = row.usage?.value, let time = date(row.lastSuccessAt ?? row.at),
              time <= now.addingTimeInterval(60) else { return Agent2APIQuota(state: .unavailable, burn: burn) }

        var quota = Agent2APIQuota(state: .measured, sampledAt: time, burn: burn)
        quota.plan = safe(usage.subscription?.value?.planName)
        guard usage.empty != true else { return quota }
        let snapshots = usage.packs.filter { $0.snapshot == true }
        if usage.unlimited == true {
            quota.unlimited = true
        } else if let left = usage.totalLeft {
            quota.available = amount(left, unit(usage.unit) ?? "积分")
        } else if let value = usage.available {
            quota.available = amount(value, usage.unit)
        } else if let source = usage.scalar {
            let item = source.item
            let label = unit(item.unit) ?? unit(usage.unit)
            let percentUnits = ["%", "％", "percent", "percentage"]
            if !percentUnits.contains(unit(usage.unit)?.lowercased() ?? ""),
               !percentUnits.contains(label?.lowercased() ?? "") {
                quota.unlimited = item.unlimited == true
                if !quota.unlimited {
                    let reading = source.window && item.remaining?.number == nil ? item.balance : item.remaining
                    quota.available = amount(reading, label)
                }
            }
        }
        if let frozen = snapshots.first(where: { $0.key == "frozen" }) {
            quota.frozen = amount(frozen.balance, unit(frozen.unit) ?? usage.unit)
        }
        quota.nextPackExpiry = usage.packs.compactMap { $0.expiry(at: max(now, time)) }.min()
        if calendar.isDate(time, inSameDayAs: now) {
            if let used = snapshots.first(where: { $0.key == "used-today" && $0.daily == true }) {
                quota.dailyUsed = amount(used.used, used.unit)
            }
        }
        return quota
    }
}

private func date(_ milliseconds: Int64?) -> Date? {
    guard let milliseconds, (1_000_000_000_000...253_402_300_799_999).contains(milliseconds) else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(milliseconds) / 1000)
}
