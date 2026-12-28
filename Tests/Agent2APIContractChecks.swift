import Foundation

private struct AgentCheckError: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

private actor AgentFixture: HTTPClient {
    enum Mode {
        case normal, empty, wrongDate, wrongOrigin, duplicate, invalid, status(Int), wrongPanel
        case deniedList, duplicateMember, missingAccounts, bareArray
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
            "providers":[{"id":"qoder","label":"Qoder","count":2},{"id":"trae","label":"Trae","count":1}],
            "hiddenAccounts":{"total":0},"accounts":[
            {"id":"private-A","displayName":"Alpha","provider":"qoder","enabled":true,"email":"private-mail"},
            {"id":"private-B","displayName":"Beta","provider":"qoder","needsRelogin":true},
            {"id":"private-C","displayName":"Idle","provider":"trae","enabled":false}]}}
            """#)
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
        let metrics = #""requests":3,"tokens":400,"success":2,"costUsd":1.25,"unpricedRequests":1,"cacheRate":0.25"#
        var rows = """
        {"date":"\(end)",\(metrics),"models":[
        {"model":"a","tokens":400,"requests":2,"costUsd":1.25,"unpricedRequests":0},
        {"model":"b","tokens":0,"requests":1,"costUsd":0,"unpricedRequests":1}]}
        """
        switch mode {
        case .wrongDate: date = "1999-12-31"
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

    @MainActor static func run() async throws {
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
                  report.today.cacheRate == Decimal(string: "0.25"), "Partial pricing or monthly totals")
        try check(snapshot.modelUsages?.first?.spend?.amount == Decimal(string: "1.25") &&
                  snapshot.modelUsages?.last?.spend == nil && snapshot.modelUsages?.last?.tokenCount == 0,
                  "Model prices, zero tokens and unknown estimates")
        try check(data.dailyUsage.count == 2 && data.dailyUsage.allSatisfy { $0.spend == nil && $0.agent2api?.requests == 3 },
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
        let detail = store.accountDetail(for: alpha.id)
        try check(detail?.spendPoints.map(\.amount) == [200, 100] && detail?.modelUsages.isEmpty == true
                  && !alpha.showsModelUsage && store.accountDetail(for: idle.id)?.spendPoints.isEmpty == true,
                  "Child history never falls back to gateway or multi-day aggregates")
        let site = SiteAccountGroup.groups(parents: store.accounts, dashboardAccounts: children,
            configurations: store.accountConfigurations, query: "Alpha").first
        let section = site?.sections.first
        try check(site?.accounts.count == 3 && section?.title == "Qoder" && section?.matches.count == 1
                  && section?.accounts.count == 2 && section?.agentUsage?.tokens == 400 && site?.warningCount == 2,
                  "Search preserves full channel and site totals")
        store.updateTemporalPresentation(at: snapshot.fetchedAt.addingTimeInterval(86400))
        try check(store.dashboardAccounts.allSatisfy { $0.agentToday == nil && $0.agentChannelToday == nil },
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
        try check(calls.count == 9 && calls.filter { $0.url?.path == "/api/accounts" }.count == 1 &&
                  calls.filter { $0.url?.query?.contains("range=custom") == true }.count == 4,
                  "One directory read, plus one range and one active-day read per history query")
        let original = calls[2]
        var proposed = original
        proposed.url = URL(string: "http://127.0.0.1:3065/api/accounts/export")!
        try check(ProviderRedirectPolicy.redirectedRequest(original: original, proposed: proposed) == nil, "Redirect to other route")
        guard let directoryCall = calls.first(where: { $0.url?.path == "/api/accounts" }) else {
            throw AgentCheckError("Missing directory request")
        }
        try check(ProviderRedirectPolicy.redirectedRequest(original: directoryCall, proposed: proposed) == nil,
                  "Directory request may not redirect to export")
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
        await client.set(.deniedList)
        let restricted = await coordinator.refreshAll().first?.snapshot?.agent2api
        try check(restricted?.directoryUnavailable == true && restricted?.members.count == 2 &&
                  restricted?.members.first?.key == uid, "Restricted directory retains measured accounts and stable IDs")
        await client.set(.empty)
        let zero = await coordinator.refreshAll().first?.snapshot
        try check(zero?.agent2api?.today.estimatedUSD == 0 && zero?.modelUsages == [] &&
                  zero?.agent2api?.members.isEmpty == true && zero?.agent2api?.directoryUnavailable == false,
                  "Explicit zero with a confirmed empty account list")
        await client.set(.status(429))
        let limited = await coordinator.refreshAll()
        try check(limited.first?.error == .rateLimited(retryAfter: 42), "Retry-After")
        print("PASSED: Agent2API gateway reports, account lifecycle, history, redaction and error isolation")
    }
}
