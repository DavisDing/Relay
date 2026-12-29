import Foundation

/// GET /api/accounts/usage/snapshot is a cache read. Never follow query jobs,
/// accept lastUsage on an error, or persist the raw provider-specific payload.
struct AgentQuotaSnapshot: Decodable {
    private let rows: [String: [Row]]
    private let burns: [String: Isolated<Burn>]

    private enum CodingKeys: String, CodingKey { case results, dailyBurn }

    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let results = try fields.decode([Isolated<Row>].self, forKey: .results)
        rows = Dictionary(grouping: results.compactMap(\.value), by: \.id)
        burns = (try? fields.decode([String: Isolated<Burn>].self, forKey: .dailyBurn)) ?? [:]
    }

    // Malformed data from one plugin must not suppress other accounts.
    private struct Isolated<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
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
    }

    private struct Reading: Decodable {
        let number: Decimal?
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

    private struct Usage: Decodable {
        struct Subscription: Decodable { let planName: String? }
        let unit: String?
        let unlimited, empty: Bool?
        let totalLeft, available: Reading?
        let quotaSources, windows: Isolated<[Item]>?
        let credits, packages: Isolated<[Isolated<Item>]>?
        let subscription: Isolated<Subscription>?

        var packs: [Item] {
            if let credits = credits?.value, !credits.isEmpty { return credits.compactMap(\.value) }
            return packages?.value?.compactMap(\.value) ?? []
        }

        var scalar: Item? {
            if quotaSources != nil && quotaSources?.value == nil { return nil }
            let sources = (quotaSources?.value ?? []).filter { $0.localOnly != true && $0.localEstimate != true }
            if let account = sources.first(where: { $0.id == "account" }) { return account }
            if !sources.isEmpty { return sources.count == 1 && sources[0].scalar ? sources[0] : nil }
            let primary = (windows?.value ?? []).filter { $0.aside != true }
            return primary.count == 1 && primary[0].scalar ? primary[0] : nil
        }
    }

    private struct Item: Decodable {
        let id, key, unit, group, window: String?
        let remaining, remain, balance, total, used, remainingPercent: Reading?
        let localOnly, localEstimate, aside, unlimited, snapshot, record, daily, rolling: Bool?
        let resetsAt, startAt, grantedAt, expireAt, expiresAt: Int64?

        var scalar: Bool {
            (group ?? "").isEmpty && (window ?? "").isEmpty && remainingPercent == nil
                && (resetsAt ?? 0) <= 0 && rolling != true && localOnly != true && localEstimate != true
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
        guard let matches = rows[id] else { return Agent2APIQuota(state: .missing) }
        guard matches.count == 1 else { return Agent2APIQuota(state: .unavailable) }
        let row = matches[0]
        if row.stale == true { return Agent2APIQuota(state: .stale) }
        if row.error != nil { return Agent2APIQuota(state: .failed) }
        guard let usage = row.usage?.value, let time = date(row.lastSuccessAt ?? row.at),
              time <= now.addingTimeInterval(60) else { return Agent2APIQuota(state: .unavailable) }

        func amount(_ reading: Reading?, _ raw: String?) -> AgentQuotaAmount? {
            guard let value = reading?.number else { return nil }
            let unit = safe(raw) ?? ""
            guard raw == nil || raw == "" || !unit.isEmpty else { return nil }
            let result = AgentQuotaAmount(value: value, unit: unit.lowercased() == "credits" ? "积分" : unit)
            return result.valid ? result : nil
        }

        var quota = Agent2APIQuota(state: .measured, sampledAt: time)
        quota.plan = safe(usage.subscription?.value?.planName)
        guard usage.empty != true else { return quota }
        let snapshots = usage.packs.filter { $0.snapshot == true }
        let available = snapshots.first { $0.key == "available" }
        if usage.unlimited == true {
            quota.unlimited = true
        } else if let left = usage.totalLeft {
            quota.available = amount(left, usage.unit ?? "积分")
        } else if let value = usage.available {
            quota.available = amount(value, usage.unit ?? available?.unit)
        } else if let available {
            quota.available = amount(available.balance, available.unit ?? usage.unit)
        } else if let source = usage.scalar {
            quota.unlimited = source.unlimited == true
            if !quota.unlimited { quota.available = amount(source.remaining ?? source.balance, source.unit ?? usage.unit) }
        }
        if let frozen = snapshots.first(where: { $0.key == "frozen" }) {
            quota.frozen = amount(frozen.balance, frozen.unit ?? usage.unit)
        }
        quota.nextPackExpiry = usage.packs.compactMap { $0.expiry(at: max(now, time)) }.min()
        if calendar.isDate(time, inSameDayAs: now) {
            if let used = snapshots.first(where: { $0.key == "used-today" && $0.daily == true }) {
                quota.dailyUsed = amount(used.used, used.unit)
            }
            if let burn = burns[id]?.value, burn.status == "normal", burn.firstAt <= burn.currentAt,
               let start = date(burn.firstAt), let end = date(burn.currentAt),
               calendar.isDate(start, inSameDayAs: now), calendar.isDate(end, inSameDayAs: now),
               end <= now.addingTimeInterval(60) {
                quota.dailyBurn = amount(burn.used, burn.unit)
            }
        }
        return quota
    }
}

private func date(_ milliseconds: Int64?) -> Date? {
    guard let milliseconds, (1_000_000_000_000...253_402_300_799_999).contains(milliseconds) else { return nil }
    return Date(timeIntervalSince1970: TimeInterval(milliseconds / 1000))
}
