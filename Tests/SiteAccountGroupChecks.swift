import Foundation

private struct SiteGroupFailure: Error, CustomStringConvertible { let description: String }

@MainActor
enum SiteAccountGroupChecks {
    private static func check(_ result: Bool, _ message: String) throws {
        if !result { throw SiteGroupFailure(description: message) }
    }

    static func run() throws {
        func check(_ result: @autoclosure () -> Bool, _ message: String) throws {
            if !result() { throw SiteGroupFailure(description: message) }
        }
        func model(_ name: String, _ url: String, kind: ProviderKind = .pipio,
                   hidden: Bool = false, parent: UUID? = nil) -> AccountModel {
            AccountModel(name: name, kind: kind, baseURL: url, balance: 10, currency: .cny,
                         isHidden: hidden, parentAccountID: parent)
        }
        let a = model("Personal", "https://EXAMPLE.invalid:443/api?token=never-show")
        let b = model("Work", "https://example.invalid/v1/")
        let other = model("Other", "https://other.invalid")
        let port = model("Port", "https://example.invalid:8443")
        let http = model("HTTP", "http://example.invalid")
        let adapter = model("Adapter", "https://example.invalid", kind: .deepseek)
        let hidden = model("Hidden", "https://hidden.invalid", hidden: true)
        let all = [a, b, other, port, http, adapter, hidden]
        let groups = SiteAccountGroup.groups(parents: all, dashboardAccounts: all, configurations: [])
        try check(groups.count == 5, "Origins keep host, scheme, non-default ports and adapter scope separate")
        try check(groups[0].accounts.map(\.id) == [a.id, b.id], "Paths and default HTTPS port do not split a site")
        try check(groups[0].address == "example.invalid", "Visible site labels omit queries and credentials")
        try check(SiteAccountGroup.identity(for: model("80", "http://example.invalid:80")) == SiteAccountGroup.identity(for: http),
                  "Default HTTP ports normalize")
        let invalid = model("Invalid", "not a URL")
        let invalid2 = model("Invalid2", "also not a URL")
        try check(SiteAccountGroup.identity(for: invalid) != SiteAccountGroup.identity(for: invalid2), "Malformed origins do not merge")
        let search = SiteAccountGroup.groups(parents: all, dashboardAccounts: all, configurations: [], query: "Work")
        try check(search.count == 1 && search[0].matchingAccounts.map(\.id) == [b.id] && search[0].parents.count == 2,
                  "Search narrows rows but preserves whole-site membership and aggregate IDs")
        let config = AccountConfiguration(id: UUID(uuidString: b.id)!, displayName: b.name, providerKind: .pipio,
            siteOrigin: URL(string: b.baseURL)!, groupName: "Team", isPinned: true)
        let filtered = SiteAccountGroup.groups(parents: all, dashboardAccounts: all, configurations: [config], group: "Team")
        try check(filtered.count == 1 && filtered[0].matchingAccounts.map(\.id) == [b.id] && filtered[0].parents.count == 2,
                  "Organization group filtering preserves whole-site membership")
        let pinned = SiteAccountGroup.groups(parents: [other, a, b], dashboardAccounts: [other, a, b], configurations: [config])
        try check(pinned.first?.accounts.first?.id == b.id, "Pinned accounts order both site groups and their rows")
        let gateway = model("Gateway", "http://localhost:7863", kind: .workbuddy2api)
        let gateway2 = model("Gateway2", "http://localhost:9000", kind: .workbuddy2api)
        let child = model("Child", gateway.baseURL, kind: .workbuddy2api, parent: UUID(uuidString: gateway.id)!)
        var failedChild = child; failedChild.status = .error("连续失败 2 次")
        let gwGroups = SiteAccountGroup.groups(parents: [gateway, gateway2], dashboardAccounts: [failedChild], configurations: [])
        try check(gwGroups.count == 2 && gwGroups[0].accounts.map(\.id) == [child.id] && gwGroups[0].warningCount == 1,
                  "Gateway children stay with their origin and preserve failure status")
        try check(gwGroups[1].accounts.map(\.id) == [gateway2.id], "Gateways with unavailable or empty children remain reachable")

        try check(groups.allSatisfy { $0.sections.isEmpty } && groups[0].expandable,
                  "Direct providers have no artificial intermediate layer")
        try check(gwGroups[0].sections.first?.title == "未知区域" && !gwGroups[0].expandable,
                  "A single account opens directly and is never assumed domestic")
        func panel(_ name: String, _ realm: String, _ credits: Decimal?) -> AccountModel {
            var row = model(name, gateway.baseURL, kind: .workbuddy2api, parent: UUID(uuidString: gateway.id))
            row.panelInfo = WorkBuddyAccountInfo(realm: realm, authState: "ok", total: nil, expiry: nil, expiring: nil,
                accessExpires: nil, capped: false, reserveBlocked: false, dailySpent: nil, dailyLimit: nil)
            row.availablePoints = credits
            return row
        }
        var alpha = panel("Alpha", "cn", 120)
        alpha.todayCreditUsage = CreditDashboardTotal(value: 3, isComplete: true)
        let panelRows = [alpha, panel("Beta", "cn", 80), panel("Gamma", "global", nil)]
        let regions = SiteAccountGroup.groups(parents: [gateway], dashboardAccounts: panelRows, configurations: [])
        try check(regions.first?.sections.map(\.title) == ["国内", "国际"] &&
                  regions.first?.sections.last?.availablePoints == nil, "Split regions and preserve unknown credits")
        let domestic = SiteAccountGroup.groups(parents: [gateway], dashboardAccounts: panelRows,
            configurations: [], query: "Alpha").first?.sections.first
        try check(domestic?.matches.count == 1 && domestic?.availablePoints == 200 &&
                  domestic?.creditUsage?.value == 3 && domestic?.creditUsage?.isComplete == false,
                  "Filtering never changes region balances or partial sample coverage")
        var secondKey = model("Other key", gateway.baseURL, kind: .workbuddy2api)
        secondKey.lastUpdated = .distantPast
        var duplicate = alpha
        duplicate.parentAccountID = UUID(uuidString: secondKey.id)
        let samePool = SiteAccountGroup.groups(parents: [gateway, secondKey], dashboardAccounts: panelRows + [duplicate],
                                               configurations: [], query: "国内")
        try check(samePool.first?.matchingAccounts.count == 2 && samePool.first?.accounts.count == 3 &&
                  samePool.first?.sections.first?.availablePoints == 200, "One gateway pool per origin, region search")

        var newestKey = secondKey
        newestKey.lastUpdated = Date()
        let firstConfig = AccountConfiguration(id: UUID(uuidString: gateway.id)!, displayName: gateway.name,
            providerKind: .workbuddy2api, siteOrigin: URL(string: gateway.baseURL)!, groupName: "Group A")
        let secondConfig = AccountConfiguration(id: UUID(uuidString: newestKey.id)!, displayName: newestKey.name,
            providerKind: .workbuddy2api, siteOrigin: URL(string: newestKey.baseURL)!, groupName: "Group B")
        let configs = [firstConfig, secondConfig]
        let sameSiteParents = [gateway, newestKey]
        try check(SiteAccountGroup.groups(parents: sameSiteParents, dashboardAccounts: panelRows + [duplicate],
            configurations: configs, group: "Group A").isEmpty, "Group matches only the visible key")
        try check(SiteAccountGroup.groups(parents: sameSiteParents, dashboardAccounts: panelRows + [duplicate],
            configurations: configs, query: gateway.name + " missing").isEmpty, "Unmatched parent search")
        try check(SiteAccountGroup.groups(parents: sameSiteParents, dashboardAccounts: panelRows + [duplicate],
            configurations: configs, query: "Group A").isEmpty, "Search matches only the visible key")
        try check(SiteAccountGroup.groups(parents: sameSiteParents, dashboardAccounts: panelRows,
            configurations: configs, group: "Group B").first?.accounts.map(\.id) == [newestKey.id],
            "Latest empty pool shows only its parent")

        try providerCalendarTrend()

        // Exercise the actual store projection and aggregation used by the home UI.
        let repo = InMemoryLocalRepository()
        var configured = [AccountConfiguration]()
        for (index, url) in ["https://example.invalid", "https://example.invalid/api", "https://other.invalid"].enumerated() {
            let config = AccountConfiguration(displayName: "Account\(index)", providerKind: .pipio, siteOrigin: URL(string: url)!)
            configured.append(config); try repo.upsertAccount(config)
            try repo.upsertSnapshot(ProviderSnapshot(accountID: config.id, balance: MoneyValue(amount: 100, currency: .cny),
                todaySpend: MoneyValue(amount: Decimal(index + 1), currency: .cny), monthSpend: nil, requestCount: nil,
                capabilities: [.balance, .todayUsage], freshness: .fresh,
                rate: AccountRate(accountID: config.id, source: .providerNativeCurrency, nativeCurrency: .cny)))
        }
        let store = RelayStore(repository: repo, credentialStore: InMemoryCredentialStore(),
            adapters: ProviderAdapterRegistry(adapters: []), automaticallyRefresh: false)
        let selectedIDs = Set(configured.prefix(2).map(\.id))
        let total = store.todaySpendTotal(forAccountIDs: selectedIDs)
        try check(total.isComplete && total.value?.amount == 3 && store.todaySpendTotalCNY.value?.amount == 6,
                  "Site totals exclude other sites while the dashboard total remains unchanged")
        let balance = store.balanceTotal(forAccountIDs: selectedIDs)
        try check(balance.isComplete && balance.value?.amount == 200 && store.balanceTotalCNY.value?.amount == 300,
                  "Site balances include whole-site members and exclude other sites")
        let now = Date()
        let providerCalendar = BudgetService.calendar(for: .pipio)
        let yesterday = providerCalendar.date(byAdding: .day, value: -1, to: providerCalendar.startOfDay(for: now))!
        for config in configured {
            try repo.upsertDailyUsage(DailyUsageRecord(accountID: config.id, day: yesterday,
                                                     spend: MoneyValue(amount: 2, currency: .cny)))
        }
        store.updateTemporalPresentation(at: now)
        try check(store.dashboardSpendTrend.count == 7 && store.dashboardSpendTrend[5] == 6
                  && store.dashboardSpendTrend[6] == 6 && store.dashboardSpendTrend[4] == nil,
                  "Home trend uses complete historical totals and the live today total; missing days remain gaps")
        try check(DashboardAggregator.historicalSpendTotal(values: [configured[0].id: MoneyValue(amount: 2, currency: .cny)],
            snapshots: [], expectedAccountIDs: selectedIDs, targetCurrency: .cny, now: now) == nil,
                  "A partially recorded day is never drawn as a complete total")
        let usd = [configured[0].id: MoneyValue(amount: 2, currency: .usd)]
        try check(DashboardAggregator.historicalSpendTotal(values: usd, snapshots: store.snapshots,
            expectedAccountIDs: [configured[0].id], targetCurrency: .cny, now: now) == nil,
                  "Historical sparkline requires usable FX for mixed currencies")
        try check(DashboardAggregator.historicalSpendTotal(values: usd, snapshots: store.snapshots,
            expectedAccountIDs: [configured[0].id], targetCurrency: .cny, now: now,
            manualUSDToCNY: [configured[0].id: 7]) == 14,
                  "Historical sparkline shares the dashboard's per-account manual FX")
        store.setEnabled(accountID: configured[1].id, enabled: false)
        try check(store.todaySpendTotal(forAccountIDs: selectedIDs).value?.amount == 1, "Disabled accounts do not contribute to site totals")
        try check(store.balanceTotal(forAccountIDs: selectedIDs).value?.amount == 100, "Disabled balances are excluded")
        store.setHidden(accountID: configured[0].id, hidden: true)
        try check(store.todaySpendTotal(forAccountIDs: selectedIDs).value == nil, "Hidden accounts never leak into site totals")
        try check(store.balanceTotal(forAccountIDs: selectedIDs).value == nil, "Hidden balances are excluded")
        store.setHidden(accountID: configured[0].id, hidden: false)
        store.setEnabled(accountID: configured[1].id, enabled: true)
        let incompleteID = configured[1].id
        try repo.upsertSnapshot(ProviderSnapshot(accountID: incompleteID, balance: nil, todaySpend: nil,
            monthSpend: nil, requestCount: nil, capabilities: [.balance], freshness: .partial,
            rate: AccountRate(accountID: incompleteID, source: .providerNativeCurrency, nativeCurrency: .cny)))
        store.updateTemporalPresentation(at: Date())
        try check(!store.todaySpendTotal(forAccountIDs: selectedIDs).isComplete,
                  "A missing site member's spend is incomplete, never a fabricated zero or full total")
        try check(!store.balanceTotal(forAccountIDs: selectedIDs).isComplete,
                  "A missing balance prevents a complete site balance")
        try repo.upsertSnapshot(ProviderSnapshot(accountID: incompleteID, balance: MoneyValue(amount: 5, currency: .usd),
            todaySpend: MoneyValue(amount: 5, currency: .usd), monthSpend: nil, requestCount: nil,
            capabilities: [.balance, .todayUsage], freshness: .fresh,
            rate: AccountRate(accountID: incompleteID, source: .providerNativeCurrency, nativeCurrency: .usd)))
        store.updateTemporalPresentation(at: Date())
        try check(!store.todaySpendTotal(forAccountIDs: selectedIDs).isComplete,
                  "Mixed currencies without reliable FX never form a complete site total")
        try check(!store.balanceTotal(forAccountIDs: selectedIDs).isComplete,
                  "Site balances require usable FX instead of summing raw currencies")
        try repo.upsertSnapshot(ProviderSnapshot(accountID: incompleteID, balance: MoneyValue(amount: 5, currency: .usd),
            todaySpend: MoneyValue(amount: 5, currency: .usd), monthSpend: nil, requestCount: nil,
            capabilities: [.balance, .todayUsage], freshness: .fresh,
            rate: AccountRate(accountID: incompleteID, source: .providerNativeCurrency, nativeCurrency: .usd,
                              conversionToCNY: 7, expiresAt: Date().addingTimeInterval(3600))))
        store.updateTemporalPresentation(at: Date())
        try check(store.balanceTotal(forAccountIDs: selectedIDs).isComplete
                  && store.balanceTotal(forAccountIDs: selectedIDs).value?.amount == 135,
                  "Site balances convert each member using its usable FX")
        for (index, host) in ["https://gateway-a.invalid", "https://gateway-b.invalid"].enumerated() {
            let config = AccountConfiguration(displayName: "Gateway \(index)", providerKind: .workbuddy2api,
                siteOrigin: URL(string: host)!)
            try repo.upsertAccount(config)
            let child = ProviderSubAccountSnapshot(parentAccountID: config.id, externalID: "child",
                displayName: "Gateway child", availablePoints: index == 0 ? 12 : nil)
            try repo.upsertSnapshot(ProviderSnapshot(accountID: config.id, balance: nil, todaySpend: nil,
                monthSpend: nil, requestCount: nil, capabilities: [.creditBalance], freshness: .fresh,
                rate: AccountRate(accountID: config.id, source: .providerNativeCurrency, nativeCurrency: .cny),
                creditMetrics: CreditMetrics(available: child.availablePoints), subAccounts: [child]))
            if index == 0 {
                store.updateTemporalPresentation(at: Date())
                try check(store.creditTotal(accountIDs: [config.id]).value == 12,
                          "Credit totals are scoped to that site's gateway IDs")
            } else {
                store.updateTemporalPresentation(at: Date())
                try check(!store.creditTotal(accountIDs: [config.id]).isComplete && store.creditTotal().value == nil,
                          "An unavailable gateway prevents a complete credit total")
            }
        }
        var duplicateIDs = Set<UUID>()
        for index in 0..<2 {
            let config = AccountConfiguration(displayName: "Duplicate \(index)", providerKind: .workbuddy2api,
                siteOrigin: URL(string: "https://same-gateway.invalid")!)
            duplicateIDs.insert(config.id)
            try repo.upsertAccount(config)
            let child = ProviderSubAccountSnapshot(parentAccountID: config.id, externalID: "uid-1",
                displayName: "Child", availablePoints: 100)
            try repo.upsertSnapshot(ProviderSnapshot(accountID: config.id, balance: nil, todaySpend: nil,
                monthSpend: nil, requestCount: 10, capabilities: [.creditBalance, .todayUsage], freshness: .fresh,
                fetchedAt: now, rate: AccountRate(accountID: config.id, source: .providerNativeCurrency, nativeCurrency: .cny),
                creditMetrics: CreditMetrics(available: 100), subAccounts: [child], workBuddy: panelFixture(at: now, credit: 6)))
        }
        store.updateTemporalPresentation(at: now)
        try check(store.creditTotal(accountIDs: duplicateIDs).value == 100 &&
                  store.creditTotal(accountIDs: duplicateIDs, consumed: true).value == 6,
                  "Multiple keys for the same origin cannot multiply pool totals")
        let children = store.dashboardAccounts.filter { $0.parentAccountID.map(duplicateIDs.contains) == true }
        try check(children.count == 2 && children.allSatisfy { $0.consumedPointsToday == 3 },
                  "Each parent projects only the matching child total")
        let complete = store.creditTotal(accountIDs: duplicateIDs, consumed: true)
        try check(complete.isComplete && complete.coverageNote == nil &&
                  RelayNumberFormatter.creditConsumption(complete, hidden: false) == "今日消耗 6.00 积分",
                  "Complete samples keep the ordinary consumption label")
        try checkPanelSamples()
        print("PASS: site identity, filtering, gateway visibility, ordering and site totals")
    }

    private static func checkPanelSamples() throws {
        let repo = InMemoryLocalRepository()
        let now = Date()
        let origin = URL(string: "https://sample-gateway.invalid")!
        let gateway = AccountConfiguration(displayName: "Samples", providerKind: .workbuddy2api, siteOrigin: origin)
        let duplicate = AccountConfiguration(displayName: "Duplicate", providerKind: .workbuddy2api, siteOrigin: origin)
        func save(_ account: AccountConfiguration, samples: Int64) throws {
            let children = ["zero", "unknown", "missing", "measured"].map {
                ProviderSubAccountSnapshot(parentAccountID: account.id, externalID: $0, displayName: $0, availablePoints: 1)
            }
            let window = WorkBuddyWindow(from: Calendar.current.startOfDay(for: now), to: now,
                totals: WorkBuddyMetrics(requests: 444, credits: 6, creditSamples: samples),
                accounts: [
                    .init(key: "zero", realm: nil, metrics: WorkBuddyMetrics(requests: 1, credits: 0, creditSamples: 1)),
                    .init(key: "unknown", realm: nil, metrics: WorkBuddyMetrics(requests: 1, credits: 0, creditSamples: 0)),
                    .init(key: "measured", realm: nil, metrics: WorkBuddyMetrics(requests: 442, credits: 6, creditSamples: samples - 1))
                ])
            try repo.upsertAccount(account)
            try repo.upsertSnapshot(ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
                requestCount: 444, capabilities: [.todayUsage], freshness: .fresh, fetchedAt: now,
                rate: AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .cny),
                subAccounts: children, workBuddy: WorkBuddyReport(today: window)))
        }
        try save(gateway, samples: 429)
        let store = RelayStore(repository: repo, credentialStore: InMemoryCredentialStore(),
            adapters: ProviderAdapterRegistry(adapters: []), automaticallyRefresh: false)
        store.updateTemporalPresentation(at: now)
        func usage(_ uid: String) -> CreditDashboardTotal? {
            store.dashboardAccounts.first { $0.externalID == uid }?.todayCreditUsage
        }
        try check(store.dashboardAccounts.count == 4 && usage("zero")?.value == 0 && usage("zero")?.isComplete == true &&
                  usage("measured")?.value == 6 && usage("measured")?.coverageNote == "积分样本 428/442",
                  "Every child has its own coverage, including complete zero and partial positive credits")
        try check(usage("unknown") == nil && usage("missing") == nil &&
                  RelayNumberFormatter.creditConsumption(usage("unknown"), hidden: false) == "今日消耗 —",
                  "No samples and no UID row both stay unknown")
        try save(duplicate, samples: 429)
        store.updateTemporalPresentation(at: now)
        let site = store.creditTotal(consumed: true)
        try check(site.value == 6 && !site.isComplete && site.coverageNote == "积分样本 429/444",
                  "Partial readings for duplicate configurations count only once")
        try save(duplicate, samples: 430)
        store.updateTemporalPresentation(at: now)
        try check(store.creditTotal(consumed: true).value == nil, "Conflicting simultaneous coverage stays unknown")
    }

    private static func providerCalendarTrend() throws {
        let local = TimeZone(secondsFromGMT: -8 * 3600)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = local
        let now = calendar.date(from: DateComponents(year: 2026, month: 4, day: 1, hour: 23, minute: 30))!
        let providerCalendar = BudgetService.calendar(for: .deepseek)
        let providerToday = providerCalendar.startOfDay(for: now)
        let providerYesterday = providerCalendar.date(byAdding: .day, value: -1, to: providerToday)!
        let repository = InMemoryLocalRepository()
        let account = AccountConfiguration(displayName: "DeepSeek timezone", providerKind: .deepseek,
                                           siteOrigin: URL(string: "https://example.invalid")!)
        try repository.upsertAccount(account)
        try repository.upsertSnapshot(ProviderSnapshot(accountID: account.id,
            balance: MoneyValue(amount: 10, currency: .cny), todaySpend: MoneyValue(amount: 3, currency: .cny),
            monthSpend: nil, requestCount: nil, capabilities: [.balance, .todayUsage], freshness: .fresh,
            fetchedAt: now, rate: AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .cny)))
        try repository.upsertDailyUsage(DailyUsageRecord(accountID: account.id, day: providerYesterday,
            spend: MoneyValue(amount: 2, currency: .cny)))
        let store = RelayStore(repository: repository, credentialStore: InMemoryCredentialStore(),
            adapters: ProviderAdapterRegistry(adapters: []), calendar: calendar, automaticallyRefresh: false)
        store.updateTemporalPresentation(at: now)
        try check(store.dashboardSpendTrend[5] == 2 && store.dashboardSpendTrend[6] == 3,
                  "DeepSeek history and live today share UTC+8 days when the Mac is on UTC-8")
    }
}
