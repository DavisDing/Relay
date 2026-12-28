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
        (cacheRate.map { (0...1).contains($0) } ?? true) &&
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

public struct Agent2APIReport: Codable, Sendable, Equatable {
    let today: Agent2APIUsage
    let month: Agent2APIUsage
}
