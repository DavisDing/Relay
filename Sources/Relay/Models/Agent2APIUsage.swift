import Foundation

/// Gateway estimates stay separate from the provider's actual billing fields.
public struct Agent2APIUsage: Codable, Sendable, Equatable {
    let requests: Int64
    let tokens: Int64
    let success: Int64?
    let cacheRate: Decimal?
    let unpricedRequests: Int64?
    let estimatedUSD: Decimal?

    var valid: Bool {
        requests >= 0 && tokens >= 0 &&
        (success.map { (0...requests).contains($0) } ?? true) &&
        // Some upstreams exclude cached tokens from the input denominator.
        (cacheRate.map { $0.isFinite && $0 >= 0 } ?? true) &&
        (unpricedRequests.map { (0...requests).contains($0) } ?? true) &&
        (estimatedUSD.map { unpricedRequests == 0 && MoneyValue.isValidAmount($0) } ?? true)
    }

    var successRate: Decimal? {
        guard let success, requests > 0 else { return nil }
        return Decimal(success) / Decimal(requests)
    }

    static func validModels(_ rows: [ModelUsageSummary]?) -> Bool {
        guard let rows else { return true }
        return Set(rows.map(\.id)).count == rows.count && rows.allSatisfy { row in
            row.id == row.modelName && !row.modelName.isEmpty && row.modelName.count <= 256 &&
            (row.tokenCount ?? -1) >= 0 && (row.requestCount ?? -1) >= 0 &&
            (row.spend.map { $0.currency == .usd && MoneyValue.isValidAmount($0.amount) } ?? true)
        }
    }
}

/// For omitted rows only. A request can fail before routing to an account.
/// A reconciled token total is still meaningful when request counts differ.
enum AgentMissingActivity: Equatable, Sendable {
    case unknown
    case idle
    case zeroTokens(unmatchedRequests: Int64)

    init(total: Agent2APIUsage, rows: [String: Agent2APIUsage]?) {
        guard let rows else {
            self = total.tokens == 0 && total.requests == 0 ? .idle : .unknown
            return
        }
        var tokens = total.tokens
        var requests = total.requests
        for row in rows.values {
            guard row.tokens >= 0, row.requests >= 0, row.tokens <= tokens, row.requests <= requests else {
                self = .unknown
                return
            }
            tokens -= row.tokens
            requests -= row.requests
        }
        if tokens != 0 { self = .unknown }
        else if requests == 0 { self = .idle }
        else { self = .zeroTokens(unmatchedRequests: requests) }
    }
}

public struct Agent2APIReport: Codable, Sendable, Equatable {
    let today: Agent2APIUsage
    let month: Agent2APIUsage
    var members: [Agent2APIMember] = []
    var todayAccounts: [String: Agent2APIUsage]?
    var monthAccounts: [String: Agent2APIUsage]?
    var todayProviders: [String: Agent2APIUsage]?
    var directoryUnavailable = false

    func missingActivity(monthly: Bool) -> AgentMissingActivity {
        AgentMissingActivity(total: monthly ? month : today, rows: monthly ? monthAccounts : todayAccounts)
    }

    var valid: Bool {
        let keys = Set(members.map(\.key))
        return today.valid && month.valid && members.allSatisfy(\.valid) && keys.count == members.count
            && [todayAccounts, monthAccounts].compactMap { $0 }.allSatisfy { table in
                table.allSatisfy { keys.contains($0.key) && $0.value.valid }
            }
            && (todayProviders?.allSatisfy { !$0.key.isEmpty && $0.key.count <= 256 && $0.value.valid } ?? true)
    }
}

/// An account's stable key is a gateway-scoped digest. Never store raw account
/// IDs, complete directory records or per-request data.
struct Agent2APIMember: Codable, Equatable, Sendable {
    let key: String
    let name: String
    let provider: String
    let providerLabel: String
    let enabled: Bool?
    let available: Bool?
    let needsRelogin: Bool?
    var edition: String?
    var quota: Agent2APIQuota?

    var valid: Bool {
        Self.validKey(key) && [name, provider, providerLabel, edition].compactMap { $0 }.allSatisfy(Self.validText)
            && (quota?.valid ?? true)
    }

    static func validText(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 256 && text.rangeOfCharacter(from: .controlCharacters) == nil
    }

    static func validKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// A provider reading is neither a currency balance nor a gateway cost.
struct AgentQuotaAmount: Codable, Equatable, Sendable {
    let value: Decimal
    let unit: String

    var valid: Bool {
        !value.isNaN && value >= 0 && value <= Decimal(Int64.max)
            && (unit.isEmpty || (unit.count <= 32 && Agent2APIMember.validText(unit)))
            && !["%", "％", "percent", "percentage"].contains(unit.lowercased())
    }
}

struct AgentDailyBurn: Codable, Equatable, Sendable {
    let amount: AgentQuotaAmount
    let firstAt: Date
    let currentAt: Date
    let resets: Int

    var valid: Bool {
        amount.valid && resets >= 0 && firstAt.timeIntervalSince1970 > 0 && firstAt <= currentAt
            && currentAt.timeIntervalSince(firstAt) <= 26 * 3600
    }

    func partial(calendar: Calendar) -> Bool {
        resets > 0 || firstAt > calendar.startOfDay(for: currentAt)
    }

    func applies(at now: Date, calendar: Calendar) -> Bool {
        valid && currentAt <= now.addingTimeInterval(60) && calendar.isDate(firstAt, inSameDayAs: now)
            && calendar.isDate(currentAt, inSameDayAs: now)
    }
}

struct Agent2APIQuota: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable {
        case measured, missing, denied, unavailable, failed, stale
    }
    let state: State
    var sampledAt: Date?
    var available: AgentQuotaAmount?
    var unlimited = false
    var frozen: AgentQuotaAmount?
    var dailyUsed: AgentQuotaAmount?
    var burn: AgentDailyBurn?
    var plan: String?
    var nextPackExpiry: Date?

    var valid: Bool {
        guard burn?.valid ?? true else { return false }
        guard state == .measured else { return self == Agent2APIQuota(state: state, burn: burn) }
        guard let sampledAt, sampledAt.timeIntervalSince1970 > 0,
              !unlimited || available == nil,
              nextPackExpiry.map({ $0 > sampledAt }) ?? true,
              plan.map(Agent2APIMember.validText) ?? true else { return false }
        return [available, frozen, dailyUsed].compactMap { $0 }.allSatisfy(\.valid)
    }
}

extension DailyUsageRecord {
    func missingAgentActivity(for key: String) -> AgentMissingActivity {
        guard let agent2api, agentAccounts?[key] == nil else { return .unknown }
        return AgentMissingActivity(total: agent2api, rows: agentAccounts)
    }

    func agentUsage(uid: String?) -> Agent2APIUsage? {
        guard let uid else { return agent2api }
        return agentAccounts?[uid]
    }
}
