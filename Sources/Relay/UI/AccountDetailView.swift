import AppKit
import SwiftUI

/// Observe the shared store inside the hosted window. Keep the child view's
/// identity stable so refreshes do not recreate the window or reset local UI state.
@MainActor
struct AccountDetailContainerView: View {
    @ObservedObject var store: RelayStore
    let accountID: String
    var onClose: () -> Void

    var body: some View {
        let state = store.accountDetailState(for: accountID)
        if let data = state.data {
            let historyID = data.account.parentAccountID ?? UUID(uuidString: data.account.id)
            let configuration = historyID.flatMap { store.accountConfiguration(id: $0) }
            AccountDetailView(
                account: data.account,
                spendPoints: data.spendPoints,
                modelUsages: data.modelUsages,
                deepSeekUsageReport: data.deepSeekUsageReport,
                dataErrorMessage: state.errorMessage,
                health: historyID.map { store.health(for: $0) },
                historyRecords: historyID.map { store.dailyUsage(accountID: $0, limit: nil) },
                monthlyBudget: configuration?.monthlyBudget,
                budgetSnapshot: historyID.flatMap { store.accountSnapshot(id: $0) },
                presentationDate: store.presentationDate,
                onClose: onClose
            )
        } else if let message = state.errorMessage {
            VStack(spacing: 12) {
                Text(message).foregroundStyle(.secondary)
                Button("返回首页", action: onClose)
            }
            .frame(width: RelayVisualStyle.detailPanelWidth, height: RelayVisualStyle.detailPanelHeight)
            .relayPanelSurface(cornerRadius: RelayVisualStyle.panelCornerRadius)
        } else {
            // Only a successful read confirming removal may close the page.
            Color.clear.onAppear(perform: onClose)
        }
    }
}

/// Account details with persisted daily and model aggregates.
/// Relay backfills only documented provider history and never
/// fabricates a spend value for days that cannot be queried.
public struct AccountDetailView: View {
    public let account: AccountModel
    public let spendPoints: [DailySpendPoint]
    public let modelUsages: [ModelUsageItem]
    public let deepSeekUsageReport: DeepSeekUsageReport?
    public let dataErrorMessage: String?
    public let health: AccountHealth?
    public let historyRecords: [DailyUsageRecord]?
    public let monthlyBudget: MoneyValue?
    public let budgetSnapshot: ProviderSnapshot?
    public let presentationDate: Date
    public var onClose: () -> Void
    @State private var selectedTrendDay: Date?

    public init(
        account: AccountModel,
        spendPoints: [DailySpendPoint] = [],
        modelUsages: [ModelUsageItem] = [],
        deepSeekUsageReport: DeepSeekUsageReport? = nil,
        dataErrorMessage: String? = nil,
        health: AccountHealth? = nil,
        historyRecords: [DailyUsageRecord]? = nil,
        monthlyBudget: MoneyValue? = nil,
        budgetSnapshot: ProviderSnapshot? = nil,
        presentationDate: Date = Date(),
        onClose: @escaping () -> Void = {}
    ) {
        self.account = account
        self.spendPoints = spendPoints
        self.modelUsages = modelUsages
        self.deepSeekUsageReport = deepSeekUsageReport
        self.dataErrorMessage = dataErrorMessage
        self.health = health
        self.historyRecords = historyRecords
        self.monthlyBudget = monthlyBudget
        self.budgetSnapshot = budgetSnapshot
        self.presentationDate = presentationDate
        self.onClose = onClose
    }

    public var body: some View {
        let points = displayedHistoryPoints
        let models = selectedDailyModels
        VStack(spacing: 0) {
            RelayPageHeader(title: "账户详情", onBack: onClose,
                accessorySystemImage: accountWebsiteURL == nil ? nil : "safari",
                accessoryLabel: "打开账户官网", onAccessory: openAccountWebsite)

            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 10) {
                    accountIdentity
                    if account.kind == .agent2api { agentDetails }
                    else if account.kind == .workbuddy2api { creditDetails }
                    else { metrics }
                    trendSection(points)
                    if account.kind != .agent2api { usageMetrics(models: models) }
                    if account.kind == .deepseek, deepSeekUsageReport?.coverage == .unsupported {
                        DeepSeekUsageSection(report: deepSeekUsageReport)
                    }
                    if account.showsModelUsage {
                        let items = account.kind == .workbuddy2api ? DailyModelUsageService.panelModels(panelDay(selectedModelDate))
                            : models.map { ModelUsageItem.items(from: $0, currency: account.currency) }
                        ModelAnalysisPanel(items: items, dateLabel: selectedModelDateLabel,
                            scope: modelScope,
                            unavailableMessage: account.kind == .workbuddy2api
                                ? "该日网关模型明细不可用。"
                                : historyCalendar.isDate(selectedModelDate, inSameDayAs: presentationDate)
                                    ? "当天暂无可用模型明细，请刷新账户。"
                                    : "该日期暂无可用模型明细，可在编辑账户中回填历史。")
                    }
                    if !account.kind.isGateway, monthlyBudget != nil, let id = UUID(uuidString: account.id) {
                        DisclosureGroup("本月预算与提醒") {
                            BudgetAccountPanel(budget: monthlyBudget, snapshot: budgetSnapshot,
                                               accountID: id, provider: account.kind)
                        }
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    if account.kind == .workbuddy2api, account.parentAccountID != nil {
                        subAccountStatus
                    }
                }
                .padding(.horizontal, 14)
                .padding(.top, 4)
                .padding(.bottom, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .layoutPriority(1)

        }
        .frame(width: RelayVisualStyle.detailPanelWidth, height: RelayVisualStyle.detailPanelHeight)
        .relayPanelSurface(cornerRadius: RelayVisualStyle.panelCornerRadius)
        .onChange(of: historyCalendar.startOfDay(for: presentationDate)) { _, _ in
            selectedTrendDay = nil
        }
        .onChange(of: points.map(\.id)) { _, _ in
            if let selectedTrendDay, !points.contains(where: { $0.day == selectedTrendDay }) {
                self.selectedTrendDay = nil
            }
        }
    }

    private var compactFooterText: String {
        if dataErrorMessage != nil { return "读取失败" }
        if !account.isEnabled { return "已停用" }
        if let message = AccountHealthPresentation(account: account, health: health).subAccountStatusMessage {
            return message
        }
        if let health {
            switch health.phase {
            case .queued: return "排队中"
            case .refreshing: return "刷新中"
            case .backingOff: return health.issue == .rateLimit ? "限流中" : "待重试"
            case .idle: break
            }
            if let issue = health.issue {
                switch issue {
                case .credentials: return "凭据失效"
                case .permission: return "权限不足"
                case .rateLimit: return "限流中"
                case .network: return "网络异常"
                case .provider: return "服务异常"
                case .incompatibleResponse: return "数据异常"
                case .storage: return "存储异常"
                }
            }
            if health.freshness == .stale { return "缓存数据" }
            if health.freshness == .partial { return "部分数据" }
        }
        return account.lastUpdated == nil ? "未刷新" : "已更新"
    }

    private var footerDetailText: String {
        if let dataErrorMessage { return "读取失败，保留上次数据：" + dataErrorMessage }
        if !account.isEnabled { return "账户已停用；" + lastUpdatedText }
        let detail = AccountHealthPresentation(account: account, health: health).detail
        return detail.isEmpty ? lastUpdatedText : detail + "；" + lastUpdatedText
    }

    private var accountIdentity: some View {
        HStack(spacing: 9) {
            RelayProviderIcon(kind: account.kind, size: 28)
            VStack(alignment: .leading, spacing: 4) {
                Text(account.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    .help(account.name)
                let identity = [account.kind.displayName, account.agentMember?.providerLabel, SiteAccountGroup.displayAddress(for: account)].compactMap { $0 }.joined(separator: " · ")
                Text(identity).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(identity)
            }
            .layoutPriority(1)
            Spacer(minLength: 2)
            Label(compactFooterText, systemImage: statusSymbol)
                .font(.caption2.weight(.medium))
                .lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: 90)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(contrast == .increased ? Color.primary : statusColor).padding(.horizontal, 8).padding(.vertical, 4)
                .background(statusColor.opacity(0.07), in: Capsule())
                .help(footerDetailText).accessibilityLabel(footerDetailText)
        }
    }

    private func panelDay(_ date: Date) -> WorkBuddyWindow? {
        guard let id = historyAccountID else { return nil }
        return DailyModelUsageService.panelWindow(accountID: id, day: date,
            records: historyRecords ?? [], calendar: historyCalendar)
    }

    private func panelMetrics(_ window: WorkBuddyWindow?) -> WorkBuddyMetrics? {
        window?.metrics(uid: account.externalID, realm: account.panelInfo?.realm)
    }

    private func pointsText(_ points: Decimal?) -> String {
        points.map(RelayNumberFormatter.decimal) ?? "—"
    }

    private func usageSummary(_ usage: WorkBuddyMetrics?) -> String {
        guard let usage else { return "未获取用量" }
        func count(_ value: Int64?) -> String { value?.formatted() ?? "未知" }
        return "尝试 \(usage.requests.formatted())，失败 \(count(usage.errors))，总 Token \(count(usage.totalTokens))，输入 \(count(usage.promptTokens))，输出 \(count(usage.completionTokens))，缓存命中 \(count(usage.cacheHitTokens))，未命中 \(count(usage.cacheMissTokens))"
    }

    private var modelScope: ModelAnalysisScope {
        if account.kind == .agent2api { return .dailyEstimate }
        return account.kind == .workbuddy2api ? .dailyCredits : .dailySpend
    }

    private var selectedAgentUsage: Agent2APIUsage? {
        guard account.kind == .agent2api, let id = historyAccountID else { return nil }
        if let record = selectedAgentRecord { return record.agentUsage(uid: account.externalID) }
        guard historyCalendar.isDate(selectedModelDate, inSameDayAs: presentationDate),
              let snapshot = budgetSnapshot, snapshot.accountID == id,
              historyCalendar.isDate(snapshot.fetchedAt, inSameDayAs: presentationDate),
              let report = snapshot.agent2api else { return nil }
        if let key = account.externalID { return report.todayAccounts?[key] }
        return report.today
    }

    private var selectedAgentRecord: DailyUsageRecord? {
        guard let id = historyAccountID else { return nil }
        return historyRecords?.filter { $0.accountID == id && historyCalendar.isDate($0.day, inSameDayAs: selectedModelDate) }
            .max { $0.updatedAt < $1.updatedAt }
    }

    private var agentDetails: some View {
        let day = selectedAgentUsage
        let month = budgetSnapshot.flatMap { snapshot -> Agent2APIUsage? in
            guard historyCalendar.isDate(snapshot.fetchedAt, equalTo: presentationDate, toGranularity: .month) else { return nil }
            if let uid = account.externalID { return snapshot.agent2api?.monthAccounts?[uid] }
            return snapshot.agent2api?.month
        }
        return VStack(alignment: .leading, spacing: 8) {
            if let member = account.agentMember {
                agentQuota(member)
                Divider()
            }
            HStack(alignment: .top, spacing: 12) {
                agentMetrics(selectedModelDateLabel, usage: day)
                Divider()
                agentMetrics("本月", usage: month, monthly: true)
            }
        }
        .font(.caption2).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
        .padding(12).relaySummarySurface()
    }

    private func agentQuota(_ member: Agent2APIMember) -> some View {
        let quota = member.quota
        let plan = [quota?.plan, member.edition].compactMap { $0 }.first { $0.lowercased() != "none" }
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(quota?.available?.unit == "积分" ? "可用积分" : "可用额度").foregroundStyle(.secondary)
                if let plan { Text(plan).help(plan) }
                Spacer()
                if let sampled = quota?.sampledAt {
                    Text("采样 " + sampled.formatted(date: .numeric, time: .shortened))
                        .foregroundStyle(.secondary)
                }
            }
            if let quota, quota.state == .measured, let sampled = quota.sampledAt {
                HStack {
                    if quota.unlimited || quota.available != nil {
                        Text(quota.available.map { $0.displayText } ?? "不限")
                            .font(.title3.weight(.semibold))
                    } else {
                        Text("上游未提供可用总额").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let frozen = quota.frozen { Text("冻结 " + frozen.displayText) }
                }
                if historyCalendar.isDate(sampled, inSameDayAs: presentationDate), let used = quota.dailyUsed {
                    Text("今日已用 " + used.displayText)
                }
                if let expiry = quota.nextPackExpiry, expiry > presentationDate {
                    Text("最近额度包到期 " + expiry.formatted(date: .numeric, time: .shortened))
                        .foregroundStyle(.secondary)
                }
            } else {
                Text(quotaMessage(quota?.state)).foregroundStyle(.secondary).lineLimit(2)
            }
            if let burn = quota?.burn, burn.applies(at: presentationDate, calendar: historyCalendar) {
                HStack {
                    Text("今日已记录 " + burn.amount.displayText)
                    Spacer()
                    Text(burn.firstAt.formatted(date: .omitted, time: .shortened) + "–" +
                         burn.currentAt.formatted(date: .omitted, time: .shortened))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func quotaMessage(_ state: Agent2APIQuota.State?) -> String {
        switch state {
        case .missing: return "暂无快照，可先在 Agent2API 查询该账号额度。"
        case .denied: return "当前 Key 无权读取额度快照。"
        case .failed: return "Agent2API 上次查询额度失败。"
        case .stale: return "额度快照已失效，请在 Agent2API 重新查询。"
        default: return "未能读取额度快照。"
        }
    }

    private func missingActivity(monthly: Bool) -> AgentMissingActivity {
        guard let key = account.externalID else { return .unknown }
        if !monthly, let record = selectedAgentRecord { return record.missingAgentActivity(for: key) }
        guard let snapshot = budgetSnapshot, let report = snapshot.agent2api,
              report.members.contains(where: { $0.key == key }),
              (monthly ? report.monthAccounts : report.todayAccounts)?[key] == nil else { return .unknown }
        if !monthly && !historyCalendar.isDate(selectedModelDate, inSameDayAs: presentationDate) { return .unknown }
        guard historyCalendar.isDate(snapshot.fetchedAt, equalTo: presentationDate,
                                     toGranularity: monthly ? .month : .day) else { return .unknown }
        return report.missingActivity(monthly: monthly)
    }

    private func agentMetrics(_ label: String, usage: Agent2APIUsage?, monthly: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label + " Token").foregroundStyle(.secondary)
            if let usage {
                Text(RelayNumberFormatter.tokens(usage.tokens))
                    .font(.title2.weight(.semibold)).help(usage.tokens.formatted())
                Text("请求 " + usage.requests.formatted())
                Text("成功率 " + (usage.successRate.map(RelayNumberFormatter.percent) ?? "—"))
                if account.agentMember == nil || usage.cacheRate != nil {
                    Text("缓存占比 " + (usage.cacheRate.map(RelayNumberFormatter.percent) ?? "—"))
                }
                if let count = usage.unpricedRequests, count > 0 {
                    Text("\(count.formatted()) 次未定价").foregroundStyle(.secondary)
                } else {
                    Text("估算 " + (usage.estimatedUSD.map { RelayNumberFormatter.money($0, currency: .usd) } ?? "—"))
                }
            } else {
                switch missingActivity(monthly: monthly) {
                case .idle:
                    Text("0").font(.title2.weight(.semibold))
                    Text("暂无网关请求").foregroundStyle(.secondary)
                case .zeroTokens(let count):
                    Text("0").font(.title2.weight(.semibold))
                    Text("请求 未知")
                    Text("网关有 \(count.formatted()) 次未匹配账号").foregroundStyle(.secondary).lineLimit(2)
                case .unknown:
                    Text("—").font(.title2.weight(.semibold))
                    Text("暂无统计数据").foregroundStyle(.secondary)
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var creditDetails: some View {
        let report = budgetSnapshot?.workBuddy
        let today = panelDay(presentationDate)
        let month = report?.month.flatMap { $0.from == historyCalendar.dateInterval(of: .month, for: presentationDate)?.start ? $0 : nil }
        let dayMetrics = panelMetrics(today)
        let monthMetrics = panelMetrics(month)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("可用积分").font(.caption2).foregroundStyle(.secondary)
                    Text(pointsText(account.availablePoints)).font(RelayVisualStyle.amountFont)
                        .lineLimit(1).minimumScaleFactor(0.6)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Text("今日已记录  " + pointsText(dayMetrics?.points))
                        .help(usageSummary(dayMetrics)).accessibilityHint(usageSummary(dayMetrics))
                    Text("本月已记录  " + pointsText(monthMetrics?.points))
                        .help(usageSummary(monthMetrics)).accessibilityHint(usageSummary(monthMetrics))
                    if month?.partial == true {
                        Text("本月数据不完整").font(.caption2).foregroundStyle(.secondary)
                    }
                }.font(.caption).monospacedDigit().lineLimit(1).minimumScaleFactor(0.75)
            }
            if let message = report?.healthMessage { Text(message).foregroundStyle(.orange) }
            if let today, report?.today == nil || health?.issue != nil {
                Text("用量缓存 · " + today.to.formatted(date: .omitted, time: .standard))
            }
            if let month, let fetchedAt = budgetSnapshot?.fetchedAt, fetchedAt.timeIntervalSince(month.to) >= 1 {
                Text("本月缓存 · " + month.to.formatted(date: .numeric, time: .shortened))
            }
            if let note = dayMetrics?.sampleNote { Text("今日" + note) }
            if let note = monthMetrics?.sampleNote { Text("本月" + note) }
        }
        .font(.caption2).padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .relaySummarySurface()
    }

    private var subAccountStatus: some View {
        DisclosureGroup("子账户状态") {
            VStack(alignment: .leading, spacing: 10) {
                Text("内部 UID：\(account.externalID ?? "—")")
                    .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                Text("停用：\(account.disabled ? "是" : "否") · 暂停选号：\(account.paused ? "是" : "否") · 冷却：\(account.cooling ? "是" : "否")")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                if let info = account.panelInfo {
                    Text("区域 " + (info.realm ?? "—") + " · 额度 " + pointsText(info.total))
                    if let date = info.expiry {
                        Text("最近到期 " + date.formatted(date: .numeric, time: .omitted) + " · " + pointsText(info.expiring) + " 积分")
                    }
                    if let limit = info.dailyLimit, limit > 0 {
                        Text("网关日限额 (UTC+8)  " + pointsText(info.dailySpent) + " / " + pointsText(limit))
                    }
                    if info.reserveBlocked { Text("已达保留积分") }
                    if info.capped { Text("已达日限额") }
                    if let expiry = info.accessExpires {
                        Text("授权到期 " + expiry.formatted(date: .numeric, time: .shortened))
                    }
                }
                if let n = account.consecutiveFailures, n > 0 { Text("连续失败 \(n) 次") }
            }.padding(.top, 8)
        }
        .font(.system(size: 10)).foregroundStyle(.secondary)
    }

    private var metrics: some View {
        VStack(spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("今日消费").font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                        .help("按供应商当日口径统计")
                    HStack(alignment: .firstTextBaseline, spacing: 2) {
                        if account.todaySpend != nil {
                            Text(account.currency.symbol).font(.system(size: 20, weight: .medium)).foregroundStyle(.secondary)
                        }
                        Text(account.todaySpend.map(RelayNumberFormatter.decimal) ?? "—")
                            .font(RelayVisualStyle.amountFont)
                    }
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                    if let change = dayOverDayChange {
                        HStack(spacing: 4) {
                            HStack(spacing: 3) {
                                Image(systemName: change.delta > 0 ? "arrow.up.right" : change.delta < 0 ? "arrow.down.right" : "arrow.right")
                                Text(RelayNumberFormatter.percent(abs(change.delta / change.previous))).monospacedDigit()
                            }
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(comparisonColor(change.delta))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .background(comparisonColor(change.delta).opacity(0.08), in: Capsule())
                            Text("较昨日").font(.system(size: 9)).foregroundStyle(.secondary)
                        }
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .help("较昨日消费变化")
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("较昨日消费\(change.delta > 0 ? "增加" : change.delta < 0 ? "减少" : "持平") \(RelayNumberFormatter.percent(abs(change.delta / change.previous)))")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                budgetGauge
            }
            .frame(minHeight: 74)
            Divider().opacity(0.45)
            HStack(spacing: 8) {
                cockpitMetric("可用余额", value: account.balance)
                Rectangle().fill(Color.primary.opacity(0.08)).frame(width: 0.5, height: 27)
                cockpitMetric("本月消费", value: account.monthSpend)
            }
        }
        .padding(12)
        .relaySummarySurface()
    }

    @Environment(\.colorSchemeContrast) private var contrast

    private func cockpitMetric(_ title: String, value: Decimal?) -> some View {
        VStack(spacing: 4) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value.map { RelayNumberFormatter.money($0, currency: account.currency) } ?? "—")
                .font(.system(size: 15, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var budgetGauge: some View {
        let state = budgetProgress
        let ratio = state.ratio
        let gaugeColor: Color = (ratio ?? 0) >= 1 ? .orange : .accentColor
        return VStack(spacing: 7) {
            ZStack {
                Circle().stroke(Color.primary.opacity(contrast == .increased ? 0.32 : 0.08), lineWidth: 4)
                if let ratio {
                    Circle().trim(from: 0, to: CGFloat(min(1, max(0, NSDecimalNumber(decimal: ratio).doubleValue))))
                        .stroke(gaugeColor, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                VStack(spacing: 3) {
                    Text(ratio.map { ($0 * 100).formatted(.number.precision(.fractionLength(0...1))) + "%" } ?? "—")
                        .font(.system(size: 12, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.7)
                    Text(ratio == nil ? monthlyBudget == nil ? "未设预算" : "数据不足" : (ratio ?? 0) > 1 ? "已超预算" : "预算已用")
                        .font(.system(size: 8)).foregroundStyle(.secondary)
                }.padding(5)
            }
            .frame(width: 54, height: 54)
            Text(monthlyBudget.map { "月预算 " + RelayNumberFormatter.modelMetric($0.amount, currency: $0.currency) } ?? "可在编辑中设置")
                .font(.system(size: 8.5)).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(width: 88)
        .help(budgetGaugeDetail)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("月预算：" + budgetGaugeDetail)
    }

    private var budgetProgress: BudgetProgress {
        guard let id = historyAccountID else { return .disabled }
        return BudgetService.progress(budget: monthlyBudget, snapshot: budgetSnapshot, accountID: id,
            now: presentationDate, calendar: historyCalendar)
    }

    private var budgetGaugeDetail: String {
        switch budgetProgress {
        case .disabled: return "未设置月预算，可在编辑账户中设置。"
        case .unavailable(let reason): return reason
        case let .known(spend, budget, ratio):
            let difference = budget.amount - spend.amount
            return "已用 " + RelayNumberFormatter.percent(ratio) + "；预算 "
                + RelayNumberFormatter.money(budget.amount, currency: budget.currency) + "；"
                + (difference >= 0 ? "剩余 " : "超出 ")
                + RelayNumberFormatter.money(abs(difference), currency: budget.currency)
                + (budgetSnapshot?.freshness == .fresh ? "" : "；上次成功的缓存数据")
        }
    }

    private func comparisonColor(_ delta: Decimal) -> Color {
        delta > 0 ? .red : delta < 0 ? .green : .secondary
    }

    private var dayOverDayChange: (previous: Decimal, delta: Decimal)? {
        guard let today = account.todaySpend, !today.isNaN,
              let accountID = historyAccountID,
              let yesterdayDate = historyCalendar.date(byAdding: .day, value: -1,
                  to: historyCalendar.startOfDay(for: presentationDate)),
              let yesterday = historyRecords?.first(where: {
                  $0.accountID == accountID && historyCalendar.isDate($0.day, inSameDayAs: yesterdayDate)
              })?.spend,
              yesterday.currency == account.currency, !today.isNaN, !yesterday.amount.isNaN,
              yesterday.amount > 0 else { return nil }
        return (yesterday.amount, today - yesterday.amount)
    }

    private func trendSection(_ points: [DailySpendPoint]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(account.kind == .agent2api ? "用量趋势" : "消费趋势")
                    .font(RelayVisualStyle.sectionFont).accessibilityAddTraits(.isHeader)
                    .help(trendExplanation).accessibilityHint(trendExplanation)
                Spacer()
                Text("近 7 日 · " + (account.kind == .agent2api ? "Token" : account.kind == .workbuddy2api ? "积分" : account.currency.rawValue))
                    .font(.system(size: 9))
                    .foregroundStyle(.secondary)
            }

            historyCoverageControls
            if points.isEmpty {
                VStack(spacing: 7) {
                    Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 18)).foregroundStyle(.tertiary)
                    Text("暂未积累趋势数据").font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(account.kind.isGateway ? "可在编辑网关中回填历史，缺日不补零。" : "成功采集后形成趋势，缺失日期为未知。")
                        .font(.system(size: 9)).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).frame(height: 94)
            } else {
                AdaptiveLineChart(dataPoints: points,
                    unit: account.kind == .agent2api ? "Token" : account.kind == .workbuddy2api ? "积分" : account.currency.symbol,
                    isCompact: true, weekEnding: presentationDate, calendar: historyCalendar) { point in
                        selectedTrendDay = point?.day
                    }
                    .frame(height: 94)
            }
        }
    }

    private var trendExplanation: String {
        account.kind == .pipio ? "历史按已完成日期查询，今天由正常刷新更新。"
            : account.kind == .agent2api ? "仅统计网关请求。按网关自然日显示，历史无记录时留空。"
            : account.kind == .workbuddy2api ? "按本机自然日显示面板已记录的积分，缺少样本时留空。"
            : "平台历史使用手动填写的 userToken，按北京时间统计；缺失日期为未知。"
    }

    private var historyCalendar: Calendar {
        BudgetService.calendar(for: account.kind)
    }

    private var historyAccountID: UUID? { account.parentAccountID ?? UUID(uuidString: account.id) }

    private var displayedHistoryPoints: [DailySpendPoint] {
        guard let historyRecords, let id = historyAccountID else { return Array(spendPoints.suffix(7)) }
        return DailyModelUsageService.trendPoints(accountID: id, provider: account.kind, records: historyRecords,
            currency: account.currency, now: presentationDate, calendar: historyCalendar,
            uid: account.externalID, realm: account.panelInfo?.realm)
    }

    @ViewBuilder
    private var historyCoverageControls: some View {
        if account.kind == .agent2api {
            let count = displayedHistoryPoints.count
            if count < 7 {
                Text((account.parentAccountID == nil ? "网关用量 " : "账号用量 ") + "\(count)/7 天 · 缺失日期为未知").font(.system(size: 9)).foregroundStyle(.secondary)
            }
        } else if let historyRecords, let id = historyAccountID {
            let coverage = HistoryCoverage.calculate(records: historyRecords, accountID: id,
                days: 7, now: presentationDate, calendar: historyCalendar, currency: account.currency,
                panel: account.kind == .workbuddy2api, uid: account.externalID, realm: account.panelInfo?.realm)
            if !coverage.isComplete {
                Text((account.kind == .workbuddy2api ? "已记录积分 " : "有效金额 ") + "\(coverage.knownDays)/7 天 · 缺失日期为未知")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

    private var selectedModelDate: Date { selectedTrendDay ?? historyCalendar.startOfDay(for: presentationDate) }

    private var selectedModelDateLabel: String {
        if historyCalendar.isDate(selectedModelDate, inSameDayAs: presentationDate) { return "今日" }
        let formatter = DateFormatter()
        formatter.calendar = historyCalendar; formatter.timeZone = historyCalendar.timeZone
        formatter.dateFormat = "MM/dd"
        return formatter.string(from: selectedModelDate)
    }

    private var selectedDailyModels: [ModelUsageSummary]? {
        guard let id = historyAccountID else { return nil }
        return DailyModelUsageService.models(accountID: id, provider: account.kind,
            day: selectedModelDate, records: historyRecords ?? [],
            calendar: historyCalendar)
    }

    private func usageMetrics(models: [ModelUsageSummary]?) -> some View {
        let snapshot = budgetSnapshot
        let requestCount = snapshot?.requestCount.flatMap { $0 >= 0 ? $0 : nil }
        let sameMonth = snapshot.map { historyCalendar.isDate($0.fetchedAt, equalTo: presentationDate, toGranularity: .month) } ?? false
        let panel = account.kind == .workbuddy2api
        let window = panel ? panelDay(selectedModelDate) : nil
        let selected = panelMetrics(window)
        let requests = panel ? selected?.requests : (account.kind == .deepseek && !sameMonth ? nil : requestCount)
        let tokens = panel ? selected?.totalTokens : DailyModelUsageService.tokenCount(models)
        let requestTitle = account.kind == .deepseek ? "本月请求" : panel ? selectedModelDateLabel + "尝试" : "账户累计请求"
        let tokenTitle = selectedModelDateLabel + " Token"
        func number(_ value: Int64?) -> String { value?.formatted() ?? "未知" }
        let requestHelp = panel
            ? "请求尝试 \(number(requests))，其中失败 \(number(selected?.errors))，含重试"
            : requestTitle + " " + number(requests)
        let tokenHelp = panel
            ? usageSummary(selected)
            : "该日已获取模型 Token 合计 " + number(tokens)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(requestTitle).foregroundStyle(.secondary)
                Text(requests.map(RelayNumberFormatter.tokens) ?? "—").monospacedDigit()
                    .help(requestHelp).accessibilityLabel(requestHelp)
                Spacer(minLength: 2)
                Text(tokenTitle).foregroundStyle(.secondary)
                Text(tokens.flatMap { $0 >= 0 ? RelayNumberFormatter.tokens($0) : nil } ?? "—").monospacedDigit()
                    .help(tokenHelp).accessibilityLabel(tokenHelp)
            }
            if let window, !historyCalendar.isDate(selectedModelDate, inSameDayAs: presentationDate) {
                let end = historyCalendar.date(byAdding: .day, value: 1, to: window.from)?.addingTimeInterval(-1)
                let coverage = window.to != end ? "截至 " + window.to.formatted(date: .omitted, time: .standard)
                    : window.partial ? "部分覆盖" : nil
                let notes = [selected?.sampleNote, coverage, window.storageWarning ? "面板保存异常" : nil].compactMap { $0 }
                if !notes.isEmpty { Text(notes.joined(separator: " · ")).foregroundStyle(.secondary) }
            }
        }
        .font(.caption2).lineLimit(1).minimumScaleFactor(0.85)
    }

    private var accountWebsiteURL: URL? {
        guard let url = URL(string: account.baseURL),
              let scheme = url.scheme?.lowercased(),
              ["https", "http"].contains(scheme),
              url.host != nil else { return nil }
        return account.kind == .workbuddy2api ? url.appendingPathComponent("panel/") : url
    }

    private func openAccountWebsite() {
        guard let url = accountWebsiteURL else { return }
        let safariURL = URL(fileURLWithPath: "/Applications/Safari.app", isDirectory: true)
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true

        guard FileManager.default.fileExists(atPath: safariURL.path) else {
            NSWorkspace.shared.open(url)
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: safariURL, configuration: configuration) { _, error in
            if error != nil { NSWorkspace.shared.open(url) }
        }
    }

    private var lastUpdatedText: String {
        guard let updated = account.lastUpdated else { return "尚未获得账户快照" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "MM/dd HH:mm"
        return "数据更新：\(formatter.string(from: updated))"
    }

    private var statusSymbol: String {
        if dataErrorMessage != nil { return "exclamationmark.triangle" }
        if !account.isEnabled { return "pause.circle" }
        if let health, health.phase.isActive { return "arrow.triangle.2.circlepath" }
        if health?.issue != nil || health?.freshness == .stale { return "exclamationmark.circle" }
        switch account.status {
        case .inactive: return "pause.circle"
        case .ok: return account.lastUpdated == nil ? "clock" : "checkmark.circle"
        default: return "exclamationmark.circle"
        }
    }

    private var statusColor: Color {
        if dataErrorMessage != nil || health?.issue != nil { return .orange }
        if !account.isEnabled || account.lastUpdated == nil { return .secondary }
        if health?.freshness == .stale { return .orange }

        switch account.status {
        case .inactive: return .secondary
        case .ok: return .green
        case .warning, .retrying: return .orange
        case .error: return .red
        }
    }
}
