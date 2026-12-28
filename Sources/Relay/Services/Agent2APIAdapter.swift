import Foundation

/// Only the public panel status and the aggregate management report are read.
public struct Agent2APIAdapter: ProviderAdapter {
    public let kind: ProviderKind = .agent2api
    private let client: any HTTPClient

    public init(client: any HTTPClient = URLSessionHTTPClient()) { self.client = client }

    public func fetchAccountRate(for account: AccountConfiguration, credential: ProviderCredential) async throws -> AccountRate {
        _ = try ProviderURLNormalizer.gatewayOrigin(from: account.siteOrigin)
        return AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .usd)
    }

    public func validateAccount(_ account: AccountConfiguration, credential: ProviderCredential) async throws {
        let status: PanelStatus = try await get(account, credential: nil)
        guard !status.version.isEmpty else { throw ProviderError.incompatibleResponse }
        // Editing a key must verify management access even when no snapshot is requested.
        let check: CountReport = try await get(account, credential: credential,
            query: [URLQueryItem(name: "range", value: "today"), URLQueryItem(name: "view", value: "requestCount")])
        guard check.range == "today", check.overview.requests >= 0 else { throw ProviderError.incompatibleResponse }
    }

    public func fetchSnapshot(for account: AccountConfiguration, credential: ProviderCredential, rate: AccountRate,
                              now: Date, calendar: Calendar) async throws -> ProviderSnapshot {
        guard let first = calendar.dateInterval(of: .month, for: now)?.start else { throw ProviderError.incompatibleResponse }
        let today = calendar.startOfDay(for: now)
        let report = try await summary(account, credential, range: "month", first: first, last: today, calendar: calendar)
        guard let row = report.days[today] else { throw ProviderError.incompatibleResponse }
        let day = try row.metrics.usage()
        let month = try report.overview.usage()
        guard month.requests >= day.requests, month.tokens >= day.tokens else { throw ProviderError.incompatibleResponse }
        let models = try row.models(credential: credential)
        var capabilities: ProviderCapabilities = [.todayUsage, .monthlyUsage, .requestCount]
        if models != nil { capabilities.insert(.modelUsage) }
        return ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
            requestCount: day.requests, modelUsages: models, capabilities: capabilities,
            freshness: .fresh, fetchedAt: now, rate: rate, agent2api: Agent2APIReport(today: day, month: month))
    }

    public func fetchDailyUsage(for account: AccountConfiguration, credential: ProviderCredential, rate: AccountRate,
                                endingAt: Date, days: Int, calendar: Calendar) async throws -> [DailyUsageRecord] {
        let today = calendar.startOfDay(for: endingAt)
        guard (2...30).contains(days),
              let first = calendar.date(byAdding: .day, value: 1 - days, to: today),
              let last = calendar.date(byAdding: .day, value: -1, to: today) else { return [] }
        let report = try await summary(account, credential, range: "custom", first: first, last: last, calendar: calendar)
        return try report.days.sorted { $0.key < $1.key }.compactMap { date, row in
            let usage = try row.metrics.usage()
            // dailyTrend synthesizes zero rows even for dates outside data retention.
            guard usage.requests > 0 || usage.tokens > 0 else { return nil }
            return DailyUsageRecord(accountID: account.id, day: date, spend: nil,
                modelUsages: try row.models(credential: credential), agent2api: usage)
        }
    }

    private func summary(_ account: AccountConfiguration, _ credential: ProviderCredential, range: String,
                         first: Date, last: Date, calendar: Calendar) async throws -> (overview: Metrics, days: [Date: Day]) {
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
        return (data.overview, days)
    }

    private func get<T: Decodable>(_ account: AccountConfiguration, credential: ProviderCredential?,
                                   query: [URLQueryItem] = []) async throws -> T {
        let origin = try ProviderURLNormalizer.gatewayOrigin(from: account.siteOrigin)
        let path = credential == nil ? "/api/panel/status" : "/api/stats/summary"
        var url = origin.appendingPathComponent(path)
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
    }

    // Model and day rows carry metrics at the same level. Never decode source
    // identities, client IPs, key labels or account metadata from the report.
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

        func models(credential: ProviderCredential) throws -> [ModelUsageSummary]? {
            guard let rows, !rows.isEmpty || metrics.requests == 0 else { return nil }
            let key = credential.secret.trimmingCharacters(in: .whitespacesAndNewlines)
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
