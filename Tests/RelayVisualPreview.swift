import AppKit
import SwiftUI

/// Offline visual fixture hosting the production views. Its separate bundle ID
/// isolates preferences; accounts and credentials exist only in memory.
@main
struct RelayVisualPreview {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        let delegate = PreviewAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        let repository = InMemoryLocalRepository()
        let now = Date()
        var partialAccountID: UUID?
        for (index, provider) in [ProviderKind.deepseek, .deepseek, .pipio, .deepseek].enumerated() {
            let names = ["个人账户", "实验账户", "工作账户", "用于检查长名称与缺失数据的账户"]
            let account = AccountConfiguration(displayName: names[index], providerKind: provider,
                siteOrigin: URL(string: provider == .deepseek ? "https://api.deepseek.com" : "https://pipio.io")!,
                isHidden: index == 3,
                monthlyBudget: index == 1 ? nil : MoneyValue(amount: index == 2 ? 50 : 200, currency: .cny),
                groupName: "预览示例", isPinned: index == 0, sortOrder: index)
            if index == 3 { partialAccountID = account.id }
            try repository.upsertAccount(account)
            let todayAmounts: [Decimal] = [Decimal(string: "12.80")!, Decimal(string: "6.42")!, Decimal(string: "23.64")!, 0]
            let balances: [Decimal] = [Decimal(string: "1234.56")!, Decimal(string: "38.17")!, Decimal(string: "151.83")!, 87]
            let rate = AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .cny)
            let models = zip(["deepseek-chat", "deepseek-reasoner", "其他模型"], [Decimal(string: "8.20")!, Decimal(string: "4.50")!, Decimal(string: "0.10")!])
                .enumerated().map { modelIndex, item in
                    ModelUsageSummary(modelName: item.0, tokenCount: [1_420_000, 460_000, 20_000][modelIndex],
                        requestCount: [600, 200, 24][modelIndex],
                        cacheHitRate: [Decimal(string: "0.68")!, Decimal(string: "0.43")!, Decimal(string: "0.35")!][modelIndex],
                        spend: MoneyValue(amount: item.1 * todayAmounts[index] / Decimal(string: "12.80")!, currency: .cny))
                }
            try repository.upsertSnapshot(ProviderSnapshot(accountID: account.id,
                balance: MoneyValue(amount: balances[index], currency: .cny),
                todaySpend: index == 3 ? nil : MoneyValue(amount: todayAmounts[index], currency: .cny),
                monthSpend: index == 3 ? nil : MoneyValue(amount: Decimal(string: "86.40")!, currency: .cny), requestCount: 824,
                modelUsages: models, capabilities: [.balance, .todayUsage, .monthlyUsage, .modelUsage],
                freshness: index == 3 ? .partial : .fresh, rate: rate))
            let calendar = BudgetService.calendar(for: provider)
            for offset in -6...0 {
                if index == 3 || (index == 1 && [-5, -2].contains(offset)) { continue }
                let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
                try repository.upsertDailyUsage(DailyUsageRecord(accountID: account.id, day: day,
                    spend: MoneyValue(amount: todayAmounts[index] + Decimal(offset % 3), currency: .cny), modelUsages: models))
            }
        }
        let gateway = AccountConfiguration(displayName: "本地网关", providerKind: .workbuddy2api,
            siteOrigin: URL(string: "http://localhost:7863")!, sortOrder: 3)
        try repository.upsertAccount(gateway)
        let calendar = Calendar.current
        let totals = WorkBuddyMetrics(requests: 824, totalTokens: 1_900_000, cacheHitTokens: 430, cacheMissTokens: 570,
            credits: 1280, creditSamples: 824, creditTokens: 1_900_000)
        var usageWindow = WorkBuddyWindow(from: calendar.startOfDay(for: now), to: now, totals: totals,
            accounts: [.init(key: "preview-1", realm: nil, metrics: totals)],
            models: [.init(key: "gateway-model", realm: nil, metrics: totals)])
        try repository.upsertSnapshot(ProviderSnapshot(accountID: gateway.id, balance: nil,
            todaySpend: nil, monthSpend: nil, requestCount: 824,
            capabilities: [.creditBalance, .modelUsage], freshness: .fresh,
            rate: AccountRate(accountID: gateway.id, source: .providerNativeCurrency, nativeCurrency: .cny),
            creditMetrics: CreditMetrics(available: 12480), subAccounts: [
                ProviderSubAccountSnapshot(parentAccountID: gateway.id, externalID: "preview-1", displayName: "开发子账户",
                    availablePoints: 10_000, consecutiveFailures: 0),
                ProviderSubAccountSnapshot(parentAccountID: gateway.id, externalID: "preview-2", displayName: "测试子账户",
                    availablePoints: 2480, consecutiveFailures: 2)
            ], workBuddy: WorkBuddyReport(today: usageWindow, month: usageWindow)))
        for offset in -6...0 {
            let day = calendar.date(byAdding: .day, value: offset, to: calendar.startOfDay(for: now))!
            var metrics = totals
            metrics.credits = 1280 + Decimal(offset * 80)
            usageWindow = WorkBuddyWindow(from: day, to: min(now, calendar.date(byAdding: .day, value: 1, to: day)!.addingTimeInterval(-1)),
                totals: metrics, accounts: [.init(key: "preview-1", realm: nil, metrics: metrics)],
                models: [.init(key: "gateway-model", realm: nil, metrics: metrics)])
            try repository.upsertDailyUsage(DailyUsageRecord(accountID: gateway.id, day: day, spend: nil, workBuddy: usageWindow))
        }
        let store = RelayStore(repository: repository, credentialStore: InMemoryCredentialStore(),
            adapters: ProviderAdapterRegistry(adapters: []), automaticallyRefresh: false)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 700),
            styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Relay Liquid Glass · 离线预览"
        let menu = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关闭预览", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appMenu.addItem(withTitle: "退出预览", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let item = NSMenuItem()
        menu.addItem(item)
        item.submenu = appMenu
        app.mainMenu = menu
        // Do not put a solid canvas behind the glass. Let the panel sample the
        // actual desktop while keeping gallery controls on a separate surface.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RelayPreviewGallery(store: store, partialAccountID: partialAccountID))
        window.center()
        window.makeKeyAndOrderFront(nil)
        app.activate(ignoringOtherApps: true)
        withExtendedLifetime(delegate) { app.run() }
    }
}

private final class PreviewAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

private struct RelayPreviewGallery: View {
    @ObservedObject var store: RelayStore
    let partialAccountID: UUID?
    @State private var page = "首页"
    @State private var deletion: AccountModel?
    @State private var selectedAccountID: String?
    @State private var darkAppearance = false
    private let pages = ["首页", "消费总览", "添加账户", "编辑账户", "账户详情", "设置", "批量整理"]

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 8) {
                Text("Relay · Liquid Glass 离线预览").font(.headline)
                Picker("预览页面", selection: $page) {
                    ForEach(pages, id: \.self) { Text($0).tag($0) }
                }.pickerStyle(.segmented)
                Picker("外观", selection: $darkAppearance) {
                    Text("浅色").tag(false)
                    Text("深色").tag(true)
                }.pickerStyle(.segmented).frame(width: 140)
                if page == "首页", let id = partialAccountID, store.accountConfiguration(id: id) != nil {
                    Toggle("包含今日消费未知的示例账户", isOn: Binding(
                        get: { store.accountConfiguration(id: id)?.isHidden == false },
                        set: { store.setHidden(accountID: id, hidden: !$0) }
                    )).toggleStyle(.checkbox)
                }
                if page == "账户详情" {
                    Picker("预览账户", selection: Binding(get: { selectedAccountID ?? store.accounts.first?.id ?? "" },
                        set: { selectedAccountID = $0 })) {
                        ForEach(previewAccounts) { Text($0.name).tag($0.id) }
                    }.frame(width: 320)
                }
                Text("\(Int(previewSize.width)) × \(Int(previewSize.height)) pt")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            Spacer(minLength: 0)
            preview(colorScheme: darkAppearance ? .dark : .light)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 680, height: 700)
    }

    private var previewSize: CGSize {
        switch page {
        case "账户详情": return CGSize(width: RelayVisualStyle.detailPanelWidth, height: RelayVisualStyle.detailPanelHeight)
        case "添加账户", "编辑账户": return CGSize(width: RelayVisualStyle.formPanelWidth, height: RelayVisualStyle.formPanelHeight)
        case "设置", "批量整理": return CGSize(width: RelayVisualStyle.settingsPanelWidth, height: RelayVisualStyle.settingsPanelHeight)
        default: return CGSize(width: RelayVisualStyle.panelWidth, height: RelayVisualStyle.panelHeight)
        }
    }

    private var previewAccounts: [AccountModel] {
        store.accounts + store.dashboardAccounts.filter { item in !store.accounts.contains { $0.id == item.id } }
    }

    private func preview(colorScheme: ColorScheme) -> some View {
        content
            .id(page)
            .frame(width: previewSize.width, height: previewSize.height)
            .environment(\.colorScheme, colorScheme)
            .preferredColorScheme(colorScheme)
            .clipShape(RoundedRectangle(cornerRadius: RelayVisualStyle.panelCornerRadius, style: .continuous))
    }

    @ViewBuilder private var content: some View {
        switch page {
        case "消费总览":
            ConsumptionOverviewView(store: store, onClose: { page = "首页" })
        case "添加账户":
            AccountAddModalView(onDismiss: { page = "首页" }, onSave: { draft in
                try draft.validateRequiredFields()
                throw ProviderError.unsupportedProvider
            }, onProbe: { draft in
                try draft.validateRequiredFields()
                throw ProviderError.unsupportedProvider
            })
        case "编辑账户":
            if let account = store.accounts.first {
                AccountEditModalView(account: account,
                    accountConfiguration: UUID(uuidString: account.id).flatMap { store.accountConfiguration(id: $0) },
                    onDismiss: { page = "首页" }, onSave: { _, _, _, _, _, _, _ in
                        throw ProviderError.unsupportedProvider
                    })
            }
        case "账户详情":
            if let id = selectedAccountID ?? store.accounts.first?.id {
                AccountDetailContainerView(store: store, accountID: id,
                    onClose: { page = "首页" })
            }
        case "设置":
            SettingsWindowView(initialSettings: store.settings, store: store, onClose: { page = "首页" })
        case "批量整理":
            SettingsAccountsPage(store: store, accountPendingDeletion: $deletion, onEditAccount: { _ in page = "编辑账户" })
                .frame(width: previewSize.width, height: previewSize.height)
                .relayPanelSurface()
        default:
            MainPopoverView(store: store, onPresentAddAccount: { page = "添加账户" },
                onPresentSettings: { page = "设置" }, onPresentDetail: { selectedAccountID = $0.id; page = "账户详情" },
                onPresentEdit: { _ in page = "编辑账户" }, onPresentConsumptionOverview: { page = "消费总览" })
        }
    }
}
