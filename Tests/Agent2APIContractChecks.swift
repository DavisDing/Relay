import Foundation

private struct AgentCheckError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private actor AgentFixture: HTTPClient {
    enum Mode {
        case normal, empty, wrongDate, wrongOrigin, duplicate, invalid, status(Int), wrongPanel
        case deniedList, duplicateMember, missingAccounts, bareArray
        case quotaStatus(Int), badQuota, staleQuota, incompleteToday, embeddedID
    }
    private var mode = Mode.normal
    private(set) var requests: [URLRequest] = []
    func set(_ mode: Mode) { self.mode = mode }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard let url = request.url, request.httpMethod == "GET", !request.httpShouldHandleCookies,
              request.value(forHTTPHeaderField: "Authorization") == nil else { throw AgentCheckError("Unexpected request") }
        func response(_ body: String, status: Int = 200) -> (Data, HTTPURLResponse) {
            (Data(body.utf8), HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                               headerFields: ["Retry-After": "42"])!)
        }
        let key = request.value(forHTTPHeaderField: "X-API-Key")
        if url.path == "/api/panel/status" {
            guard key == nil, url.query == nil else { throw AgentCheckError("Public probe carried key") }
            if case .wrongPanel = mode { return response("<html>login</html>") }
            return response(#"{"success":true,"data":{"registered":true,"version":"fixture"}}"#)
        }
        if url.path == "/api/accounts", key == "fixture-key", url.query == nil {
            if case .deniedList = mode { return response("denied", status: 403) }
            if case .duplicateMember = mode { return response(#"{"success":true,"data":{"accounts":[{"id":"x"},{"id":"x"}]}}"#) }
            if case .empty = mode { return response(#"{"success":true,"data":{"accounts":[],"providers":[]}}"#) }
            if case .missingAccounts = mode { return response(#"{"success":true,"data":{"providers":[]}}"#) }
            if case .bareArray = mode { return response(#"{"success":true,"data":[]}"#) }
            // Agent2API v3.7.7: api/accounts_list.rs -> account_store/store_view.rs::snapshot.
            return response(#"""
            {"success":true,"data":{
            "currentAccountId":"private-A","currentAccountIds":{"qoder":"private-A"},
            "providers":[{"id":"qoder","label":"Qoder private-C","count":2},{"id":"trae","label":"Trae","count":1}],
            "hiddenAccounts":{"total":0},"accounts":[
            {"id":"private-A","displayName":"Alpha","provider":"qoder","enabled":true,"email":"private-mail","editionLabel":"Pro"},
            {"id":"private-B","displayName":"Beta private-A","nickname":"Beta","provider":"qoder","editionLabel":"private-C Plus","needsRelogin":true},
            {"id":"private-C","displayName":"Idle","provider":"trae","enabled":false,"available":false}]}}
            """#)
        }
        if url.path == "/api/accounts/usage/snapshot", key == "fixture-key", url.query == nil {
            if case .quotaStatus(let code) = mode { return response("private-error", status: code) }
            if case .badQuota = mode { return response(#"{"success":true,"data":{"results":{}}}"#) }
            let ms = Int64(Date().timeIntervalSince1970) * 1000
            if case .staleQuota = mode {
                return response("""
                {"success":true,"data":{"results":[
                {"id":"private-A","at":\(ms),"stale":true,"usage":{"available":123}},
                {"id":"private-B","error":"private-error","lastUsage":{"available":555},"lastSuccessAt":\(ms)},
                {"id":"private-C","at":\(ms),"lastSuccessAt":\(ms - 86400000),"usage":{"available":6,"unit":"魔粒",
                "credits":[{"snapshot":true,"daily":true,"key":"used-today","used":9,"unit":"次"}]}}]}}
                """)
            }
            return response("""
            {"success":true,"data":{"results":[
            {"id":"private-B","at":\(ms),"usage":{"available":0,"unit":"魔粒","subscription":{"planName":"fixture-key"}}},
            {"id":"private-A","name":"private-name","error":null,"stale":false,"at":\(ms),"lastSuccessAt":\(ms),
             "requestId":"private-request","usage":{"available":"123.5","unit":"魔粒","subscription":{"planName":"Plus"},
             "credits":[{"key":"available","balance":123.5,"unit":"魔粒","snapshot":true},
             {"key":"frozen","balance":12,"unit":"魔粒","snapshot":true,"expireAt":\(ms + 10000)},
             {"key":"used-today","used":"7","unit":"次","daily":true,"snapshot":true},
             {"remain":0,"expireAt":\(ms + 20000)},{"remain":42,"expireAt":\(ms + 86400000)}]}},
            {"id":"private-other","usage":{"available":888},"at":\(ms)}],
            "dailyBurn":{"private-A":{"status":"normal","unit":"魔粒","used":"3.5","firstAt":\(ms),"currentAt":\(ms),"resets":1},
                         "private-B":{"status":"sampling","unit":"魔粒","used":0,"firstAt":\(ms),"currentAt":\(ms)}}}}
            """)
        }
        guard url.path == "/api/stats/summary", key == "fixture-key",
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            throw AgentCheckError("Wrong authenticated endpoint or key")
        }
        if case .status(let code) = mode { return response("private-error", status: code) }
        let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
        if query == ["range":"today", "view":"requestCount"] {
            return response(#"{"success":true,"data":{"range":"today","overview":{"requests":3}}}"#)
        }
        guard query["origin"] == "gateway", let range = query["range"], ["today", "month", "custom"].contains(range)
        else { throw AgentCheckError("Report scope") }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let end = query["endDate"] ?? formatter.string(from: Date())
        let start = query["startDate"] ?? (range == "today" ? end : String(end.prefix(8)) + "01")
        var origin = "gateway"
        var date = end
        let metrics = #""requests":3,"tokens":400,"success":2,"costUsd":1.25,"unpricedRequests":1,"cacheRate":1.25"#
        var rows = """
        {"date":"\(end)",\(metrics),"models":[
        {"model":"a","tokens":400,"requests":2,"costUsd":1.25,"unpricedRequests":0},
        {"model":"b","tokens":0,"requests":1,"costUsd":0,"unpricedRequests":1}]}
        """
        switch mode {
        case .wrongDate: date = "1999-12-31"
        case .embeddedID: rows = rows.replacingOccurrences(of: "\"model\":\"a\"", with: "\"model\":\"a private-A\"")
        case .wrongOrigin: origin = "all"
        case .duplicate: rows += "," + rows
        case .invalid: rows = rows.replacingOccurrences(of: "400", with: "-1")
        case .empty: rows = "{\"date\":\"\(end)\",\"requests\":0,\"tokens\":0,\"models\":[],\"unpricedRequests\":0,\"costUsd\":0}"
        default: break
        }
        if range == "custom", start != end {
            rows += ",{\"date\":\"\(start)\",\"requests\":0,\"tokens\":0,\"models\":[]}"
        }
        let alphaTokens = range == "today" ? 100 : range == "month" ? 300 : start == end ? 200 : 350
        var breakdown = """
        "providers":[{"id":"qoder","label":"Qoder","requests":3,"totalTokens":400}],
        "accounts":[{"id":"private-A","provider":"qoder","label":"Alpha","requests":1,"totalTokens":\(alphaTokens)},
        {"id":"private-B","provider":"qoder","label":"Beta","requests":2,"totalTokens":\(400 - alphaTokens)}],
        """
        if case .empty = mode { breakdown = #""providers":[],"accounts":[],"# }
        if case .incompleteToday = mode, range == "today" { breakdown = #""accounts":[],"# }
        return response("""
        {"success":true,"data":{"range":"\(range)","origin":"\(origin)","startDate":"\(start)","endDate":"\(date)",
        \(breakdown)"overview":{\(metrics)},"dailyTrend":[\(rows)],"apiKeys":[{"label":"private-label"}],"clientIps":["private-ip"]}}
        """)
    }
}

enum Agent2APIContractChecks {
    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw AgentCheckError(message) }
    }

    private static func checkQuotaShapes() throws {
        let payload = #"""
        {"results":[
          {"id":"points","at":1800000000000,"usage":{"unit":"  ","totalLeft":"15","available":39,
            "credits":[{"snapshot":true,"key":"available","balance":9,"unit":"魔粒"}]}},
          {"id":"explicitNull","at":1800000000000,"usage":{"totalLeft":null,"available":39}},
          {"id":"availableNull","at":1800000000000,"usage":{"available":null,"quotaSources":[{"id":"account","remaining":39}]}},
          {"id":"duplicate","at":1800000000000,"usage":{"available":1}},
          {"id":"duplicate","at":"bad","usage":{"available":2}},
          {"id":"mixed","at":1800000000000,"usage":{"windows":[false,{"balance":9,"unit":" credits "}]}},
          {"id":"burnOnly","at":1800000000000,"stale":true,"usage":{"available":100}},
          {"id":"account","at":1800000000000,"usage":{"quotaSources":[
              {"id":"account","localOnly":true,"remaining":75},
              {"id":"account","remaining":11,"unit":"credits"}]}},
          {"id":"cycle","at":1800000000000,"usage":{"windows":[{"remaining":50,"resetsAt":1800000010000}]}},
          {"id":"percent","at":1800000000000,"usage":{"unit":"%","available":73}},
          {"id":"wallet","at":1800000000000,"usage":{"credits":[{"snapshot":true,"key":"available","balance":9,"unit":"魔粒"}]}},
          {"id":"unlimited","at":1800000000000,"usage":{"unlimited":true,"available":0}},
          {"id":"broken","at":1800000000000,"usage":{"available":"12abc"}},
          {"id":"malformed","at":1800000000000,"usage":{"windows":false}}
        ],"dailyBurn":{
          "burnOnly":{"status":"normal","unit":"credits","used":5,"firstAt":1800000000000,"currentAt":1800000000000,"resets":1},
          "points":{"status":"normal","unit":"credits","used":5,"firstAt":1799913600000,"currentAt":1800000000000,"resets":0}
        }}
        """#
        let snapshot = try JSONDecoder().decode(AgentQuotaSnapshot.self, from: Data(payload.utf8))
        func read(_ id: String) -> Agent2APIQuota {
            snapshot.quota(for: id, now: Date(timeIntervalSince1970: 1800000000), calendar: .current, safe: { $0 })
        }
        try check(read("points").available == AgentQuotaAmount(value: 15, unit: "积分") &&
                  read("account").available == AgentQuotaAmount(value: 11, unit: "积分") &&
                  read("wallet").available == nil, "Quota source precedence")
        try check(read("mixed").available == AgentQuotaAmount(value: 9, unit: "积分")
                  && read("duplicate").state == .unavailable, "Mixed arrays and malformed duplicate rows")
        let burnOnly = read("burnOnly")
        try check(burnOnly.state == .stale && burnOnly.available == nil && burnOnly.burn?.amount.value == 5
                  && burnOnly.burn?.resets == 1 && burnOnly.valid && read("points").burn == nil,
                  "Consumption uses its own sample dates even if the balance is stale")
        try check(read("unlimited").unlimited && read("unlimited").available == nil, "Unlimited is not zero")
        for id in ["cycle", "percent", "broken", "malformed", "explicitNull", "availableNull", "duplicate"] {
            try check(read(id).available == nil, "Ambiguous or invalid scalar balance")
        }
    }

    @MainActor static func run() async throws {
        try checkQuotaShapes()
        let client = AgentFixture()
        let registry = ProviderAdapterRegistry.production(client: client)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("relay.json")
        let repository = try FileLocalRepository(fileURL: url)
        let credentials = InMemoryCredentialStore()
        let service = AccountService(repository: repository, credentialStore: credentials, adapters: registry, calendar: calendar)
        let draft = AccountDraft(displayName: "agent-fixture", providerKind: .agent2api,
            baseURL: "http://127.0.0.1:3065/v1?discard=1", credential: ProviderCredential(secret: "fixture-key"))
        await client.set(.wrongPanel)
        do {
            _ = try await service.probe(draft)
            throw AgentCheckError("Accepted wrong panel")
        } catch ProviderError.incompatibleResponse {}
        try check(await client.requests.count == 1, "Wrong service must not get the secret")
        await client.set(.normal)
        let probe = try await service.probe(draft)
        try check(probe.agent2api?.members.count == 3 && probe.agent2api?.members.last?.providerLabel == "Trae",
                  "Probe reads data.accounts and directory labels even for idle channels")
        let probeCount = await client.requests.count
        let account = try await service.addAccount(draft)
        try check(account.lowBalanceThreshold == nil && account.siteOrigin.absoluteString == "http://127.0.0.1:3065",
                  "Gateway address or threshold")
        let reopened = try FileLocalRepository(fileURL: url)
        let data = try reopened.syncData()
        guard let snapshot = data.snapshots.first, let report = snapshot.agent2api else { throw AgentCheckError("Missing report") }
        try check(snapshot.todaySpend == nil && snapshot.balance == nil && snapshot.monthSpend == nil &&
                  report.today.estimatedUSD == nil && report.today.tokens == 400 && report.month.success == 2 &&
                  report.today.cacheRate == Decimal(string: "1.25") && RelayNumberFormatter.percent(report.today.cacheRate!) == "125.00%", "Partial pricing or monthly totals")
        try check(snapshot.modelUsages?.first?.spend?.amount == Decimal(string: "1.25") &&
                  snapshot.modelUsages?.last?.spend == nil && snapshot.modelUsages?.last?.tokenCount == 0,
                  "Model prices, zero tokens and unknown estimates")
        try check(data.dailyUsage.count == 2 && data.dailyUsage.allSatisfy { $0.spend == nil && $0.agent2api?.requests == 3 && $0.agent2api?.cacheRate == Decimal(string: "1.25") },
                  "Seed and skip synthetic history")
        let backup = try DataTransferService.exportBackup(data)
        let restored = try DataTransferService.decodeBackup(backup)
        let config = try DataTransferService.exportConfiguration(data)
        _ = try DataTransferService.previewConfiguration(config, existingAccountIDs: [])
        let csv = try DataTransferService.exportUsageCSV(data, from: .distantPast, through: Date())
        try check(restored.dailyUsage == data.dailyUsage && restored.snapshots.first?.agent2api == report &&
                  !String(decoding: csv, as: UTF8.self).contains("agent-fixture"), "Backup and monetary CSV")
        for bytes in [backup, config, try Data(contentsOf: url)] {
            let text = String(decoding: bytes, as: UTF8.self)
            try check(!text.contains("fixture-key") && !text.contains("private-") && !text.contains("discard"), "Leaked fields")
        }
        let store = RelayStore(repository: reopened, credentialStore: credentials, adapters: registry,
                               calendar: calendar, automaticallyRefresh: false)
        store.updateTemporalPresentation(at: snapshot.fetchedAt)
        try check(store.agentUsage(for: [account.id])?.requests == 3 && store.todaySpendTotalCNY.value == nil &&
                  store.accountDetail(for: account.id.uuidString)?.spendPoints.map(\.amount) == [400,400], "Dashboard projection")
        let children = store.dashboardAccounts
        guard let alpha = children.first(where: { $0.name == "Alpha" }), let uid = alpha.externalID,
              let idle = children.first(where: { $0.name == "Idle" }) else { throw AgentCheckError("Directory membership") }
        try check(children.count == 3 && alpha.parentAccountID == account.id && alpha.agentToday?.tokens == 100
                  && report.monthAccounts?[uid]?.tokens == 300 && idle.agentToday == nil && idle.disabled,
                  "Independent day/month readings and idle accounts")
        guard let quota = alpha.agentMember?.quota, let sampled = quota.sampledAt,
              let beta = children.first(where: { $0.name == "Beta" }), let idleID = idle.externalID else {
            throw AgentCheckError("Missing account quota or identity")
        }
        try check(quota.available == AgentQuotaAmount(value: 123.5, unit: "魔粒") && quota.frozen?.value == 12
                  && quota.dailyUsed == AgentQuotaAmount(value: 7, unit: "次")
                  && quota.burn?.amount == AgentQuotaAmount(value: 3.5, unit: "魔粒"),
                  "Wallet, frozen balance, daily count and daily burn are independent")
        try check(quota.plan == "Plus" && alpha.agentMember?.edition == "Pro"
                  && quota.nextPackExpiry == sampled.addingTimeInterval(86400)
                  && beta.agentMember?.quota?.available?.value == 0 && beta.agentMember?.quota?.burn == nil
                  && beta.agentMember?.quota?.plan == nil && beta.agentMember?.edition == nil, "Plan, expiry, redaction and real zero")
        try check(idle.agentMember?.quota?.state == .missing && report.todayAccounts?[idleID] == nil
                  && report.missingActivity(monthly: false) == .idle, "Missing balance is independent of idle status")
        let partialTraffic = Agent2APIUsage(requests: 6, tokens: 400, success: 2, cacheRate: nil,
                                           unpricedRequests: nil, estimatedUSD: nil)
        try check(AgentMissingActivity(total: partialTraffic, rows: report.todayAccounts) == .zeroTokens(unmatchedRequests: 3)
                  && AgentMissingActivity(total: partialTraffic, rows: nil) == .unknown,
                  "Unassigned failed requests do not hide a reconciled token count")
        let detail = store.accountDetail(for: alpha.id)
        try check(detail?.spendPoints.map(\.amount) == [200, 100] && detail?.modelUsages.isEmpty == true
                  && !alpha.showsModelUsage && store.accountDetail(for: idle.id)?.spendPoints.map(\.amount) == [0, 0],
                  "Child history never falls back to gateway or multi-day aggregates")
        let site = SiteAccountGroup.groups(parents: store.accounts, dashboardAccounts: children,
            configurations: store.accountConfigurations, query: "Alpha").first
        let section = site?.sections.first
        try check(site?.accounts.count == 3 && section?.title == "Qoder" && section?.matches.count == 1
                  && section?.accounts.count == 2 && section?.agentUsage?.tokens == 400 && site?.warningCount == 1,
                  "Search preserves full channel and site totals")
        let disabled = AccountHealthPresentation(account: idle, health: store.health(for: account.id))
        try check(idle.status == .inactive("已停用") && disabled.isInactive && disabled.summary == "已停用"
                  && store.accountDetail(for: idle.id)?.account.status == idle.status
                  && beta.status == .error("需要重新登录") && section?.warningCount == 1 && store.hasAnyWarning,
                  "Explicit disablement is neutral while a sibling still needs login")
        try check(section?.agentBalance == quota.available, "Channel balance includes all accounts")
        let home = AgentQuotaPresentation(AgentDashboardQuota([alpha]), hidden: false)
        try check(home.compact == "123.50 魔粒" && home.consumption == "今日已记录 3.50 魔粒",
                  "The home row displays wallet units, not tokens, requests or daily counts")
        var freshBurn = alpha
        freshBurn.agentCachedAt = sampled.addingTimeInterval(-900)
        freshBurn.agentBurnPartial = false
        freshBurn.agentBurnCachedAt = nil
        let freshBurnHome = AgentQuotaPresentation(AgentDashboardQuota([freshBurn]), hidden: false)
        try check(freshBurnHome.cached && !freshBurnHome.burnCached && freshBurnHome.consumption == "今日消耗 3.50 魔粒",
                  "A cached balance does not mark current consumption as cached")
        let channel = AgentQuotaPresentation(AgentDashboardQuota(section?.accounts ?? []), hidden: false)
        try check(channel.compact == "123.50 魔粒" && channel.consumption == "今日已记录 3.50 魔粒",
                  "Partial consumption keeps the measured reading")
        var older = alpha
        older.agentCachedAt = sampled.addingTimeInterval(-900)
        older.agentBurnCachedAt = sampled.addingTimeInterval(-600)
        older.agentBalance = AgentQuotaAmount(value: 16000, unit: "积分")
        older.agentDailyBurn = AgentQuotaAmount(value: 0, unit: "积分")
        var peer = idle
        peer.agentBalance = AgentQuotaAmount(value: 2500, unit: "积分")
        peer.agentDailyBurn = AgentQuotaAmount(value: 0, unit: "积分")
        let total = AgentDashboardQuota([older, peer])
        let visible = AgentQuotaPresentation(total, hidden: false)
        try check(visible.compact == "18.50K 积分" && visible.cached && visible.full.contains("缓存采样")
                  && visible.burnCached && visible.consumptionHelp.contains("缓存采样")
                  && visible.consumption == "今日已记录 0.00 积分", "Same-unit site total and measured zero with cached samples")
        let hidden = AgentQuotaPresentation(total, hidden: true)
        try check(hidden.compact == "••••" && hidden.full == "••••" && !hidden.cached
                  && !hidden.burnCached && hidden.consumptionHelp == hidden.consumption
                  && hidden.consumption == "今日消耗 ••••", "Mask quota and consumption including help text")
        var unknown = peer
        unknown.agentMember = Agent2APIMember(key: idleID, name: "Unknown", provider: "unknown", providerLabel: "未知渠道",
            enabled: true, available: true, needsRelogin: false)
        try check(AgentDashboardQuota([older, unknown]).available?.value == 18500
                  && AgentDashboardQuota([older, unknown], channel: true).available == nil,
                  "Unknown channel identity does not hide the complete site balance")
        var other = beta
        other.agentBalance = AgentQuotaAmount(value: 1, unit: "次")
        try check(SiteAccountSection(id: "test", title: "", accounts: [alpha, other], matches: [alpha]).agentBalance == nil,
                  "Never add different units")
        try check(SiteAccountSection(id: "test", title: "", accounts: [alpha, idle], matches: [alpha]).agentBalance == nil,
                  "Never show an incomplete channel balance")
        store.updateTemporalPresentation(at: snapshot.fetchedAt.addingTimeInterval(86400))
        try check(store.dashboardAccounts.first { $0.id == idle.id }?.status == .warning("使用上次成功数据"),
                  "A disabled account must not mask a stale gateway")
        try check(store.dashboardAccounts.allSatisfy { $0.agentToday == nil && $0.agentChannelToday == nil && $0.agentBalance == nil },
                  "Previous day is not shown as live usage")
        try check(store.agentUsage(for: [account.id]) == nil, "Stale day")
        let coordinator = RefreshCoordinator(repository: reopened, credentialStore: credentials, adapters: registry,
                                             calendar: calendar, maxRetryCount: 0)
        coordinator.startHistoryBackfill(accountID: account.id, days: 30)
        for _ in 0..<30000 {
            if coordinator.historyBackfillStates[account.id]?.isActive == false { break }
            await Task.yield()
        }
        try check(coordinator.historyBackfillStates[account.id]?.availableDays == 1, "Batch history")
        let calls = Array((await client.requests).dropFirst(probeCount))
        try check(calls.count == 10 && calls.filter { $0.url?.path == "/api/accounts" }.count == 1 &&
                  calls.filter { $0.url?.path == "/api/accounts/usage/snapshot" }.count == 1 &&
                  calls.filter { $0.url?.query?.contains("range=custom") == true }.count == 4,
                  "Read the directory and cached quotas once, never during history queries")
        let original = calls[2]
        var proposed = original
        proposed.url = URL(string: "http://127.0.0.1:3065/api/accounts/export")!
        try check(ProviderRedirectPolicy.redirectedRequest(original: original, proposed: proposed) == nil, "Redirect to other route")
        guard let directoryCall = calls.first(where: { $0.url?.path == "/api/accounts" }) else {
            throw AgentCheckError("Missing directory request")
        }
        try check(ProviderRedirectPolicy.redirectedRequest(original: directoryCall, proposed: proposed) == nil,
                  "Directory request may not redirect to export")
        guard let quotaCall = calls.first(where: { $0.url?.path == "/api/accounts/usage/snapshot" }) else {
            throw AgentCheckError("Missing quota request")
        }
        proposed.url = URL(string: "http://127.0.0.1:3065/api/accounts/usage/start")!
        try check(ProviderRedirectPolicy.redirectedRequest(original: quotaCall, proposed: proposed) == nil,
                  "Never start a balance query")
        proposed.url = URL(string: "http://127.0.0.1:3065/api/stats/summary?range=all")!
        try check(ProviderRedirectPolicy.redirectedRequest(original: original, proposed: proposed) == nil, "Redirect to other query")
        for target in ["http://gateway.invalid", "https://user@gateway.invalid"] {
            do {
                _ = try ProviderURLNormalizer.gatewayOrigin(from: URL(string: target)!)
                throw AgentCheckError("Accepted insecure address")
            } catch is ProviderError {}
        }
        do {
            try await service.updateAccount(accountID: account.id, displayName: "other", lowBalanceThreshold: nil,
                                             replacementBaseURL: "https://other.invalid")
            throw AgentCheckError("Sent old key to new site")
        } catch AccountServiceError.missingRequiredFields {}
        try check(await client.requests.count == probeCount + calls.count, "Site edit leaked a request")
        for mode in [AgentFixture.Mode.wrongDate, .wrongOrigin, .duplicate, .invalid, .duplicateMember,
                     .missingAccounts, .bareArray, .status(401), .status(403)] {
            await client.set(mode)
            let result = await coordinator.refreshAll()
            let expected: ProviderError
            switch mode {
            case .status(401): expected = .unauthorized
            case .status(403): expected = .forbidden
            default: expected = .incompatibleResponse
            }
            try check(result.first?.error == expected, "Unexpected report error")
            try check(try reopened.snapshot(accountID: account.id) == snapshot, "Failed refresh erased cached report")
        }
        for mode in [AgentFixture.Mode.quotaStatus(403), .quotaStatus(404), .badQuota] {
            await client.set(mode)
            let partial = await coordinator.refreshAll().first?.snapshot?.agent2api
            let expected: Agent2APIQuota.State
            if case .quotaStatus(403) = mode { expected = .denied } else { expected = .unavailable }
            try check(partial?.members.first?.quota?.state == expected && partial?.todayAccounts?[uid]?.tokens == 100,
                      "Optional quota failure must preserve independent activity")
        }
        await client.set(.staleQuota)
        let cached = await coordinator.refreshAll().first?.snapshot?.agent2api?.members
        try check(cached?.first?.quota?.state == .stale && cached?.first?.quota?.available == nil
                  && cached?.dropFirst().first?.quota?.state == .failed && cached?.last?.quota?.dailyUsed == nil,
                  "Stale, failed and yesterday's readings must not appear as today's figures")
        await client.set(.incompleteToday)
        let incomplete = await coordinator.refreshAll().first?.snapshot?.agent2api
        try check(incomplete?.missingActivity(monthly: false) == .unknown, "Missing breakdown cannot imply zero traffic")
        await client.set(.embeddedID)
        let redacted = await coordinator.refreshAll().first?.snapshot
        try check(redacted?.modelUsages == nil && redacted?.agent2api?.today.tokens == 400,
                  "Embedded account IDs in model names do not enter storage or discard totals")
        await client.set(.deniedList)
        let restricted = await coordinator.refreshAll().first?.snapshot?.agent2api
        try check(restricted?.directoryUnavailable == true && restricted?.members.count == 2 &&
                  restricted?.members.first?.key == uid && restricted?.missingActivity(monthly: false) == .idle,
                  "Restricted directory retains measured accounts and independent activity")
        store.updateTemporalPresentation(at: Date())
        try check(store.accountDetailState(for: idle.id).errorMessage != nil,
                  "Restricted directory cannot confirm account removal")
        await client.set(.empty)
        let zero = await coordinator.refreshAll().first?.snapshot
        try check(zero?.agent2api?.today.estimatedUSD == 0 && zero?.modelUsages == [] &&
                  zero?.agent2api?.members.isEmpty == true && zero?.agent2api?.directoryUnavailable == false,
                  "Explicit zero with a confirmed empty account list")
        store.updateTemporalPresentation(at: Date())
        if case .removed = store.accountDetailState(for: idle.id) {} else {
            throw AgentCheckError("Confirmed removal should close the account detail")
        }
        await client.set(.status(429))
        let limited = await coordinator.refreshAll()
        try check(limited.first?.error == .rateLimited(retryAfter: 42), "Retry-After")
        await client.set(.quotaStatus(429))
        let independent = RefreshCoordinator(repository: reopened, credentialStore: credentials, adapters: registry,
                                              calendar: calendar, maxRetryCount: 0)
        let quotaLimited = await independent.refreshAll()
        try check(quotaLimited.first?.error == .rateLimited(retryAfter: 42), "Quota Retry-After")
        print("PASSED: Agent2API gateway reports, account lifecycle, history, redaction and error isolation")
    }
}
