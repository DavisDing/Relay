import Foundation

/// Select by real provider date, never by the chart's abbreviated display label.
public enum DailyModelUsageService {
    public static func trendPoints(accountID: UUID, provider: ProviderKind, records: [DailyUsageRecord],
                                   currency: Currency, now: Date = Date(), calendar: Calendar = .current,
                                   uid: String? = nil, realm: String? = nil) -> [DailySpendPoint] {
        let calendar = BudgetService.calendar(for: provider, fallback: calendar)
        let today = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: -6, to: today),
              let end = calendar.date(byAdding: .day, value: 1, to: today) else { return [] }
        let formatter = DateFormatter()
        formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.dateFormat = "MM/dd"
        let days = Dictionary(records.filter { $0.accountID == accountID && $0.day >= start && $0.day < end }
            .map { (calendar.startOfDay(for: $0.day), $0) }, uniquingKeysWith: { $0.updatedAt > $1.updatedAt ? $0 : $1 })
        return days.values.sorted { $0.day < $1.day }.compactMap { record in
            if provider == .agent2api {
                let tokens: Int64
                if let usage = record.agentUsage(uid: uid), usage.valid {
                    tokens = usage.tokens
                } else if let uid {
                    switch record.missingAgentActivity(for: uid) {
                    case .idle, .zeroTokens: tokens = 0
                    case .unknown: return nil
                    }
                } else { return nil }
                return DailySpendPoint(id: record.id, dateString: formatter.string(from: record.day),
                                       amount: Decimal(tokens), day: record.day)
            }
            if provider == .workbuddy2api {
                guard record.day == calendar.startOfDay(for: record.day),
                      let amount = record.workBuddy?.metrics(uid: uid, realm: realm)?.points else { return nil }
                return DailySpendPoint(id: record.id, dateString: formatter.string(from: record.day), amount: amount, day: record.day)
            }
            guard let spend = record.spend, spend.currency == currency, !spend.amount.isNaN, spend.amount >= 0 else { return nil }
            return DailySpendPoint(id: record.id, dateString: formatter.string(from: record.day), amount: spend.amount, day: record.day)
        }
    }

    /// A partial list never turns missing token counts into zero or wraps on overflow.
    public static func tokenCount(_ models: [ModelUsageSummary]?) -> Int64? {
        guard let models else { return nil }
        var total: Int64 = 0
        for model in models {
            guard let tokens = model.tokenCount, tokens >= 0 else { return nil }
            let sum = total.addingReportingOverflow(tokens)
            guard !sum.overflow else { return nil }
            total = sum.partialValue
        }
        return total
    }

    static func panelWindow(accountID: UUID, day: Date, records: [DailyUsageRecord],
                            calendar: Calendar = .current) -> WorkBuddyWindow? {
        let start = calendar.startOfDay(for: day)
        return records.lazy.filter { $0.accountID == accountID && $0.day == start }
            .max(by: { $0.updatedAt < $1.updatedAt })?.workBuddy
    }

    static func panelModels(_ window: WorkBuddyWindow?) -> [ModelUsageItem]? {
        guard let window else { return nil }
        return window.models?.map { row in
            let metrics = row.metrics
            return ModelUsageItem(id: row.key, modelName: row.key,
                tokens: metrics.totalTokens.map { $0.formatted() } ?? "--", cost: metrics.points,
                currency: nil, percentage: nil, cacheHitRate: metrics.cacheRate,
                tokenCount: metrics.totalTokens, creditMetrics: metrics,
                partial: window.partial || !window.totals.complete || !metrics.complete)
        }
    }

    public static func models(accountID: UUID, provider: ProviderKind, day: Date,
                              records: [DailyUsageRecord],
                              calendar: Calendar = .current) -> [ModelUsageSummary]? {
        guard provider != .workbuddy2api else { return nil }
        let calendar = BudgetService.calendar(for: provider, fallback: calendar)
        return records.lazy.filter { $0.accountID == accountID && calendar.isDate($0.day, inSameDayAs: day) }
            .max(by: { $0.updatedAt < $1.updatedAt })?.modelUsages
    }
}
