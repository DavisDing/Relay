import AppKit
import SwiftUI

/// Site-first dashboard. Only actual local snapshots and provider capabilities
/// are shown; expansion is ephemeral and never changes account configuration.
public struct MainPopoverView: View {
    @ObservedObject private var store: RelayStore
    @AppStorage("appearanceMode") private var appearanceMode: AppearanceMode = .followSystem
    @AppStorage("homeAmountsHidden") private var homeAmountsHidden = false
    @State private var expandedSites = Set<String>()
    @State private var expandedSections = Set<String>()
    @State private var highlightedAccountID: String?
    @State private var showSearch = false
    @State private var accountSearch = ""
    @State private var accountGroup: String?
    @State private var showConsumptionOverview = false
    @State private var showStorageRecovery = false
    @State private var accountPendingDeletion: AccountModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let onPresentAddAccount: () -> Void
    private let onPresentSettings: () -> Void
    private let onPresentAccountManagement: (() -> Void)?
    private let onPresentDetail: (AccountModel) -> Void
    private let onPresentEdit: (AccountModel) -> Void
    private let onPresentConsumptionOverview: (() -> Void)?

    public init(
        store: RelayStore,
        initialGlobalShortcutConfiguration: GlobalShortcutConfiguration = GlobalShortcutConfigurationStore.load(),
        onApplyGlobalShortcut: ((GlobalShortcutConfiguration) -> GlobalShortcutRegistrationOutcome)? = nil,
        onPresentAddAccount: @escaping () -> Void = {},
        onPresentSettings: @escaping () -> Void = {},
        onPresentDetail: @escaping (AccountModel) -> Void = { _ in },
        onPresentEdit: @escaping (AccountModel) -> Void = { _ in },
        onPresentConsumptionOverview: (() -> Void)? = nil,
        onPresentAccountManagement: (() -> Void)? = nil
    ) {
        self.store = store
        self.onPresentAddAccount = onPresentAddAccount
        self.onPresentSettings = onPresentSettings
        self.onPresentAccountManagement = onPresentAccountManagement
        self.onPresentDetail = onPresentDetail
        self.onPresentEdit = onPresentEdit
        self.onPresentConsumptionOverview = onPresentConsumptionOverview
    }

    private var visibleParents: [AccountModel] { store.accounts.filter { !$0.isHidden } }
    private var sites: [SiteAccountGroup] {
        SiteAccountGroup.groups(parents: store.accounts, dashboardAccounts: store.dashboardAccounts,
            configurations: store.accountConfigurations, query: accountSearch, group: accountGroup)
    }
    private func amount(_ text: String) -> String { homeAmountsHidden ? "••••" : text }
    private func money(_ value: Decimal?, currency: Currency) -> String {
        amount(value.map { RelayNumberFormatter.money($0, currency: currency) } ?? "—")
    }
    private func compactMoney(_ value: Decimal?, currency: Currency) -> String {
        amount(value.map { RelayNumberFormatter.compactMoney($0, currency: currency) } ?? "—")
    }

    public var body: some View {
        VStack(spacing: 0) {
            header
            if !store.storageAvailability.isAvailable { storageState }
            else if store.accounts.isEmpty { emptyState(hidden: false) }
            else if visibleParents.isEmpty { emptyState(hidden: true) }
            else { dashboard }
            footer
        }
        .frame(width: RelayVisualStyle.panelWidth, height: RelayVisualStyle.panelHeight)
        .relayPanelSurface()
        .preferredColorScheme(RelayVisualStyle.preferredColorScheme(for: appearanceMode))
        .onChange(of: accountSearch) { _, _ in expandMatchingSites() }
        .onChange(of: accountGroup) { _, _ in expandMatchingSites() }
        .onChange(of: store.snapshots.map(\.fetchedAt)) { _, _ in expandMatchingSites() }
        .sheet(isPresented: $showConsumptionOverview) {
            ConsumptionOverviewView(store: store, onClose: { showConsumptionOverview = false })
        }
        .sheet(isPresented: $showStorageRecovery) {
            StorageRecoveryView(store: store, onClose: { showStorageRecovery = false })
        }
        .alert("确认删除账户？", isPresented: Binding(
            get: { accountPendingDeletion != nil }, set: { if !$0 { accountPendingDeletion = nil } }
        )) {
            Button("取消", role: .cancel) { accountPendingDeletion = nil }
            Button("删除", role: .destructive) {
                guard let account = accountPendingDeletion, let id = UUID(uuidString: account.id) else { return }
                accountPendingDeletion = nil
                Task { await store.deleteAccount(id: id) }
            }
        } message: {
            Text("将删除本机账户数据和凭据。已启用同步时，删除标记也会同步到其他设备。")
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            Image(systemName: "bolt.fill").font(.system(size: 16))
            Text("Relay").font(.system(size: 16, weight: .semibold))
                .contextMenu {
                    Button("设置…", action: onPresentSettings)
                    Divider()
                    Button("退出 Relay", role: .destructive) { NSApplication.shared.terminate(nil) }
                }
            Spacer()
            Button { homeAmountsHidden.toggle() } label: {
                Image(systemName: homeAmountsHidden ? "eye.slash" : "eye")
            }
            .buttonStyle(RelayCircularIconButtonStyle(isSelected: homeAmountsHidden))
            .accessibilityLabel(homeAmountsHidden ? "显示首页金额与积分" : "隐藏首页金额与积分")
            .help(homeAmountsHidden ? "显示首页金额与积分" : "隐藏首页金额与积分")
            Button(action: onPresentSettings) { Image(systemName: "gearshape") }
                .buttonStyle(RelayCircularIconButtonStyle())
                .help("设置").accessibilityLabel("设置")
        }
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 10)
    }

    private var dashboard: some View {
        let results = sites
        let origins = Dictionary(grouping: visibleParents, by: \.kind).mapValues { Set($0.map(SiteAccountGroup.identity)) }
        return VStack(spacing: 0) {
            if visibleParents.contains(where: { !$0.kind.isGateway }) { spendingSummary }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    if let error = store.globalErrorMessage ?? store.syncErrorMessage {
                        Label(error, systemImage: "exclamationmark.triangle")
                            .font(.system(size: 11)).foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    siteToolbar(results)
                    ForEach(Array(store.gatewayNotices.enumerated()), id: \.offset) { _, notice in
                        Label(notice, systemImage: "info.circle")
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if showSearch { RelaySearchField(text: $accountSearch) }
                    if let accountGroup {
                        HStack {
                            Text("分组：" + accountGroup).font(.system(size: 11)).foregroundStyle(.secondary)
                            Button("清除") { self.accountGroup = nil }.buttonStyle(RelayTextButtonStyle())
                        }
                    }
                    if results.isEmpty {
                        Text("没有匹配的站点或账户").font(.callout).foregroundStyle(.secondary)
                        Button("清除筛选") { accountSearch = ""; accountGroup = nil }
                            .buttonStyle(RelayTextButtonStyle())
                    }
                    LazyVStack(spacing: 2) {
                        ForEach(results) { site in
                            siteGroup(site, showAddress: (origins[site.kind]?.count ?? 0) > 1)
                        }
                    }
                }
                .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 6)
            }
        }
    }

    private var spendingSummary: some View {
        let total = store.todaySpendTotalCNY
        let todaySpend = total.isComplete ? total.value?.amount : nil
        return Button {
            if let onPresentConsumptionOverview { onPresentConsumptionOverview() }
            else { showConsumptionOverview = true }
        } label: {
            HStack(alignment: .center, spacing: 0) {
                VStack(spacing: 7) {
                    Text("今日消费").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        if todaySpend != nil && !homeAmountsHidden {
                            Text(store.settings.baseCurrency.symbol)
                                .font(.system(size: 18)).foregroundStyle(.secondary)
                        }
                        Text(amount(todaySpend.map(RelayNumberFormatter.decimal) ?? "—"))
                            .font(RelayVisualStyle.amountFont)
                    }
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    Text(todaySpend == nil ? "消费数据不完整，暂不合计"
                         : "\(visibleParents.filter { $0.isEnabled && !$0.kind.isGateway }.count) 个计费账户 · \(store.settings.baseCurrency.rawValue)")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 6) {
                    if !homeAmountsHidden {
                        RelaySpendSparkline(values: store.dashboardSpendTrend)
                            .frame(height: 42)
                        Text("近 7 日").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity)
            }
            .padding(.vertical, 10)
            .overlay(alignment: .trailing) {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary).padding(.trailing, 8).accessibilityHidden(true)
            }
        }
        .buttonStyle(RelayCardButtonStyle())
        .relayContentSurface()
        .accessibilityLabel("今日消费")
        .accessibilityValue(homeAmountsHidden ? "已隐藏" : todaySpend == nil ? "数据不完整，暂不合计" : money(todaySpend, currency: store.settings.baseCurrency))
        .accessibilityHint("打开当日与月度消费总览")
        .padding(.horizontal, 12).padding(.bottom, 4)
    }

    private func siteToolbar(_ sites: [SiteAccountGroup]) -> some View {
        HStack(spacing: 8) {
            Text("\(sites.count) 个站点").font(RelayVisualStyle.sectionFont).accessibilityAddTraits(.isHeader)
            Text("\(sites.reduce(0) { $0 + $1.matchingAccounts.count }) 个账户")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 0)
            Text(sites.contains { $0.kind == .agent2api } ? "余额 / 用量" : "余额 / 积分")
                .font(.caption2).foregroundStyle(.secondary)
            Button {
                withAnimation(reduceMotion ? nil : RelayVisualStyle.disclosureAnimation) {
                    showSearch.toggle()
                    if !showSearch { accountSearch = "" }
                }
            } label: { Image(systemName: "magnifyingglass") }
            .buttonStyle(RelayCircularIconButtonStyle(isSelected: showSearch))
            .accessibilityLabel(showSearch ? "收起搜索" : "搜索站点与账户")
            let groups = AccountOrganizationService.groups(in: store.accountConfigurations)
            if !groups.isEmpty {
                Menu {
                    Button("全部分组") { accountGroup = nil }
                    ForEach(groups, id: \.self) { group in
                        Button { accountGroup = group } label: {
                            if accountGroup == group { Label(group, systemImage: "checkmark") }
                            else { Text(group) }
                        }
                    }
                } label: { Image(systemName: "line.3.horizontal.decrease.circle") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 24)
                .accessibilityLabel(accountGroup.map { "筛选分组，当前：" + $0 } ?? "筛选分组")
            }
        }
        .padding(.horizontal, 8)
    }

    private func siteGroup(_ site: SiteAccountGroup, showAddress: Bool) -> some View {
        let expanded = site.expandable && expandedSites.contains(site.id)
        let title = site.kind.isGateway && site.parents.count == 1 ? site.parents[0].name
            : showAddress ? site.address : site.kind.displayName
        let usage = site.kind == .workbuddy2api ? store.creditTotal(accountIDs: site.enabledParentIDs, consumed: true) : nil
        let consumption = siteConsumption(site, usage: usage)
        let subtitle = !site.expandable && !site.sections.isEmpty
            ? site.sections[0].title + " · " + consumption
            : consumption + " · \(site.accounts.count) 个账户"
        let coverage = coverageSuffix(usage)
        let (balance, fullBalance) = siteValues(site)
        let quota = site.expandable ? nil : site.accounts.first?.agentBalance
        return VStack(spacing: 0) {
            HStack(spacing: 3) {
                Button {
                    if !site.expandable, let account = site.matchingAccounts.first { onPresentDetail(account) }
                    else {
                        withAnimation(reduceMotion ? nil : RelayVisualStyle.disclosureAnimation) {
                            if !expandedSites.insert(site.id).inserted { expandedSites.remove(site.id) }
                        }
                    }
                } label: {
                    HStack(spacing: 11) {
                        RelayProviderIcon(kind: site.kind, size: 28)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                            Text(subtitle)
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.9)
                        }
                        Spacer(minLength: 6)
                        valueWithQuota(balance, quota: quota).font(.body.weight(.medium))
                            .foregroundStyle(.primary).monospacedDigit()
                            .lineLimit(1).minimumScaleFactor(0.75)
                            .layoutPriority(1)
                            .help(fullBalance + quotaSuffix(quota))
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .padding(.horizontal, 10).padding(.vertical, 9)
                }
                .buttonStyle(RelayCardButtonStyle())
                .help(site.kind.displayName + " · " + site.address + coverage)
                .accessibilityLabel("\(site.kind.displayName)，\(site.address)，\(site.accounts.count) 个账户，\(consumption)\(coverage)，\(valueLabel(site.kind)) \(fullBalance)\(quotaSuffix(quota))")
                .accessibilityValue(!site.expandable ? "" : expanded ? "已展开" : "已折叠")
                .accessibilityHint(!site.expandable ? "打开账户详情" : "展开或收起此站点的账户")
            }
            .contextMenu {
                if site.kind.isGateway, site.expandable {
                    ForEach(site.parents) { parent in
                        Button("查看网关详情 · " + parent.name) { onPresentDetail(parent) }
                    }
                }
                if !site.expandable, let account = site.matchingAccounts.first { accountActions(account) }
            }
            if expanded {
                Divider().padding(.leading, 46).padding(.trailing, 10).opacity(0.5)
                VStack(spacing: 2) {
                    if site.sections.isEmpty {
                        ForEach(site.matchingAccounts) { account in accountRow(account) }
                    } else {
                        ForEach(site.sections) { section in gatewaySection(section, kind: site.kind) }
                    }
                }
                .padding(.horizontal, 6).padding(.vertical, 5)
                .transition(.opacity)
            }
            if site.warningCount > 0 {
                Label("\(site.warningCount) 个账户需关注", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 10, weight: .medium)).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.leading, 49).padding(.bottom, 8)
                    .help(site.accounts.compactMap { healthMessage($0) }.joined(separator: "；"))
            }
        }
        .background {
            if expanded {
                Color.clear.relayContentSurface()
            }
        }
    }

    private func gatewaySection(_ section: SiteAccountSection, kind: ProviderKind) -> some View {
        let expanded = expandedSections.contains(section.id)
        let isAgent = kind == .agent2api
        let usage = isAgent ? nil : section.creditUsage
        let warnings = section.accounts.filter { $0.status != .ok }.count
        let consumption = isAgent ? agentRequests(section.agentUsage)
            : RelayNumberFormatter.creditConsumption(usage, hidden: homeAmountsHidden)
        let value = isAgent ? agentTokens(section.agentUsage, compact: true)
            : amount(section.availablePoints.map { RelayNumberFormatter.compactDecimal($0) + " 积分" } ?? "—")
        let quota = section.agentBalance
        let full = isAgent ? agentTokens(section.agentUsage, compact: false) + quotaSuffix(quota)
            : amount(section.availablePoints.map { RelayNumberFormatter.decimal($0) + " 积分" } ?? "—")
        return VStack(spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : RelayVisualStyle.disclosureAnimation) {
                    if !expandedSections.insert(section.id).inserted { expandedSections.remove(section.id) }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(expanded ? 90 : 0)).frame(width: 14)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 4) {
                            Text(section.title).font(.callout.weight(.medium)).lineLimit(1)
                            if warnings > 0 {
                                Image(systemName: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
                                    .help("\(warnings) 个账户需关注")
                            }
                        }
                        Text(consumption + " · \(section.accounts.count) 个账户")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 2)
                    valueWithQuota(value, quota: quota).font(.callout.weight(.medium)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75).layoutPriority(1)
                }
                .padding(.horizontal, 9).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(RelayCardButtonStyle())
            .help(section.title + " · " + full + coverageSuffix(usage))
            .accessibilityLabel("\(section.title)，\(section.accounts.count) 个账户，\(consumption)\(coverageSuffix(usage))，\(valueLabel(kind)) \(full)")
            .accessibilityValue((expanded ? "已展开" : "已折叠") + (warnings > 0 ? "，\(warnings) 个账户需关注" : ""))
            if expanded {
                ForEach(section.matches) { account in accountRow(account).padding(.leading, 22) }
            }
        }
    }

    @ViewBuilder
    private func valueWithQuota(_ text: String, quota: AgentQuotaAmount?) -> some View {
        if let quota, !homeAmountsHidden {
            VStack(alignment: .trailing, spacing: 2) {
                Text(text)
                Text("余 " + RelayNumberFormatter.modelMetric(quota.value) + " " + quota.unit)
                    .font(.caption2).foregroundStyle(.secondary)
            }
        } else {
            Text(text)
        }
    }

    private func quotaSuffix(_ quota: AgentQuotaAmount?) -> String {
        guard let quota, !homeAmountsHidden else { return "" }
        return "，可用额度 " + quota.displayText
    }

    private func valueLabel(_ kind: ProviderKind) -> String {
        if kind == .agent2api { return "今日用量" }
        return kind == .workbuddy2api ? "可用积分" : "余额"
    }

    private func agentRequests(_ usage: Agent2APIUsage?) -> String {
        "今日请求 " + amount(usage.map { RelayNumberFormatter.tokens($0.requests) } ?? "—")
    }

    private func agentTokens(_ usage: Agent2APIUsage?, compact: Bool) -> String {
        amount(usage.map { (compact ? RelayNumberFormatter.tokens($0.tokens) : $0.tokens.formatted()) + " Token" } ?? "—")
    }

    private func siteValues(_ site: SiteAccountGroup) -> (compact: String, full: String) {
        if homeAmountsHidden { return ("••••", "••••") }
        if site.kind == .agent2api {
            let usage = store.agentUsage(for: site.enabledParentIDs)
            return (agentTokens(usage, compact: true), agentTokens(usage, compact: false))
        }
        if site.kind == .workbuddy2api {
            guard let credits = store.creditTotal(accountIDs: site.enabledParentIDs).value else { return ("—", "—") }
            return (RelayNumberFormatter.compactDecimal(credits) + " 积分", RelayNumberFormatter.decimal(credits) + " 积分")
        }
        let total = store.balanceTotal(forAccountIDs: site.enabledParentIDs)
        let value = total.isComplete ? total.value?.amount : nil
        return (compactMoney(value, currency: store.settings.baseCurrency), money(value, currency: store.settings.baseCurrency))
    }

    private func siteConsumption(_ site: SiteAccountGroup, usage: CreditDashboardTotal?) -> String {
        if site.kind == .agent2api { return agentRequests(store.agentUsage(for: site.enabledParentIDs)) }
        if site.kind == .workbuddy2api {
            return RelayNumberFormatter.creditConsumption(usage, hidden: homeAmountsHidden)
        }
        let total = store.todaySpendTotal(forAccountIDs: site.enabledParentIDs)
        return "今日消耗 " + money(total.isComplete ? total.value?.amount : nil, currency: store.settings.baseCurrency)
    }

    private func coverageSuffix(_ usage: CreditDashboardTotal?) -> String {
        guard !homeAmountsHidden, let note = usage?.coverageNote else { return "" }
        return " · " + note
    }

    private func agentUsage(_ account: AccountModel) -> Agent2APIUsage? {
        if account.parentAccountID != nil { return account.agentToday }
        guard let id = UUID(uuidString: account.id) else { return nil }
        return store.agentUsage(for: [id])
    }

    private func accountValue(_ account: AccountModel, compact: Bool = true) -> String {
        if account.kind == .agent2api { return agentTokens(agentUsage(account), compact: compact) }
        if account.kind == .workbuddy2api {
            return amount(account.availablePoints.map {
                (compact ? RelayNumberFormatter.compactDecimal($0) : RelayNumberFormatter.decimal($0)) + " 积分"
            } ?? "—")
        }
        return compact ? compactMoney(account.balance, currency: account.currency)
            : money(account.balance, currency: account.currency)
    }

    private func expandMatchingSites() {
        guard !accountSearch.isEmpty || accountGroup != nil else { return }
        // Expand when the query changes, but let people collapse any result again.
        let results = sites.filter(\.expandable)
        expandedSites.formUnion(results.map(\.id))
        expandedSections.formUnion(results.flatMap(\.sections).map(\.id))
    }

    private func accountRow(_ account: AccountModel) -> some View {
        let consumption = account.kind == .agent2api ? agentRequests(agentUsage(account))
            : account.kind == .workbuddy2api ? RelayNumberFormatter.creditConsumption(account.todayCreditUsage, hidden: homeAmountsHidden)
            : "今日消耗 " + money(account.todaySpend, currency: account.currency)
        let coverage = coverageSuffix(account.todayCreditUsage)
        let health = healthPresentation(account)
        let fullValue = accountValue(account, compact: false) + quotaSuffix(account.agentBalance)
        return HStack(spacing: 3) {
            Button { highlightedAccountID = account.id; onPresentDetail(account) } label: {
                HStack(spacing: 10) {
                    Text(String(account.name.prefix(1)))
                        .font(.system(size: 10, weight: .medium))
                        .frame(width: 22, height: 22)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(account.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                            if AccountOrganizationService.configuration(for: account, in: store.accountConfigurations)?.isPinned == true {
                                Image(systemName: "pin.fill").font(.system(size: 8)).foregroundStyle(.secondary)
                            }
                            if let message = health.summary {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.system(size: 9)).foregroundStyle(statusColor(account.status))
                                    .help(message).accessibilityLabel(message)
                            }
                        }
                        Text(consumption)
                            .font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    valueWithQuota(accountValue(account), quota: account.agentBalance)
                        .font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).monospacedDigit().lineLimit(1)
                        .layoutPriority(1).help(fullValue)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 8).padding(.vertical, 6).contentShape(Rectangle())
            }
            .buttonStyle(RelayCardButtonStyle())
            .help(health.detail + coverage)
            .accessibilityLabel("查看 \(account.name) 的详情与走势，\(consumption)\(coverage)，\(valueLabel(account.kind)) \(fullValue)")
            .accessibilityValue(health.detail)
        }
        .foregroundStyle(highlightedAccountID == account.id ? Color.accentColor : Color.primary)
        .background(highlightedAccountID == account.id ? Color.accentColor.opacity(0.08) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 9))
        .contextMenu { accountActions(account) }
    }

    @ViewBuilder private func accountActions(_ account: AccountModel) -> some View {
        Button("查看详情") { onPresentDetail(account) }
        if let parentID = account.parentAccountID, let parent = store.accounts.first(where: { UUID(uuidString: $0.id) == parentID }) {
            Button("查看网关详情") { onPresentDetail(parent) }
            Button("编辑所属网关") { onPresentEdit(parent) }
        } else { Button("编辑账户") { onPresentEdit(account) } }
        if let config = AccountOrganizationService.configuration(for: account, in: store.accountConfigurations) {
            Button(config.isPinned ? "取消置顶" : "置顶账户") {
                store.updateAccountPreferences(id: config.id, monthlyBudget: config.monthlyBudget,
                    groupName: config.groupName, isPinned: !config.isPinned)
            }
        }
        Button("立即刷新") {
            guard let id = account.parentAccountID ?? UUID(uuidString: account.id) else { return }
            Task { await store.refresh(accountID: id, forceRateRefresh: true) }
        }
        if account.parentAccountID == nil, let id = UUID(uuidString: account.id) {
            Button(account.isEnabled ? "停用账户" : "启用账户") {
                store.setEnabled(accountID: id, enabled: !account.isEnabled)
            }
            Divider()
            Button("删除账户", role: .destructive) { accountPendingDeletion = account }
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            HStack(spacing: 5) {
                if store.isRefreshing { ProgressView().controlSize(.mini).accessibilityHidden(true) }
                else { Image(systemName: "clock").accessibilityHidden(true) }
                Text(store.isRefreshing ? "正在刷新" : store.lastSyncedAt.map { "已更新 · " + $0.formatted(date: .omitted, time: .shortened) } ?? "尚未刷新")
                Spacer()
                Text("每 \(max(1, store.settings.refreshIntervalSeconds / 60)) 分钟自动刷新")
            }
            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            Divider().opacity(0.6)
            HStack(spacing: 12) {
                Button(action: onPresentAddAccount) { Label("添加账户", systemImage: "plus") }
                    .buttonStyle(RelayCapsuleButtonStyle(store.accounts.isEmpty ? .primary : .secondary))
                    .disabled(!store.storageAvailability.isAvailable)
                Spacer()
                Button {
                    if store.isRefreshing { store.cancelRefreshes() }
                    else { Task { await store.refreshAll(forceRateRefresh: true) } }
                } label: { Image(systemName: store.isRefreshing ? "stop" : "arrow.clockwise") }
                .buttonStyle(RelayCircularIconButtonStyle())
                .disabled(!store.storageAvailability.isAvailable)
                .help(store.isRefreshing ? "取消刷新" : "刷新全部账户与汇率")
                .accessibilityLabel(store.isRefreshing ? "取消刷新" : "刷新全部账户")
            }
        }
        .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 10)
    }

    private var storageState: some View {
        VStack(spacing: 16) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 30)).foregroundStyle(.orange)
            Text("本地数据未能载入").font(.headline)
            Text(store.storageAvailability.message ?? "请稍后重新读取。").font(.callout).foregroundStyle(.secondary)
            Button("重新读取") { store.retryOpeningStorage() }.buttonStyle(RelayCapsuleButtonStyle(.primary))
            if store.storageAvailability == .unavailable(.corruptData) {
                Button("从备份恢复…") { showStorageRecovery = true }.buttonStyle(RelayCapsuleButtonStyle(.secondary))
            }
        }
        .multilineTextAlignment(.center).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func emptyState(hidden: Bool) -> some View {
        VStack(spacing: 16) {
            Image(systemName: hidden ? "eye.slash" : "bolt.badge.clock").font(.system(size: 32)).foregroundStyle(.secondary)
            Text(hidden ? "所有账户均已隐藏" : "从一个账户开始").font(.system(size: 20, weight: .semibold))
            Text(hidden ? "账户仍在后台刷新，可在设置的账户管理中取消隐藏。" : "连接 Pipio、DeepSeek、WorkBuddy2API Panel 或 Agent2API，集中查看余额与用量。凭据仅留在本机。")
                .font(.system(size: 13)).foregroundStyle(.secondary).multilineTextAlignment(.center)
            if store.pendingCredentialCleanupCount > 0 {
                Text(AccountServiceError.cleanupPending.localizedDescription).font(.caption).foregroundStyle(.secondary)
            }
            if hidden || store.pendingCredentialCleanupCount > 0 {
                Button("管理账户", action: onPresentAccountManagement ?? onPresentSettings)
                    .buttonStyle(RelayCapsuleButtonStyle(.primary))
            }
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func healthPresentation(_ account: AccountModel) -> AccountHealthPresentation {
        let id = account.parentAccountID ?? UUID(uuidString: account.id)
        return AccountHealthPresentation(account: account, health: id.map { store.health(for: $0) })
    }
    private func healthMessage(_ account: AccountModel) -> String? { healthPresentation(account).summary }
    private func statusColor(_ status: AccountStatus) -> Color {
        switch status { case .ok: return .secondary; case .warning, .retrying: return .orange; case .error: return .red }
    }
}
