import Foundation

/// One panel aggregate. Counts describe upstream attempts, including retries.
/// Credits have their own sample population and are never monetary amounts.
public struct WorkBuddyMetrics: Codable, Equatable, Sendable {
    let requests: Int64
    var errors: Int64?
    var promptTokens: Int64?
    var completionTokens: Int64?
    var totalTokens: Int64?
    var cacheHitTokens: Int64?
    var cacheMissTokens: Int64?
    var credits: Decimal?
    var creditSamples: Int64?
    var creditTokens: Int64?

    var valid: Bool {
        guard requests >= 0, (errors ?? 0) <= requests, (creditSamples ?? 0) <= requests,
              credits.map({ !$0.isNaN && $0 >= 0 }) ?? true else { return false }
        return [errors, promptTokens, completionTokens, totalTokens, cacheHitTokens,
                cacheMissTokens, creditSamples, creditTokens].allSatisfy { ($0 ?? 0) >= 0 }
    }

    var points: Decimal? { (creditSamples ?? 0) > 0 ? credits : nil }
    var complete: Bool { points != nil && creditSamples == requests }
    var cacheRate: Decimal? {
        guard let hit = cacheHitTokens, let miss = cacheMissTokens else { return nil }
        let total = Decimal(hit) + Decimal(miss)
        return total > 0 ? Decimal(hit) / total : nil
    }
    var sampleNote: String? {
        guard requests > 0, !complete else { return nil }
        guard points != nil, let n = creditSamples else { return "无积分样本" }
        return "积分样本 \(n)/\(requests)"
    }
}

public struct WorkBuddyWindow: Codable, Equatable, Sendable {
    struct Row: Codable, Equatable, Sendable {
        let key: String
        let realm: String?
        let metrics: WorkBuddyMetrics
    }
    let from: Date
    let to: Date
    let totals: WorkBuddyMetrics
    var accounts: [Row]?
    var models: [Row]?
    var partial = false
    var storageWarning = false

    func metrics(uid: String?, realm: String? = nil) -> WorkBuddyMetrics? {
        guard let uid else { return totals }
        guard let row = accounts?.first(where: { $0.key == uid }),
              realm == nil || row.realm == nil || row.realm == realm else { return nil }
        return row.metrics
    }

    var valid: Bool {
        guard from <= to, totals.valid else { return false }
        for rows in [accounts, models].compactMap({ $0 }) {
            var keys = Set<String>()
            for row in rows {
                guard !row.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      keys.insert(row.key).inserted, row.metrics.valid else { return false }
            }
        }
        return true
    }

    /// An older answer or a reset of the recorder cannot erase a measured day.
    func canReplace(_ previous: WorkBuddyWindow?) -> Bool {
        guard let previous, previous.from == from else { return true }
        // The panel sums float64 buckets in map order. Ignore representation noise.
        let previousPoints = previous.totals.points ?? 0
        let tolerance = previousPoints * Decimal(sign: .plus, exponent: -12, significand: 1)
        return to >= previous.to && totals.requests >= previous.totals.requests
            && (totals.creditSamples ?? 0) >= (previous.totals.creditSamples ?? 0)
            && (totals.totalTokens ?? 0) >= (previous.totals.totalTokens ?? 0)
            && (totals.points ?? 0) + tolerance >= previousPoints
    }
}

public struct WorkBuddyReport: Codable, Equatable, Sendable {
    enum Issue: String, Codable, Sendable {
        case denied = "用量访问被拒绝"
        case unsupported = "用量接口未开放"
        case limited = "用量查询限流"
        case invalid = "用量响应不兼容"
        case unavailable = "用量暂不可用"
        case reset = "用量记录回退，请核对面板"
    }
    var today: WorkBuddyWindow?
    var month: WorkBuddyWindow?
    var issue: Issue?
    var retryAfter: TimeInterval?

    var healthMessage: String? {
        if let issue { return (today == nil ? "" : "本月") + issue.rawValue }
        if today?.storageWarning == true || month?.storageWarning == true { return "面板用量保存异常" }
        if today?.partial == true { return "今日用量仅部分覆盖" }
        return nil
    }

    func accountFreshness(hasVerifiedBalance: Bool) -> DataFreshness {
        hasVerifiedBalance && today != nil && healthMessage == nil ? .fresh : .partial
    }
}

public struct WorkBuddyAccountInfo: Codable, Equatable, Sendable {
    let realm: String?
    let authState: String?
    let total: Decimal?
    let expiry: Date?
    let expiring: Decimal?
    let accessExpires: Date?
    let capped: Bool
    let reserveBlocked: Bool
    let dailySpent: Decimal?
    let dailyLimit: Decimal?
}

extension ProviderSnapshot {
    // Monthly coverage belongs to the usage window, even when a cached
    // snapshot reports partial freshness for the aggregate.
    var accountFreshness: DataFreshness {
        guard freshness == .partial, let workBuddy, workBuddy.month?.partial == true else { return freshness }
        return workBuddy.accountFreshness(hasVerifiedBalance: creditMetrics?.available != nil || subAccounts?.isEmpty == true)
    }

    func todayRecord(for provider: ProviderKind, calendar: Calendar) -> DailyUsageRecord? {
        if provider == .workbuddy2api {
            guard let window = workBuddy?.today else { return nil }
            return DailyUsageRecord(accountID: accountID, day: window.from, spend: nil,
                                    workBuddy: window, updatedAt: fetchedAt)
        }
        return DailyUsageRecord(accountID: accountID, day: calendar.startOfDay(for: fetchedAt),
                                spend: todaySpend, modelUsages: modelUsages, agent2api: agent2api?.today,
                                agentAccounts: agent2api?.todayAccounts, updatedAt: fetchedAt)
    }
}

extension RelaySyncData {
    var hasValidPanelUsage: Bool {
        Self.validPanelUsage(accounts: accounts, snapshots: snapshots, records: dailyUsage)
    }

    static func validPanelUsage(accounts: [AccountConfiguration], snapshots: [ProviderSnapshot],
                                records: [DailyUsageRecord]) -> Bool {
        let agents = Set(accounts.filter { $0.providerKind == .agent2api }.map(\.id))
        let gateways = Set(accounts.filter { $0.providerKind == .workbuddy2api }.map(\.id))
        func validWindow(_ window: WorkBuddyWindow?, days: Int, snapshot: ProviderSnapshot) -> Bool {
            guard let window else { return true }
            return window.valid && window.to <= snapshot.fetchedAt &&
                window.to.timeIntervalSince(window.from) < Double(days * 24 + 2) * 3600
        }
        for snapshot in snapshots {
            if agents.contains(snapshot.accountID) {
                guard let report = snapshot.agent2api, report.valid,
                      report.members.allSatisfy({ member in
                          let limit = snapshot.fetchedAt.addingTimeInterval(60)
                          return (member.quota?.sampledAt.map { $0 <= limit } ?? true)
                              && (member.quota?.burn.map { $0.currentAt <= limit } ?? true)
                      }),
                      snapshot.requestCount == report.today.requests, snapshot.balance == nil,
                      snapshot.todaySpend == nil, snapshot.monthSpend == nil, snapshot.creditMetrics == nil,
                      snapshot.subAccounts == nil, snapshot.rate.nativeCurrency == .usd,
                      Agent2APIUsage.validModels(snapshot.modelUsages) else { return false }
            } else if snapshot.agent2api != nil { return false }
            guard gateways.contains(snapshot.accountID) else {
                if snapshot.workBuddy != nil { return false }
                continue
            }
            let children = snapshot.subAccounts ?? []
            guard snapshot.balance == nil, snapshot.todaySpend == nil, snapshot.monthSpend == nil,
                  snapshot.modelUsages == nil, validWindow(snapshot.workBuddy?.today, days: 1, snapshot: snapshot),
                  validWindow(snapshot.workBuddy?.month, days: 31, snapshot: snapshot),
                  children.allSatisfy({ $0.parentAccountID == snapshot.accountID && !$0.externalID.isEmpty &&
                      $0.id == "\(snapshot.accountID.uuidString):\($0.externalID)" }),
                  Set(children.map(\.id)).count == children.count else { return false }
        }
        for record in records {
            if agents.contains(record.accountID) {
                guard record.agent2api?.valid == true, record.spend == nil,
                      Agent2APIUsage.validModels(record.modelUsages),
                      record.agentAccounts?.allSatisfy({ Agent2APIMember.validKey($0.key) && $0.value.valid }) ?? true,
                      record.id == "\(record.accountID.uuidString)-\(Int(record.day.timeIntervalSince1970))" else { return false }
            } else if record.agent2api != nil || record.agentAccounts != nil { return false }
            if gateways.contains(record.accountID) {
                guard let window = record.workBuddy, window.valid, window.from == record.day,
                      window.to.timeIntervalSince(window.from) < 26 * 3600,
                      record.id == "\(record.accountID.uuidString)-\(Int(record.day.timeIntervalSince1970))",
                      record.spend == nil, record.modelUsages == nil else { return false }
            } else if record.workBuddy != nil { return false }
        }
        return true
    }
}
