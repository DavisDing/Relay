import Foundation

public enum Currency: String, Codable, CaseIterable, Sendable, Hashable {
    case cny = "CNY"
    case usd = "USD"
    
    public var symbol: String {
        switch self {
        case .cny: return "¥"
        case .usd: return "$"
        }
    }
}

public enum ProviderKind: String, Codable, CaseIterable, Sendable, Hashable {
    func reportingCalendar(fallback: Calendar = .current) -> Calendar {
        guard self == .deepseek || self == .agent2api else { return fallback }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = self == .deepseek ? TimeZone(secondsFromGMT: 8 * 3_600)! : fallback.timeZone
        return calendar
    }

    case pipio = "Pipio"
    case deepseek = "DeepSeek"
    case workbuddy2api = "workbuddy2api"
    case agent2api = "Agent2API"
    case custom = "自定义 (OpenAI兼容)"
}

public extension ProviderKind {
    /// User-facing provider name. Keep `rawValue` stable because it is persisted.
    var displayName: String {
        switch self {
        case .workbuddy2api: return "WorkBuddy2API Panel"
        default: return rawValue
        }
    }

    /// Providers with a production adapter in the current release.
    static var supportedCases: [ProviderKind] { [.pipio, .deepseek, .workbuddy2api, .agent2api] }

    var isGateway: Bool { self == .workbuddy2api || self == .agent2api }
}

public enum AccountStatus: Sendable, Equatable {
    case ok
    case inactive(String)
    case warning(String)
    case error(String)
    case retrying(seconds: Int)

    var needsAttention: Bool {
        switch self {
        case .ok, .inactive: return false
        case .warning, .error, .retrying: return true
        }
    }
}

public struct AccountModel: Identifiable, Sendable {
    public let id: String
    public var name: String
    public var kind: ProviderKind
    public var baseURL: String
    public var balance: Decimal?
    public var currency: Currency
    public var todaySpend: Decimal?
    public var monthSpend: Decimal?
    public var status: AccountStatus
    public var lastUpdated: Date?
    public var isEnabled: Bool
    public var isHidden: Bool
    public var lowBalanceThreshold: Decimal?
    public var manualUSDToCNY: Decimal?
    public var quotaPerUnit: Decimal?
    public var siteUSDToCNY: Decimal?
    public var siteRateIsExpired: Bool
    public var availablePoints: Decimal?
    public var todayCreditUsage: CreditDashboardTotal?
    public var consumedPointsToday: Decimal? { todayCreditUsage?.value }
    var showsModelUsage: Bool { !kind.isGateway || parentAccountID == nil }
    var agentMember: Agent2APIMember?
    var agentBalance: AgentQuotaAmount?
    var agentCachedAt: Date?
    var agentDailyBurn: AgentQuotaAmount?
    var agentBurnCachedAt: Date?
    var agentBurnPartial = false
    var agentUnlimited = false
    var agentToday: Agent2APIUsage?
    var agentChannelToday: Agent2APIUsage?
    public var earnedPointsToday: Decimal?
    public var parentAccountID: UUID?
    public var externalID: String?
    public var disabled: Bool
    public var panelInfo: WorkBuddyAccountInfo?
    public var paused: Bool
    public var cooling: Bool
    public var consecutiveFailures: Int?
    
    public init(id: String = UUID().uuidString,
                name: String,
                kind: ProviderKind,
                baseURL: String,
                balance: Decimal?,
                currency: Currency,
                todaySpend: Decimal? = nil,
                monthSpend: Decimal? = nil,
                status: AccountStatus = .ok,
                lastUpdated: Date? = Date(),
                isEnabled: Bool = true,
                isHidden: Bool = false,
                lowBalanceThreshold: Decimal? = nil,
                manualUSDToCNY: Decimal? = nil,
                quotaPerUnit: Decimal? = nil,
                siteUSDToCNY: Decimal? = nil,
                siteRateIsExpired: Bool = false,
                availablePoints: Decimal? = nil,
                todayCreditUsage: CreditDashboardTotal? = nil,
                earnedPointsToday: Decimal? = nil,
                parentAccountID: UUID? = nil,
                externalID: String? = nil,
                disabled: Bool = false,
                panelInfo: WorkBuddyAccountInfo? = nil,
                paused: Bool = false,
                cooling: Bool = false,
                consecutiveFailures: Int? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.baseURL = baseURL
        self.balance = balance
        self.currency = currency
        self.todaySpend = todaySpend
        self.monthSpend = monthSpend
        self.status = status
        self.lastUpdated = lastUpdated
        self.isEnabled = isEnabled
        self.isHidden = isHidden
        self.lowBalanceThreshold = lowBalanceThreshold
        self.manualUSDToCNY = manualUSDToCNY
        self.quotaPerUnit = quotaPerUnit
        self.siteUSDToCNY = siteUSDToCNY
        self.siteRateIsExpired = siteRateIsExpired
        self.availablePoints = availablePoints
        self.todayCreditUsage = todayCreditUsage
        self.earnedPointsToday = earnedPointsToday
        self.parentAccountID = parentAccountID
        self.externalID = externalID
        self.disabled = disabled
        self.panelInfo = panelInfo
        self.paused = paused
        self.cooling = cooling
        self.consecutiveFailures = consecutiveFailures
    }
}

/// Current detail-page values derived from the shared store, not an opening-time copy.
public struct AccountDetailData: Sendable {
    public let account: AccountModel
    public let spendPoints: [DailySpendPoint]
    public let modelUsages: [ModelUsageItem]
    public let deepSeekUsageReport: DeepSeekUsageReport?
}

/// Absence means removal only after a successful repository read.
public enum AccountDetailState: Sendable {
    case available(AccountDetailData)
    case unavailable(AccountDetailData?, message: String)
    case removed

    public var data: AccountDetailData? {
        switch self {
        case .available(let data): return data
        case .unavailable(let data, _): return data
        case .removed: return nil
        }
    }

    public var errorMessage: String? {
        if case .unavailable(_, let message) = self { return message }
        return nil
    }
}

public struct DailySpendPoint: Identifiable, Sendable {
    public let id: String
    public let dateString: String
    public let amount: Decimal
    public let day: Date?
    
    public init(id: String = UUID().uuidString, dateString: String, amount: Decimal, day: Date? = nil) {
        self.id = id
        self.dateString = dateString
        self.amount = amount
        self.day = day
    }
}

public struct ModelUsageItem: Identifiable, Sendable {
    public let id: String
    public let modelName: String
    public let tokens: String
    public let tokenCount: Int64?
    public let requestCount: Int64?
    public let cost: Decimal?
    public let currency: Currency?
    public let creditMetrics: WorkBuddyMetrics?
    public let partial: Bool
    public let percentage: Double?
    public let cacheHitRate: Decimal?
    
    public init(id: String = UUID().uuidString,
                modelName: String,
                tokens: String,
                cost: Decimal?,
                currency: Currency?,
                percentage: Double?,
                cacheHitRate: Decimal? = nil,
                tokenCount: Int64? = nil, requestCount: Int64? = nil, creditMetrics: WorkBuddyMetrics? = nil, partial: Bool = false) {
        self.creditMetrics = creditMetrics
        self.partial = partial
        self.id = id
        self.modelName = modelName
        self.tokens = tokens
        self.tokenCount = tokenCount
        self.requestCount = requestCount
        self.cost = cost
        self.currency = currency
        self.percentage = percentage
        self.cacheHitRate = cacheHitRate
    }
}

extension ModelUsageItem {
    static func items(from summaries: [ModelUsageSummary], currency: Currency) -> [ModelUsageItem] {
        let complete = summaries.allSatisfy { $0.spend?.currency == currency }
        let total = summaries.reduce(Decimal.zero) { $0 + ($1.spend?.amount ?? .zero) }
        return summaries.sorted(by: ModelUsageSummary.spendDescending).map { summary in
            let cost = summary.spend?.amount
            return ModelUsageItem(
                id: summary.id, modelName: summary.modelName,
                tokens: summary.tokenCount.map { $0.formatted() } ?? "--",
                cost: cost, currency: summary.spend?.currency ?? currency,
                percentage: complete && total > 0 ? cost.map { NSDecimalNumber(decimal: $0 / total).doubleValue } : nil,
                cacheHitRate: summary.cacheHitRate,
                tokenCount: summary.tokenCount, requestCount: summary.requestCount
            )
        }
    }
}

public enum AppearanceMode: String, Codable, CaseIterable, Sendable {
    case followSystem = "跟随系统"
    case light = "浅色磨砂"
    case dark = "深色磨砂"
}
