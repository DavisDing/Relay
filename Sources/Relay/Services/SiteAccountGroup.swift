import Foundation

/// Use the selected gateway's full membership, even during search. Provider
/// estimates and gateway traffic never substitute for missing wallet data.
struct AgentDashboardQuota: Sendable {
    let available: AgentQuotaAmount?
    let unlimited: Bool
    let dailyBurn: AgentQuotaAmount?
    let partial: Bool
    let cachedAt: Date?
    let burnCachedAt: Date?
    let mixedUnits: Bool

    init(_ accounts: [AccountModel], channel: Bool = false) {
        func sum(_ values: [AgentQuotaAmount]) -> AgentQuotaAmount? {
            guard let unit = values.first?.unit, !unit.isEmpty, values.allSatisfy({ $0.unit == unit }) else { return nil }
            let result = AgentQuotaAmount(value: values.reduce(Decimal.zero) { $0 + $1.value }, unit: unit)
            return result.valid ? result : nil
        }
        let balances = accounts.compactMap(\.agentBalance)
        let burns = accounts.compactMap(\.agentDailyBurn)
        unlimited = !accounts.isEmpty && accounts.allSatisfy(\.agentUnlimited)
        mixedUnits = Set(balances.map(\.unit)).count > 1
        let unknownGroup = channel && accounts.count > 1 && accounts.contains { $0.agentMember?.provider == "unknown" }
        if accounts.count == 1 {
            available = balances.first
            dailyBurn = burns.first
        } else {
            available = !unknownGroup && balances.count == accounts.count ? sum(balances) : nil
            dailyBurn = !unknownGroup ? sum(burns) : nil
        }
        cachedAt = accounts.compactMap(\.agentCachedAt).min()
        burnCachedAt = accounts.compactMap(\.agentBurnCachedAt).min()
        partial = burns.count < accounts.count || burnCachedAt != nil || accounts.contains(where: \.agentBurnPartial)
    }
}

/// Whole membership is kept separately from filtered rows so searches never
/// change a region's credit balance or the channel's measured traffic.
struct SiteAccountSection: Identifiable, Sendable {
    let id: String
    let title: String
    let accounts: [AccountModel]
    let matches: [AccountModel]

    var warningCount: Int { accounts.filter { $0.status.needsAttention }.count }

    var agentUsage: Agent2APIUsage? { accounts.first?.agentChannelToday }
    var agentBalance: AgentQuotaAmount? { AgentDashboardQuota(accounts, channel: true).available }

    var availablePoints: Decimal? {
        let values = accounts.compactMap(\.availablePoints)
        guard values.count == accounts.count else { return nil }
        let total = values.reduce(Decimal.zero, +)
        return total.isNaN ? nil : total
    }

    var creditUsage: CreditDashboardTotal? {
        let samples = accounts.compactMap(\.todayCreditUsage)
        let values = samples.compactMap(\.value)
        guard !values.isEmpty else { return nil }
        let total = values.reduce(Decimal.zero, +)
        guard !total.isNaN else { return nil }
        let complete = values.count == accounts.count && samples.allSatisfy(\.isComplete)
        return CreditDashboardTotal(value: total, isComplete: complete,
            coverageNote: complete ? nil : "区域积分样本不完整")
    }

    static func descriptor(_ account: AccountModel) -> (key: String, title: String)? {
        guard account.parentAccountID != nil else { return nil }
        if let member = account.agentMember { return (member.provider, member.providerLabel) }
        guard account.kind == .workbuddy2api else { return nil }
        switch account.panelInfo?.realm?.lowercased() {
        case "cn": return ("cn", "国内")
        case "global": return ("global", "国际")
        default: return ("unknown", "未知区域")
        }
    }
}

/// Presentation only: membership follows the provider and canonical origin, never
/// a display name. Paths, queries and credentials are not part of site identity.
public struct SiteAccountGroup: Identifiable, Sendable {
    public let id: String
    public let kind: ProviderKind
    public let address: String
    public let parents: [AccountModel]
    public let accounts: [AccountModel]
    public let matchingAccounts: [AccountModel]

    let sections: [SiteAccountSection]
    var expandable: Bool { accounts.count > 1 }

    public var enabledParentIDs: Set<UUID> {
        Set(parents.filter { $0.isEnabled }.compactMap { UUID(uuidString: $0.id) })
    }
    public var warningCount: Int {
        accounts.filter { $0.status.needsAttention }.count
    }

    public static func groups(
        parents: [AccountModel], dashboardAccounts: [AccountModel],
        configurations: [AccountConfiguration], query: String = "", group: String? = nil
    ) -> [SiteAccountGroup] {
        let visible = AccountOrganizationService.sorted(parents.filter { !$0.isHidden }, configurations: configurations)
        var order: [String] = []
        var buckets: [String: [AccountModel]] = [:]
        for parent in visible {
            let key = identity(for: parent)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(parent)
        }
        return order.compactMap { key in
            guard let members = buckets[key], let first = members.first else { return nil }
            // Multiple keys for the same gateway represent one pool. Choose
            // one complete snapshot rather than combining children from keys.
            var rows = members
            var selected = members
            if first.kind.isGateway {
                let enabled = members.filter(\.isEnabled)
                let latest = enabled.max { ($0.lastUpdated ?? .distantPast) < ($1.lastUpdated ?? .distantPast) }
                if let latest, let id = UUID(uuidString: latest.id) {
                    selected = [latest]
                    rows = selected
                    let children = dashboardAccounts.filter { $0.parentAccountID == id }
                    if !children.isEmpty { rows = children }
                }
            }
            var sections: [SiteAccountSection] = []
            let matches: [AccountModel]
            if let row = rows.first, row.parentAccountID != nil {
                let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
                let buckets = Dictionary(grouping: rows) { SiteAccountSection.descriptor($0)?.key ?? "unknown" }
                let parentMatch = selected.contains {
                    AccountOrganizationService.matches($0, configurations: configurations, query: term, group: group)
                }
                let inGroup = selected.contains {
                    AccountOrganizationService.matches($0, configurations: configurations, query: "", group: group)
                }
                guard inGroup else { return nil }
                for code in buckets.keys.sorted() {
                    guard let children = buckets[code], let child = children.first,
                          let info = SiteAccountSection.descriptor(child) else { continue }
                    let showAll = parentMatch || info.title.localizedCaseInsensitiveContains(term)
                        || code.localizedCaseInsensitiveContains(term)
                    let filtered = showAll ? children : children.filter { $0.name.localizedCaseInsensitiveContains(term) }
                    guard !filtered.isEmpty else { continue }
                    sections.append(SiteAccountSection(id: key + "|" + code, title: info.title,
                                                       accounts: children, matches: filtered))
                }
                matches = sections.flatMap(\.matches)
            } else {
                matches = AccountOrganizationService.filtered(rows, configurations: configurations, query: query, group: group)
            }
            guard !matches.isEmpty else { return nil }
            return SiteAccountGroup(id: key, kind: first.kind, address: displayAddress(for: first),
                                    parents: members, accounts: rows, matchingAccounts: matches, sections: sections)
        }
    }

    public static func identity(for account: AccountModel) -> String {
        guard let origin = normalizedOrigin(account.baseURL) else {
            return account.kind.rawValue + "|invalid:" + account.id
        }
        return account.kind.rawValue + "|" + origin
    }

    public static func displayAddress(for account: AccountModel) -> String {
        guard let origin = normalizedOrigin(account.baseURL), let url = URL(string: origin), let host = url.host else {
            return "站点地址不可用"
        }
        return host + (url.port.map { ":\($0)" } ?? "")
    }

    private static func normalizedOrigin(_ string: String) -> String? {
        guard let input = URLComponents(string: string.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = input.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = input.host?.lowercased(), !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        let defaultPort = scheme == "https" ? 443 : 80
        origin.port = input.port == defaultPort ? nil : input.port
        return origin.string
    }
}
