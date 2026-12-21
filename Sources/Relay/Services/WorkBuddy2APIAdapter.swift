import Foundation

/// Read-only subset of workbuddy2api-panel. Never fetch request logs or account exports.
public struct WorkBuddy2APIAdapter: ProviderAdapter {
    public let kind: ProviderKind = .workbuddy2api
    private let client: any HTTPClient

    public init(client: any HTTPClient = URLSessionHTTPClient()) { self.client = client }

    public func fetchAccountRate(for account: AccountConfiguration, credential: ProviderCredential) async throws -> AccountRate {
        try checkCredential(credential)
        _ = try ProviderURLNormalizer.workbuddyOrigin(from: account.siteOrigin)
        return AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .cny,
                           fetchedAt: Date(), expiresAt: nil)
    }

    public func validateAccount(_ account: AccountConfiguration, credential: ProviderCredential) async throws {
        let origin = try ProviderURLNormalizer.workbuddyOrigin(from: account.siteOrigin)
        var request = URLRequest(url: origin.appendingPathComponent("healthz"),
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        let (data, response) = try await client.data(for: request)
        if ![200, 503].contains(response.statusCode) {
            try HTTPResponseValidator.validate(response)
            throw ProviderError.wrongService
        }
        guard let health = try? JSONDecoder().decode(Health.self, from: data),
              health.service == "workbuddy2api" else { throw ProviderError.wrongService }
        _ = try await status(account, credential, at: Date())
    }

    public func fetchSnapshot(for account: AccountConfiguration, credential: ProviderCredential,
                              rate: AccountRate, now: Date, calendar: Calendar) async throws -> ProviderSnapshot {
        let (children, available) = try await status(account, credential, at: now)
        let start = calendar.startOfDay(for: now)
        var report = WorkBuddyReport()
        do {
            report.today = try await usage(account, credential, from: start, to: now)
            if let month = calendar.dateInterval(of: .month, for: now)?.start {
                var monthly = month == start ? report.today : try await usage(account, credential, from: month, to: now)
                monthly?.models = nil
                report.month = monthly
            }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            switch error as? ProviderError {
            case .unauthorized, .forbidden: report.issue = .denied
            case .server(404), .server(501): report.issue = .unsupported
            case .rateLimited(let delay):
                report.issue = .limited
                report.retryAfter = delay
            case .incompatibleResponse: report.issue = .invalid
            default: report.issue = .unavailable
            }
        }
        try Task.checkCancellation()
        var capabilities: ProviderCapabilities = available == nil ? [] : [.creditBalance]
        if report.today != nil { capabilities.formUnion([.requestCount, .todayUsage]) }
        if report.today?.models != nil { capabilities.insert(.modelUsage) }
        if report.month != nil { capabilities.insert(.monthlyUsage) }
        let freshness = report.accountFreshness(hasVerifiedBalance: children.isEmpty || available != nil)
        return ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
            requestCount: report.today?.totals.requests, capabilities: capabilities,
            freshness: freshness, fetchedAt: now, rate: rate,
            creditMetrics: CreditMetrics(available: available, consumedToday: report.today?.totals.points),
            subAccounts: children, workBuddy: report)
    }

    /// The requested period includes its ending day. Normal refresh owns that day.
    public func fetchDailyUsage(for account: AccountConfiguration, credential: ProviderCredential,
                                rate: AccountRate, endingAt: Date, days: Int, calendar: Calendar) async throws -> [DailyUsageRecord] {
        guard days > 1, days <= 30 else { return [] }
        var end = calendar.startOfDay(for: endingAt)
        var records: [DailyUsageRecord] = []
        for _ in 1..<days {
            try Task.checkCancellation()
            guard let day = calendar.date(byAdding: .day, value: -1, to: end) else { throw ProviderError.incompatibleResponse }
            let result = try await usage(account, credential, from: day, to: end.addingTimeInterval(-1))
            // Empty buckets are not proof that an offline day cost zero.
            if result.totals.requests > 0 {
                records.append(DailyUsageRecord(accountID: account.id, day: day, spend: nil, workBuddy: result))
            }
            end = day
        }
        return records
    }

    private func checkCredential(_ credential: ProviderCredential) throws {
        guard !credential.secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderError.invalidCredential
        }
    }

    private func read<T: Decodable>(_ type: T.Type, url: URL, credential: ProviderCredential) async throws -> T {
        try Task.checkCancellation()
        try checkCredential(credential)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.setValue("Bearer \(credential.secret)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")
        let (data, response) = try await client.data(for: request)
        try HTTPResponseValidator.validate(response)
        try Task.checkCancellation()
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do { return try decoder.decode(type, from: data) }
        catch { throw ProviderError.incompatibleResponse }
    }

    private func status(_ account: AccountConfiguration, _ credential: ProviderCredential,
                        at now: Date) async throws -> ([ProviderSubAccountSnapshot], Decimal?) {
        let origin = try ProviderURLNormalizer.workbuddyOrigin(from: account.siteOrigin)
        let status = try await read(Status.self, url: origin.appendingPathComponent("status"), credential: credential)
        var seen = Set<String>()
        let children = try status.accounts.map { entry -> ProviderSubAccountSnapshot in
            guard !entry.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  seen.insert(entry.uid).inserted, (entry.consecutiveFails ?? 0) >= 0 else {
                throw ProviderError.incompatibleResponse
            }
            let name = entry.nickname?.trimmingCharacters(in: .whitespacesAndNewlines)
            let authStates = ["ok", "restricted", "reauth", "disabled", "session_dead", "renew_dead"]
            let authState = entry.authState.flatMap { authStates.contains($0) ? $0 : nil }
            let info = WorkBuddyAccountInfo(realm: entry.realm, authState: authState,
                total: entry.creditsTotal.flatMap { $0 > 0 ? Decimal($0) : nil },
                expiry: Self.date(entry.creditsEarliestExpiry), expiring: entry.creditsEarliestRemaining.flatMap { $0 >= 0 ? Decimal($0) : nil },
                accessExpires: Self.date(entry.accessExpires), capped: entry.dailyCreditCapped == true,
                reserveBlocked: entry.reserveBlocked == true, dailySpent: entry.dailyCreditSpent.flatMap { $0 >= 0 ? $0 : nil },
                dailyLimit: entry.dailyCreditLimit.flatMap { $0 > 0 ? $0 : nil })
            return ProviderSubAccountSnapshot(parentAccountID: account.id, externalID: entry.uid,
                displayName: name?.isEmpty == false ? name! : entry.uid,
                availablePoints: entry.disabled ? 0 : entry.credits.flatMap { $0 >= 0 ? Decimal($0) : nil },
                disabled: entry.disabled, paused: entry.paused == true, cooling: entry.cooling,
                panelInfo: info, consecutiveFailures: entry.consecutiveFails, fetchedAt: now)
        }
        let values = children.compactMap(\.availablePoints)
        let sum = values.reduce(Decimal.zero, +)
        let matches = !children.isEmpty && values.count == children.count && status.credits?.available == sum
        return (children, matches ? sum : nil)
    }

    private static func date(_ value: String?) -> Date? {
        guard let value, !value.hasPrefix("0001-") else { return nil }
        return (try? Date(value, strategy: .iso8601)) ??
            (try? Date(value, strategy: .iso8601.time(includingFractionalSeconds: true)))
    }

    private func usage(_ account: AccountConfiguration, _ credential: ProviderCredential,
                       from: Date, to: Date) async throws -> WorkBuddyWindow {
        let origin = try ProviderURLNormalizer.workbuddyOrigin(from: account.siteOrigin)
        let start = Int64(from.timeIntervalSince1970), end = Int64(to.timeIntervalSince1970)
        let url = origin.appendingPathComponent("panel/api/usage").appending(queryItems: [
            URLQueryItem(name: "from", value: String(start)), URLQueryItem(name: "to", value: String(end))
        ])
        let result = try await read(Usage.self, url: url, credential: credential)
        let formatter = ISO8601DateFormatter()
        guard let lower = formatter.date(from: result.windowFrom), let upper = formatter.date(from: result.windowTo),
              lower == Date(timeIntervalSince1970: Double(start)), upper == Date(timeIntervalSince1970: Double(end)),
              lower <= upper, result.totals.valid else { throw ProviderError.incompatibleResponse }

        // Server bucket labels are local times without offsets. Only bucket starts
        // inside the explicit closed interval contribute. Coarse boundaries can
        // make a Mac-local day incomplete even with a correct echo.
        var partial = !Self.aligned(result.windowFrom, day: false)
        for bucket in result.series ?? [] {
            let daily = bucket.scope == "day"
            let length = daily ? 10 : 13
            guard daily || bucket.scope == "hour", let label = bucket.t, label.count == length,
                  label >= String(result.windowFrom.prefix(length)),
                  label <= String(result.windowTo.prefix(length)) else { partial = true; continue }
            if daily && (!Self.aligned(result.windowFrom, day: true) || !result.windowTo.contains("T23:59:59")) {
                partial = true
            }
        }
        if let since = result.since, !since.isEmpty {
            let first = String(result.windowFrom.prefix(since.count))
            if since > first { partial = true }
        } else if result.totals.requests > 0 { partial = true }
        func dimension(_ input: [UsageRow]?) -> [WorkBuddyWindow.Row]? {
            guard let input else {
                if result.totals.requests > 0 { partial = true }
                return nil
            }
            var seen = Set<String>(), duplicates = Set<String>()
            var rows: [WorkBuddyWindow.Row] = []
            var count = Decimal.zero
            for row in input {
                guard !row.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      row.metrics.valid else { partial = true; continue }
                guard seen.insert(row.key).inserted else { duplicates.insert(row.key); partial = true; continue }
                rows.append(.init(key: row.key, realm: row.realm, metrics: row.metrics))
                count += Decimal(row.metrics.requests)
            }
            if count != Decimal(result.totals.requests) { partial = true }
            rows.removeAll { duplicates.contains($0.key) }
            return rows.isEmpty && result.totals.requests > 0 ? nil : rows
        }
        let accounts = dimension(result.byAccount)
        let models = dimension(result.byModel)
        return WorkBuddyWindow(from: lower, to: upper, totals: result.totals, accounts: accounts,
            models: models, partial: partial, storageWarning: (result.failedFlushes ?? 0) > 0 || result.lastError?.isEmpty == false)
    }

    private static func aligned(_ time: String, day: Bool) -> Bool {
        day ? time.contains("T00:00:00") : time.dropFirst(13).hasPrefix(":00:00")
    }

    private struct Health: Decodable { let service: String }
    private struct Status: Decodable {
        struct Credits: Decodable { let available: Decimal? }
        let credits: Credits?
        let accounts: [Entry]
    }
    private struct Entry: Decodable {
        let uid: String
        let nickname, realm, authState, creditsEarliestExpiry, accessExpires: String?
        let credits, creditsTotal, creditsEarliestRemaining: Int64?
        let disabled, cooling: Bool
        let paused, dailyCreditCapped, reserveBlocked: Bool?
        let dailyCreditSpent, dailyCreditLimit: Decimal?
        let consecutiveFails: Int?
    }
    private struct Usage: Decodable {
        struct Bucket: Decodable { let scope, t: String? }
        let windowFrom, windowTo: String
        let totals: WorkBuddyMetrics
        let byAccount, byModel: [UsageRow]?
        let series: [Bucket]?
        let since, lastError: String?
        let failedFlushes: Int?
    }
    private struct UsageRow: Decodable {
        let key: String
        let realm: String?
        let metrics: WorkBuddyMetrics
        enum CodingKeys: String, CodingKey { case key, realm }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            key = try c.decode(String.self, forKey: .key)
            realm = try c.decodeIfPresent(String.self, forKey: .realm)
            metrics = try WorkBuddyMetrics(from: decoder)
        }
    }
}
