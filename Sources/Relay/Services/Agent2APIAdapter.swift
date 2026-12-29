import Foundation
import CryptoKit

/// Read only public status, visible account metadata, cached quotas and reports.
public struct Agent2APIAdapter: ProviderAdapter {
    public let kind: ProviderKind = .agent2api
    private let client: any HTTPClient

    public init(client: any HTTPClient = URLSessionHTTPClient()) { self.client = client }

    public func fetchAccountRate(for account: AccountConfiguration, credential: ProviderCredential) async throws -> AccountRate {
        _ = try ProviderURLNormalizer.gatewayOrigin(from: account.siteOrigin)
        return AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .usd)
    }

    public func validateAccount(_ account: AccountConfiguration, credential: ProviderCredential) async throws {
        let status: PanelStatus = try await get(account, credential: nil, endpoint: .status)
        guard !status.version.isEmpty else { throw ProviderError.incompatibleResponse }
        // Editing a key must verify management access even when no snapshot is requested.
        let check: CountReport = try await get(account, credential: credential,
            query: [URLQueryItem(name: "range", value: "today"), URLQueryItem(name: "view", value: "requestCount")])
        guard check.range == "today", check.overview.requests >= 0 else { throw ProviderError.incompatibleResponse }
    }

    public func fetchSnapshot(for account: AccountConfiguration, credential: ProviderCredential, rate: AccountRate,
                              now: Date, calendar: Calendar) async throws -> ProviderSnapshot {
        let calendar = kind.reportingCalendar(fallback: calendar)
        guard let first = calendar.dateInterval(of: .month, for: now)?.start else { throw ProviderError.incompatibleResponse }
        let today = calendar.startOfDay(for: now)
        let daily = try await summary(account, credential, range: "today", first: today, last: today, calendar: calendar)
        let report = try await summary(account, credential, range: "month", first: first, last: today, calendar: calendar)
        guard let row = daily.days[today] else { throw ProviderError.incompatibleResponse }
        let day = try row.metrics.usage()
        let month = try report.data.overview.usage()
        guard month.requests >= day.requests, month.tokens >= day.tokens else { throw ProviderError.incompatibleResponse }
        let directory: Directory?
        do {
            let result: Directory = try await get(account, credential: credential, endpoint: .accounts)
            directory = result
        } catch ProviderError.forbidden {
            directory = nil
        } catch ProviderError.server(statusCode: 404) {
            directory = nil
        }
        var quotas: AgentQuotaSnapshot?
        var fallback = Agent2APIQuota.State.unavailable
        if directory?.accounts.isEmpty == false {
            do {
                quotas = try await get(account, credential: credential, endpoint: .quota)
            } catch let error as ProviderError {
                switch error {
                case .rateLimited: throw error
                case .forbidden, .unauthorized: fallback = .denied
                case .transport, .server, .incompatibleResponse: break
                default: throw error
                }
            }
            try Task.checkCancellation()
        }
        let breakdown = try makeReport(account.id, credential, day: day, month: month,
            daily: daily.data, monthly: report.data, directory: directory) { id, safe in
                quotas?.quota(for: id, now: now, calendar: calendar, safe: safe) ?? Agent2APIQuota(state: fallback)
            }
        let ids = (directory?.accounts ?? []).map(\.id) + (daily.data.accounts ?? []).map(\.id)
            + (report.data.accounts ?? []).map(\.id)
        let models = try row.models(credential: credential, ids: AccountIDs(ids))
        var capabilities: ProviderCapabilities = [.todayUsage, .monthlyUsage, .requestCount]
        if models != nil { capabilities.insert(.modelUsage) }
        return ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
            requestCount: day.requests, modelUsages: models, capabilities: capabilities,
            freshness: .fresh, fetchedAt: now, rate: rate, agent2api: breakdown)
    }

    public func fetchDailyUsage(for account: AccountConfiguration, credential: ProviderCredential, rate: AccountRate,
                                endingAt: Date, days: Int, calendar: Calendar) async throws -> [DailyUsageRecord] {
        let calendar = kind.reportingCalendar(fallback: calendar)
        let today = calendar.startOfDay(for: endingAt)
        guard (2...30).contains(days),
              let first = calendar.date(byAdding: .day, value: 1 - days, to: today),
              let last = calendar.date(byAdding: .day, value: -1, to: today) else { return [] }
        let report = try await summary(account, credential, range: "custom", first: first, last: last, calendar: calendar)
        let batchIDs = (report.data.accounts ?? []).map(\.id)
        var records: [DailyUsageRecord] = []
        for (date, row) in report.days.sorted(by: { $0.key < $1.key }) {
            let usage = try row.metrics.usage()
            // dailyTrend synthesizes zero rows even for dates outside data retention.
            guard usage.requests > 0 || usage.tokens > 0 else { continue }
            // The accounts array covers the entire query. Only a single-day
            // response can be associated with one point on a child's chart.
            var accounts = report.data.accounts
            if first != last, accounts != nil {
                let single = try await summary(account, credential, range: "custom", first: date, last: date, calendar: calendar)
                guard let measured = single.days[date], measured.metrics.requests == usage.requests,
                      measured.metrics.tokens == usage.tokens else { throw ProviderError.incompatibleResponse }
                accounts = single.data.accounts
            }
            let table = try accountTable(accounts, parent: account.id)
            records.append(DailyUsageRecord(accountID: account.id, day: date, spend: nil,
                modelUsages: try row.models(credential: credential, ids: AccountIDs(batchIDs + (accounts ?? []).map(\.id))),
                agent2api: usage, agentAccounts: table))
        }
        return records
    }

    private func summary(_ account: AccountConfiguration, _ credential: ProviderCredential, range: String,
                         first: Date, last: Date, calendar: Calendar) async throws -> (data: Summary, days: [Date: Day]) {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        let start = formatter.string(from: first)
        let end = formatter.string(from: last)
        var query = [URLQueryItem(name: "range", value: range), URLQueryItem(name: "origin", value: "gateway")]
        if range == "custom" {
            query.append(URLQueryItem(name: "startDate", value: start))
            query.append(URLQueryItem(name: "endDate", value: end))
        }
        let data: Summary = try await get(account, credential: credential, query: query)
        guard data.origin == "gateway", data.range == range, data.startDate == start, data.endDate == end else {
            throw ProviderError.incompatibleResponse
        }
        var days: [Date: Day] = [:]
        for row in data.dailyTrend {
            guard let date = formatter.date(from: row.date), formatter.string(from: date) == row.date,
                  first <= date, date <= last, days[date] == nil else { throw ProviderError.incompatibleResponse }
            days[date] = row
        }
        return (data, days)
    }

    private enum Endpoint: String {
        case status = "/api/panel/status"
        case summary = "/api/stats/summary"
        case accounts = "/api/accounts"
        case quota = "/api/accounts/usage/snapshot"
    }

    private func get<T: Decodable>(_ account: AccountConfiguration, credential: ProviderCredential?,
                                   endpoint: Endpoint = .summary, query: [URLQueryItem] = []) async throws -> T {
        let origin = try ProviderURLNormalizer.gatewayOrigin(from: account.siteOrigin)
        var url = origin.appendingPathComponent(endpoint.rawValue)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let credential {
            let key = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw ProviderError.invalidCredential }
            request.setValue(key, forHTTPHeaderField: "X-API-Key")
        }
        try Task.checkCancellation()
        let (body, response) = try await client.data(for: request)
        try Task.checkCancellation()
        try HTTPResponseValidator.validate(response)
        guard let envelope = try? JSONDecoder().decode(Envelope<T>.self, from: body), envelope.success else {
            throw ProviderError.incompatibleResponse
        }
        return envelope.data
    }

    private struct Envelope<T: Decodable>: Decodable { let success: Bool; let data: T }
    private struct PanelStatus: Decodable { let registered: Bool; let version: String }
    private struct CountReport: Decodable {
        struct Overview: Decodable { let requests: Int64 }
        let range: String
        let overview: Overview
    }
    private struct Summary: Decodable {
        let range, origin, startDate, endDate: String
        let overview: Metrics
        let dailyTrend: [Day]
        let accounts, providers: [Breakdown]?
    }

    // GET /api/accounts returns a snapshot in data, not a bare array.
    // Require accounts so a malformed response cannot clear a known pool.
    private struct Directory: Decodable {
        struct Provider: Decodable {
            let id, label: String?
        }
        let accounts: [DirectoryEntry]
        let providers: [Provider]?
    }

    private struct DirectoryEntry: Decodable {
        let id: String
        let displayName, name, nickname, provider: String?
        let editionLabel, edition: String?
        let enabled, available, needsRelogin: Bool?
    }

    private struct Breakdown: Decodable {
        let id: String
        let label, provider, providerLabel: String?
        let requests, totalTokens: Int64
        let success, unpricedRequests: Int64?
        let costUsd: Decimal?

        func usage() throws -> Agent2APIUsage {
            try Metrics(requests: requests, tokens: totalTokens, success: success, unpricedRequests: unpricedRequests,
                        cacheRate: nil, costUsd: costUsd).usage()
        }
    }

    private func digest(_ id: String, parent: UUID) -> String {
        SHA256.hash(data: Data((parent.uuidString + ":" + id).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func accountTable(_ rows: [Breakdown]?, parent: UUID) throws -> [String: Agent2APIUsage]? {
        guard let rows else { return nil }
        var table: [String: Agent2APIUsage] = [:]
        for row in rows where !row.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let key = digest(row.id, parent: parent)
            guard table[key] == nil else { throw ProviderError.incompatibleResponse }
            table[key] = try row.usage()
        }
        return table
    }

    private struct AccountIDs {
        let values: Set<String>

        init(_ ids: [String]) {
            values = Set(ids.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        }

        func disclosed(in value: String) -> Bool {
            values.contains { value.contains($0) }
        }
    }

    private func makeReport(_ parent: UUID, _ credential: ProviderCredential, day: Agent2APIUsage,
                            month: Agent2APIUsage, daily: Summary, monthly: Summary,
                            directory: Directory?, quota: (String, (String?) -> String?) -> Agent2APIQuota) throws -> Agent2APIReport {
        let secret = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let protected = AccountIDs((directory?.accounts ?? []).map(\.id)
            + (daily.accounts ?? []).map(\.id) + (monthly.accounts ?? []).map(\.id))
        func safe(_ value: String?) -> String? {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.count <= 256, !text.contains(secret), !protected.disclosed(in: text),
                  text.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            return text
        }
        var report = Agent2APIReport(today: day, month: month)
        report.directoryUnavailable = directory == nil
        report.todayAccounts = try accountTable(daily.accounts, parent: parent)
        report.monthAccounts = try accountTable(monthly.accounts, parent: parent)
        var labels: [String: String] = [:]
        for row in monthly.providers ?? [] {
            if let id = safe(row.id) { labels[id] = safe(row.label) }
        }
        if let providers = daily.providers {
            var totals: [String: Agent2APIUsage] = [:]
            for row in providers {
                guard let id = safe(row.id) else { continue }
                guard totals[id] == nil else { throw ProviderError.incompatibleResponse }
                totals[id] = try row.usage()
                labels[id] = safe(row.label) ?? labels[id]
            }
            report.todayProviders = totals
        }
        // The directory also names providers with no activity this month.
        for provider in directory?.providers ?? [] {
            if let id = safe(provider.id), let label = safe(provider.label) { labels[id] = label }
        }
        var entries: [String: DirectoryEntry] = [:]
        var ids: [String] = []
        for entry in directory?.accounts ?? [] {
            guard !entry.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  entries[entry.id] == nil else { throw ProviderError.incompatibleResponse }
            entries[entry.id] = entry
            ids.append(entry.id)
        }
        var activity: [String: Breakdown] = [:]
        for row in (daily.accounts ?? []) + (monthly.accounts ?? []) {
            guard !row.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, activity[row.id] == nil else { continue }
            // Only use report identities as a directory when the list is
            // unavailable. Removed accounts may still contribute to totals.
            if directory == nil { ids.append(row.id) }
            activity[row.id] = row
        }
        report.members = ids.map { id in
            let entry = entries[id], row = activity[id]
            let key = digest(id, parent: parent)
            let provider = safe(entry?.provider) ?? safe(row?.provider) ?? "unknown"
            let title = labels[provider] ?? (provider == row?.provider ? safe(row?.providerLabel) : nil)
                ?? (provider == "unknown" ? "未知渠道" : provider)
            let name = [entry?.displayName, entry?.nickname, entry?.name, row?.label]
                .compactMap { safe($0) }.first ?? "账号 " + String(key.prefix(6))
            return Agent2APIMember(key: key, name: name, provider: provider, providerLabel: title,
                enabled: entry?.enabled, available: entry?.available, needsRelogin: entry?.needsRelogin,
                edition: safe(entry?.editionLabel) ?? safe(entry?.edition),
                quota: entry == nil ? nil : quota(id, safe))
        }
        if directory != nil {
            let visible = Set(report.members.map(\.key))
            report.todayAccounts = report.todayAccounts?.filter { visible.contains($0.key) }
            report.monthAccounts = report.monthAccounts?.filter { visible.contains($0.key) }
        }
        guard report.valid else { throw ProviderError.incompatibleResponse }
        return report
    }

    // The model and daily rows use tokens, while group rows use totalTokens.
    private struct Metrics: Decodable {
        let requests, tokens: Int64
        let success, unpricedRequests: Int64?
        let cacheRate, costUsd: Decimal?

        func usage() throws -> Agent2APIUsage {
            let value = Agent2APIUsage(requests: requests, tokens: tokens, success: success, cacheRate: cacheRate,
                unpricedRequests: unpricedRequests, estimatedUSD: unpricedRequests == 0 ? costUsd : nil)
            guard value.valid else { throw ProviderError.incompatibleResponse }
            return value
        }
    }

    private struct Model: Decodable {
        let name: String
        let metrics: Metrics
        enum CodingKeys: String, CodingKey { case model }
        init(from decoder: Decoder) throws {
            name = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .model)
            metrics = try Metrics(from: decoder)
        }
    }

    private struct Day: Decodable {
        let date: String
        let metrics: Metrics
        let rows: [Model]?
        enum CodingKeys: String, CodingKey { case date, models }
        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            date = try fields.decode(String.self, forKey: .date)
            rows = try fields.decodeIfPresent([Model].self, forKey: .models)
            metrics = try Metrics(from: decoder)
        }

        func models(credential: ProviderCredential, ids: AccountIDs) throws -> [ModelUsageSummary]? {
            guard let rows, !rows.isEmpty || metrics.requests == 0 else { return nil }
            let key = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rows.contains(where: { ids.disclosed(in: $0.name) }) else { return nil }
            let models = try rows.map { row in
                let usage = try row.metrics.usage()
                let name = row.name.isEmpty ? "未知模型" : row.name
                guard !name.contains(key), name.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw ProviderError.incompatibleResponse
                }
                return ModelUsageSummary(modelName: name, tokenCount: usage.tokens, requestCount: usage.requests,
                    spend: usage.estimatedUSD.map { MoneyValue(amount: $0, currency: .usd) })
            }
            guard Agent2APIUsage.validModels(models) else { throw ProviderError.incompatibleResponse }
            return models.sorted(by: ModelUsageSummary.spendDescending)
        }
    }
}
