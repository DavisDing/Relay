import Foundation

private struct WorkBuddyCheckFailure: Error, CustomStringConvertible {
    let description: String
}

private func workBuddyVerify(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw WorkBuddyCheckFailure(description: message) }
}

private actor WorkBuddyFixtureClient: HTTPClient {
    private var statusPayloads: [Data]
    private(set) var requests: [URLRequest] = []

    private let wrongWindow: Bool
    private let since: String
    private var codes: [Int]
    init(statusPayloads: [Data], codes: [Int] = [], wrongWindow: Bool = false, since: String = "2020-01-01T00") {
        self.wrongWindow = wrongWindow
        self.since = since
        self.codes = codes
        self.statusPayloads = statusPayloads
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        guard let url = request.url else { throw WorkBuddyCheckFailure(description: "missing request URL") }
        switch url.path {
        case "/status":
            guard !statusPayloads.isEmpty else {
                throw WorkBuddyCheckFailure(description: "unexpected third status request")
            }
            let payload = statusPayloads.removeFirst()
            return (payload, response(for: url))
        case "/healthz":
            return (Data(#"{"service":"workbuddy2api"}"#.utf8), HTTPURLResponse(url: url, statusCode: 503, httpVersion: nil, headerFields: nil)!)
        case "/panel/api/usage":
            let code = codes.isEmpty ? 200 : codes.removeFirst()
            let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: ["Retry-After": "42"])!
            guard code == 200, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.map(\.name) == ["from", "to"] else { return (Data(), response) }
            let dates = items.map { ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double($0.value!)!)) }
            let metrics: [String: Any] = ["requests": 3, "errors": 1, "prompt_tokens": 1600, "completion_tokens": 400,
                "total_tokens": 2000, "cache_hit_tokens": 1, "cache_miss_tokens": 3, "cache_hit_rate": 25,
                "credits": 0.5, "credit_samples": 2, "credit_tokens": 1000]
            var model = metrics
            model["key"] = "panel-model"
            let payload: [String: Any] = ["window_from": wrongWindow ? dates[1] : dates[0], "window_to": dates[1],
                "since": since, "totals": metrics, "by_model": [model],
                "by_account": [["key": "a-1", "realm": "cn", "requests": 2, "credits": 0, "credit_samples": 1],
                               ["key": "removed", "requests": 1, "credits": 0.5, "credit_samples": 1]],
                "last_error": "", "secret": "never-store-this"]
            return (try JSONSerialization.data(withJSONObject: payload), response)
        default:
            throw WorkBuddyCheckFailure(description: "unexpected endpoint " + url.path)
        }
    }

    private func response(for url: URL) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
}

enum WorkBuddy2APIContractChecks {
    @MainActor static func run() async throws {
        let status = Data(#"""
        {"credits":{"available":100,"snapshot":999},"accounts":[
          {"uid":"a-1","realm":"cn","nickname":"alpha","credits":100,"credits_total":200,"paused":true,
           "disabled":false,"cooling":false,"auth_state":"ok","credits_earliest_expiry":"2027-01-10T12:00:00+08:00"},
          {"uid":"b","credits":0,"credits_raw":899,"disabled":true,"auth_state":"reauth","cooling":false}]}
        """#.utf8)
        let client = WorkBuddyFixtureClient(statusPayloads: [status, status])
        let adapter = WorkBuddy2APIAdapter(client: client)
        let account = AccountConfiguration(displayName: "Panel", providerKind: .workbuddy2api,
            siteOrigin: URL(string: "https://gateway.example.invalid/panel/?ignore=1")!)
        let credential = ProviderCredential(secret: "offline-only")
        let rate = try await adapter.fetchAccountRate(for: account, credential: credential)
        try await adapter.validateAccount(account, credential: credential)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let now = ISO8601DateFormatter().date(from: "2026-03-09T12:00:00Z")!
        let current = try await adapter.fetchSnapshot(for: account, credential: credential, rate: rate,
                                                       now: now, calendar: calendar)
        try workBuddyVerify(current.creditMetrics?.available == 100 && current.balance == nil && current.todaySpend == nil,
                            "Paused credits count, disabled credits_raw and monetary balance do not")
        try workBuddyVerify(current.subAccounts?.first?.paused == true && current.subAccounts?.first?.panelInfo?.total == 200
            && current.subAccounts?.first?.panelInfo?.expiry != nil, "Panel details")
        let today = current.workBuddy?.today
        try workBuddyVerify(today?.from == calendar.startOfDay(for: now) && current.workBuddy?.month?.from ==
            calendar.dateInterval(of: .month, for: now)?.start && current.workBuddy?.month?.models == nil, "Day and month windows")
        try workBuddyVerify(today?.metrics(uid: "a-1")?.points == 0 && today?.metrics(uid: "a-1", realm: "global") == nil
            && today?.metrics(uid: "missing") == nil, "Known zero and UID isolation")
        try workBuddyVerify(WorkBuddyMetrics(requests: 1, credits: 0, creditSamples: 0).points == nil,
                            "No credit samples cannot imply zero")
        let row = ModelAnalysisService.analyze(DailyModelUsageService.panelModels(today) ?? []).rows.first
        try workBuddyVerify(row?.unitAmount == 500 && row?.item.cacheHitRate == Decimal(string: "0.25")
                && row?.spendShare == nil && row?.costPerMillionTokens == nil, "Sample denominator, cache ratio, partial share")
        let history = try await adapter.fetchDailyUsage(for: account, credential: credential, rate: rate,
            endingAt: now, days: 7, calendar: calendar)
        try workBuddyVerify(history.count == 6 && history.first?.workBuddy?.to == calendar.startOfDay(for: now).addingTimeInterval(-1)
            && history[0].workBuddy!.to.timeIntervalSince(history[0].day) == 23 * 3600 - 1, "Closed local day handles DST")
        let requests = await client.requests
        try workBuddyVerify(requests.count == 11 && requests.allSatisfy { $0.httpMethod == "GET" }, "Read-only routes")
        for request in requests {
            let path = request.url!.path
            try workBuddyVerify(["/status", "/healthz", "/panel/api/usage"].contains(path), "Only approved paths")
            let auth = request.value(forHTTPHeaderField: "Authorization")
            if path == "/healthz" { try workBuddyVerify(auth == nil, "No credentials on health"); continue }
            try workBuddyVerify(auth == "Bearer offline-only" && request.cachePolicy == .reloadIgnoringLocalCacheData
                    && request.value(forHTTPHeaderField: "Cache-Control") == "no-cache", "Fresh authenticated GET")
            let redirect = URLRequest(url: URL(string: "https://gateway.example.invalid/panel/api/config")!)
            try workBuddyVerify(ProviderRedirectPolicy.redirectedRequest(original: request, proposed: redirect) == nil,
                                "Same-origin redirects cannot expand panel access")
        }
        for (code, expected) in [(403, WorkBuddyReport.Issue.denied), (404, .unsupported), (429, .limited), (500, .unavailable)] {
            let failed = WorkBuddyFixtureClient(statusPayloads: [status], codes: [code])
            let partial = try await WorkBuddy2APIAdapter(client: failed).fetchSnapshot(for: account,
                credential: credential, rate: rate, now: now, calendar: calendar)
            let sent = await failed.requests.count
            try workBuddyVerify(partial.accountFreshness == .partial && partial.creditMetrics?.available == 100 && partial.workBuddy?.issue == expected
                && partial.workBuddy?.today == nil && sent == 2, "Usage failure retains balance and stops requests")
            if code == 429 { try workBuddyVerify(partial.workBuddy?.retryAfter == 42, "Optional Retry-After") }
        }
        let mismatched = WorkBuddyFixtureClient(statusPayloads: [status], wrongWindow: true)
        let badEcho = try await WorkBuddy2APIAdapter(client: mismatched).fetchSnapshot(for: account,
            credential: credential, rate: rate, now: now, calendar: calendar)
        try workBuddyVerify(badEcho.workBuddy?.issue == .invalid && badEcho.creditMetrics?.available == 100,
                            "A substituted time window cannot masquerade as today's usage")
        let empty = Data(#"{"accounts":[],"credits":{"available":0}}"#.utf8)
        let emptyAdapter = WorkBuddy2APIAdapter(client: WorkBuddyFixtureClient(statusPayloads: [empty, empty], codes: [200, 501]))
        try await emptyAdapter.validateAccount(account, credential: credential)
        let emptyPool = try await emptyAdapter.fetchSnapshot(for: account, credential: credential, rate: rate,
                                                              now: now, calendar: calendar)
        try workBuddyVerify(emptyPool.accountFreshness == .partial && emptyPool.subAccounts == [] && emptyPool.workBuddy?.today != nil &&
            emptyPool.workBuddy?.month == nil && emptyPool.workBuddy?.issue == .unsupported,
            "An empty pool may have daily history even when the month request fails")
        let duplicate = Data(#"{"accounts":[{"uid":"a","disabled":false,"cooling":false},{"uid":"a","disabled":true,"cooling":false}]}"#.utf8)
        do {
            try await WorkBuddy2APIAdapter(client: WorkBuddyFixtureClient(statusPayloads: [duplicate]))
                .validateAccount(account, credential: credential)
            throw WorkBuddyCheckFailure(description: "Duplicate status UID accepted")
        } catch ProviderError.incompatibleResponse {}
        var saved = account
        saved.siteOrigin = try ProviderURLNormalizer.gatewayOrigin(from: account.siteOrigin)
        try await verifyMonthlyCoverage(account: saved, rate: rate, calendar: calendar, now: now)
        try await verifyBackfill(account: saved, current: current, calendar: calendar)
        try await verifyDayClosure(account: saved, current: current, calendar: calendar, status: status)
        try await verifyInitialBackfill(gateway: saved, status: status, calendar: calendar, now: now)
        let data = RelaySyncData(accounts: [saved], snapshots: [current], dailyUsage: history, settings: RelaySettings())
        let bytes = try DataTransferService.exportBackup(data)
        let restored = try DataTransferService.decodeBackup(bytes)
        var old = try JSONSerialization.jsonObject(with: bytes) as! [String: Any]
        old["schemaVersion"] = 1
        do {
            _ = try DataTransferService.decodeBackup(JSONSerialization.data(withJSONObject: old))
            throw WorkBuddyCheckFailure(description: "Old backup schema was accepted")
        } catch DataTransferError.unsupportedVersion {}
        let oldSync = RelaySyncData(schemaVersion: 1, accounts: [saved], snapshots: [], dailyUsage: [], settings: RelaySettings())
        do {
            _ = try SyncMerge.merge(data, oldSync)
            throw WorkBuddyCheckFailure(description: "Old sync schema was accepted")
        } catch LocalRepositoryError.unsupportedVersion {}
        let csv = try DataTransferService.exportUsageCSV(data, from: history.last!.day, through: now)
        try workBuddyVerify(restored.dailyUsage.first?.workBuddy == history.first?.workBuddy &&
            !String(decoding: bytes, as: UTF8.self).contains("never-store-this") &&
            !String(decoding: csv, as: UTF8.self).contains("workbuddy2api"), "Typed backup roundtrip, no raw fields or monetary CSV")
        print("PASSED: panel aggregated usage, UID scope, DST, sample costs, permissions, redirects and storage")
        try verifyWorkBuddyURLBoundary()
        try await verifySubAccountFailures()
    }

    @MainActor private static func verifyMonthlyCoverage(account: AccountConfiguration, rate: AccountRate,
                                                        calendar: Calendar, now: Date) async throws {
        func snapshot(since: String = "2026-03-05T00", available: Int = 100, auth: String = "ok",
                      paused: Bool = false, failures: Int = 0) async throws -> ProviderSnapshot {
            let status = Data("""
            {"credits":{"available":\(available)},"accounts":[{"uid":"a-1","credits":100,"auth_state":"\(auth)",
            "consecutive_fails":\(failures),"paused":\(paused),"disabled":false,"cooling":false}]}
            """.utf8)
            let client = WorkBuddyFixtureClient(statusPayloads: [status], since: since)
            return try await WorkBuddy2APIAdapter(client: client).fetchSnapshot(for: account,
                credential: ProviderCredential(secret: "fixture"), rate: rate, now: now, calendar: calendar)
        }
        let monthly = try await snapshot()
        try workBuddyVerify(monthly.freshness == .fresh && monthly.workBuddy?.healthMessage == nil &&
            monthly.workBuddy?.today?.partial == false && monthly.workBuddy?.month?.partial == true &&
            monthly.workBuddy?.month?.totals.points == 0.5 && monthly.workBuddy?.month?.totals.sampleNote != nil,
            "Incomplete monthly history retains measured usage and sample coverage without a health warning")

        let repository = InMemoryLocalRepository()
        try repository.upsertAccount(account)
        let store = RelayStore(repository: repository, credentialStore: InMemoryCredentialStore(),
            adapters: ProviderAdapterRegistry(adapters: []), calendar: calendar, automaticallyRefresh: false)
        func display(_ value: ProviderSnapshot) throws {
            try repository.commitRefresh(value, dailyUsage: value.todayRecord(for: .workbuddy2api, calendar: calendar))
            store.updateTemporalPresentation(at: now)
        }
        func cached(_ report: WorkBuddyReport?) -> ProviderSnapshot {
            ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
                requestCount: monthly.requestCount, capabilities: monthly.capabilities, freshness: .partial,
                fetchedAt: now, rate: rate, creditMetrics: monthly.creditMetrics, subAccounts: monthly.subAccounts,
                workBuddy: report)
        }
        for value in [monthly, cached(monthly.workBuddy)] {
            try display(value)
            try workBuddyVerify(store.health(for: account.id).freshness == .fresh && store.accounts.first?.status == .ok &&
                store.dashboardAccounts.first?.status == .ok && !store.hasAnyWarning,
                "Month coverage alone must not flag the gateway, child, or menu bar, including cached reports")
            let site = store.creditTotal(accountIDs: [account.id], consumed: true)
            let child = store.dashboardAccounts.first?.todayCreditUsage
            try workBuddyVerify(site.value == 0.5 && !site.isComplete && site.coverageNote == "积分样本 2/3" &&
                site.excludedAccountIDs.isEmpty && store.accounts.first?.todayCreditUsage == site &&
                child?.value == 0 && child?.isComplete == false && child?.coverageNote == "积分样本 1/2",
                "Partial samples retain measured gateway points and the child's measured zero independently")
            try workBuddyVerify(RelayNumberFormatter.creditConsumption(site, hidden: false).hasPrefix("今日已记录 ") &&
                RelayNumberFormatter.creditConsumption(child, hidden: false) == "今日已记录 0.00 积分" &&
                RelayNumberFormatter.creditConsumption(site, hidden: true) == "今日消耗 ••••",
                "Home distinguishes measured amounts, partial coverage and hidden amounts")
        }
        try display(try await snapshot(paused: true))
        guard let paused = store.dashboardAccounts.first else {
            throw WorkBuddyCheckFailure(description: "Missing paused child")
        }
        let presentation = AccountHealthPresentation(account: paused, health: store.health(for: account.id))
        let group = SiteAccountGroup.groups(parents: store.accounts, dashboardAccounts: store.dashboardAccounts,
            configurations: store.accountConfigurations).first
        try workBuddyVerify(paused.status == .inactive("暂停选号") && paused.availablePoints == 100 &&
            presentation.isInactive && presentation.summary == "暂停选号" && presentation.detail.contains("暂停选号") &&
            store.accountDetail(for: paused.id)?.account.status == paused.status &&
            group?.warningCount == 0 && group?.sections.first?.warningCount == 0 && !store.hasAnyWarning,
            "A pause alone preserves points and status without region, site or menu alerts")
        try display(try await snapshot(paused: true, failures: 2))
        try workBuddyVerify(store.dashboardAccounts.first?.status == .error("连续失败 2 次") && store.hasAnyWarning,
            "A pause must not hide current call failures")
        try display(try await snapshot(paused: true))
        store.updateTemporalPresentation(at: now.addingTimeInterval(86400))
        try workBuddyVerify(store.health(for: account.id).freshness == .stale && store.hasAnyWarning, "Expired cache still warns")
        try workBuddyVerify(store.creditTotal(consumed: true).value == nil &&
            store.dashboardAccounts.first?.consumedPointsToday == nil, "Old usage cannot become today's credits")
        let reauth = try await snapshot(auth: "reauth", paused: true)
        try display(reauth)
        try workBuddyVerify(store.dashboardAccounts.first?.status == .error("需要重新登录") && store.hasAnyWarning,
            "A real child authentication problem remains visible")
        let day = try await snapshot(since: "2026-03-09T09")
        try display(day)
        try workBuddyVerify(store.creditTotal(consumed: true).value == 0.5 &&
            store.creditTotal(consumed: true).coverageNote?.contains("今日用量仅部分覆盖") == true && store.hasAnyWarning,
            "Incomplete time coverage preserves measured usage and still warns")
        let mismatch = try await snapshot(available: 99)
        var storage = monthly.workBuddy
        storage?.month?.storageWarning = true
        var reset = monthly.workBuddy
        reset?.issue = .reset
        for value in [day, mismatch, cached(storage), cached(reset)] {
            try display(value)
            try workBuddyVerify(value.freshness == .partial && store.health(for: account.id).freshness == .partial &&
                store.accounts.first?.status == .warning("部分指标不可用") && store.hasAnyWarning,
                "Daily coverage, unverified balance, storage and recorder errors must still warn")
        }
        print("PASSED: panel monthly coverage isolated from account health, child and menu warnings")
    }

    @MainActor private static func verifyInitialBackfill(gateway: AccountConfiguration, status: Data,
                                                         calendar: Calendar, now: Date) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("relay-initial-backfill-\(UUID())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("relay-local-v1.json")
        try FileLocalRepository(fileURL: url).upsertAccount(gateway)
        let reopened = try FileLocalRepository(fileURL: url)
        let credentials = InMemoryCredentialStore()
        try await credentials.save(ProviderCredential(secret: "fixture"), reference: gateway.credentialReference)
        let client = WorkBuddyFixtureClient(statusPayloads: [status, status, status, status], codes: [403, 200, 501])
        let coordinator = RefreshCoordinator(repository: reopened, credentialStore: credentials,
            adapters: ProviderAdapterRegistry(adapters: [WorkBuddy2APIAdapter(client: client)]),
            calendar: calendar, clock: RefreshClock(now: { now }))
        let first = await coordinator.refreshAll()
        try workBuddyVerify(first.count == 1 && first.first?.snapshot?.workBuddy?.issue == .denied,
                            "A failed usage read leaves the configured gateway ready to retry")
        let partial = await coordinator.refreshAll()
        let interim = try reopened.dailyUsage(accountID: gateway.id)
        try workBuddyVerify(partial.first?.snapshot?.workBuddy?.issue == .unsupported && interim.count == 1 &&
            coordinator.historyBackfillStates[gateway.id] == nil, "Month failure preserves today and defers history")
        _ = await coordinator.refreshAll()
        for _ in 0..<30000 {
            if coordinator.historyBackfillStates[gateway.id]?.isActive == false { break }
            await Task.yield()
        }
        _ = await coordinator.refreshAll()
        let refreshed = try FileLocalRepository(fileURL: url)
        let days = try refreshed.dailyUsage(accountID: gateway.id)
        let requests = await client.requests.count
        try workBuddyVerify(requests == 17 && days.count == 7 &&
            days.allSatisfy { $0.spend == nil && $0.workBuddy?.totals.points == 0.5 },
            "Seed a week of panel usage once after the first successful refresh")
        print("PASSED: panel refresh retries and initial seven-day backfill")
    }

    @MainActor private static func verifyDayClosure(account: AccountConfiguration, current: ProviderSnapshot,
                                                   calendar: Calendar, status: Data) async throws {
        let repository = InMemoryLocalRepository()
        let credentials = InMemoryCredentialStore()
        try repository.upsertAccount(account)
        try await credentials.save(ProviderCredential(secret: "fixture"), reference: account.credentialReference)
        let yesterday = current.todayRecord(for: account.providerKind, calendar: calendar)!
        try repository.commitRefresh(current, dailyUsage: yesterday)
        let now = calendar.date(byAdding: .day, value: 1, to: current.fetchedAt)!
        let client = WorkBuddyFixtureClient(statusPayloads: [status, status, status], codes: [403])
        let coordinator = RefreshCoordinator(repository: repository, credentialStore: credentials,
            adapters: ProviderAdapterRegistry(adapters: [WorkBuddy2APIAdapter(client: client)]),
            calendar: calendar, clock: RefreshClock(now: { now }))
        let denied = await coordinator.refresh(accountID: account.id)
        try workBuddyVerify(denied.snapshot?.workBuddy?.issue == .denied &&
            denied.snapshot?.workBuddy?.month == current.workBuddy?.month &&
            coordinator.historyBackfillStates[account.id] == nil,
            "The first status-only refresh must preserve monthly cache without starting history")
        let success = await coordinator.refresh(accountID: account.id)
        for _ in 0..<30000 {
            if coordinator.historyBackfillStates[account.id]?.isActive == false { break }
            await Task.yield()
        }
        let history = try repository.dailyUsage(accountID: account.id, limit: nil)
        let closed = history.first { $0.id == yesterday.id }?.workBuddy
        try workBuddyVerify(success.isSuccess && history.count == 2 &&
            coordinator.historyBackfillStates[account.id]?.phase == .completed &&
            closed?.to == calendar.startOfDay(for: now).addingTimeInterval(-1),
            "First successful day query closes yesterday after midnight failure")
        _ = await coordinator.refresh(accountID: account.id)
        let requests = await client.requests
        try workBuddyVerify(requests.count == 9, "Ordinary same-day refresh must not query yesterday again")
    }

    @MainActor private static func verifyBackfill(account: AccountConfiguration, current: ProviderSnapshot,
                                                 calendar: Calendar) async throws {
        let repository = InMemoryLocalRepository()
        let credentials = InMemoryCredentialStore()
        try repository.upsertAccount(account)
        try await credentials.save(ProviderCredential(secret: "fixture"), reference: account.credentialReference)
        let today = current.todayRecord(for: account.providerKind, calendar: calendar)!
        try repository.commitRefresh(current, dailyUsage: today)
        let now = current.fetchedAt
        for (days, codes) in [(7, [200, 403]), (7, []), (30, [])] {
            let client = WorkBuddyFixtureClient(statusPayloads: [], codes: codes)
            let coordinator = RefreshCoordinator(repository: repository, credentialStore: credentials,
                adapters: ProviderAdapterRegistry(adapters: [WorkBuddy2APIAdapter(client: client)]),
                calendar: calendar, clock: RefreshClock(now: { now }))
            coordinator.startHistoryBackfill(accountID: account.id, days: days)
            for _ in 0..<30000 {
                if coordinator.historyBackfillStates[account.id]?.isActive == false { break }
                await Task.yield()
            }
            let records = try repository.dailyUsage(accountID: account.id, limit: nil)
            let state = coordinator.historyBackfillStates[account.id]
            let requests = await client.requests.count
            if codes.isEmpty {
                try workBuddyVerify(state?.phase == .completed && requests == days - 1 && records.count == days
                    && state?.availableDays == days - 1 && records.allSatisfy {
                        $0.spend == nil && $0.workBuddy?.metrics(uid: "a-1")?.points == 0 &&
                            $0.workBuddy?.models?.first?.key == "panel-model"
                    }, "Backfill must preserve daily UID and model dimensions")
            } else {
                try workBuddyVerify(state?.phase == .failed && requests == 2 && records.count == 1,
                    "A failed day cannot commit the preceding batch")
            }
            try workBuddyVerify(records.first(where: { $0.id == today.id }) == today, "Today's record is protected")
        }
    }

    private static func verifyWorkBuddyURLBoundary() throws {
        for raw in ["http://localhost:7863", "http://127.0.0.1:7863", "http://[::1]:7863", "https://gateway.example.invalid"] {
            _ = try ProviderURLNormalizer.gatewayOrigin(from: URL(string: raw)!)
        }
        for raw in ["http://192.168.1.20:7863", "http://gateway.example.invalid"] {
            do {
                _ = try ProviderURLNormalizer.gatewayOrigin(from: URL(string: raw)!)
                throw WorkBuddyCheckFailure(description: "non-loopback HTTP was accepted: \(raw)")
            } catch ProviderError.insecureBaseURL {
                continue
            }
        }
        print("PASSED: workbuddy2api loopback HTTP exception and remote HTTP rejection")
    }

    @MainActor private static func verifySubAccountFailures() async throws {
        func payload(failures: Int) throws -> Data {
            let children: [[String: Any]] = (1...5).map { index in
                ["uid": "fixture-\(index)", "nickname": "Child \(index)", "credits": 100,
                 "disabled": false, "auth_state": "ok", "cooling": false,
                 "consecutive_fails": index == 4 ? failures : 0,
                 "last_err": "retained historical error", "err_total": 3]
            }
            // Reproduce the observed contract: healthy includes a child with a
            // nonzero failure streak; last_err remains populated after recovery.
            return try JSONSerialization.data(withJSONObject: ["healthy": 5, "total": 5, "credits": ["available": 500], "accounts": children])
        }
        let failing = try payload(failures: 2)
        let recovered = try payload(failures: 0)
        let client = WorkBuddyFixtureClient(statusPayloads: [failing, Data(), recovered])
        let repository = InMemoryLocalRepository()
        let credentials = InMemoryCredentialStore()
        let account = AccountConfiguration(displayName: "Gateway state fixture", providerKind: .workbuddy2api,
                                           siteOrigin: URL(string: "https://gateway.example.invalid")!)
        try repository.upsertAccount(account)
        try await credentials.save(ProviderCredential(secret: "fixture-token"), reference: account.credentialReference)
        let adapters = ProviderAdapterRegistry(adapters: [WorkBuddy2APIAdapter(client: client)])
        let store = RelayStore(repository: repository, credentialStore: credentials, adapters: adapters, automaticallyRefresh: false)
        await store.refresh(accountID: account.id)
        let children = store.dashboardAccounts
        try workBuddyVerify(children.count == 5, "All gateway children remain visible")
        let childID = "\(account.id.uuidString):fixture-4"
        guard let failed = children.first(where: { $0.id == childID }) else {
            throw WorkBuddyCheckFailure(description: "Missing failing child")
        }
        try workBuddyVerify(failed.status == .error("连续失败 2 次") && failed.consecutiveFailures == 2,
                           "consecutive_fails must flag the individual account even with healthy=5 and no reason/disabled flag")
        try workBuddyVerify(children.filter { $0.status == .ok }.count == 4, "Historical last_err/err_total cannot mark healthy siblings as failed")
        try workBuddyVerify(store.hasAnyWarning, "Failing child participates in overall warning state")
        try workBuddyVerify(store.accounts.first?.status == .ok, "Successful gateway synchronization is independent from child call failure")
        try workBuddyVerify(store.creditTotal().value == 500, "Operational failure does not discard observed credit balances")
        try workBuddyVerify(store.accountDetail(for: childID)?.account.status == failed.status, "Home and detail share the same failed state")
        let presentation = AccountHealthPresentation(account: failed, health: store.health(for: account.id))
        try workBuddyVerify(presentation.summary == "连续失败 2 次" && presentation.subAccountStatusMessage == "连续失败 2 次",
                           "Home row and detail footer show child failure despite successful gateway refresh")
        try workBuddyVerify(presentation.detail.contains("子账户状态：连续失败 2 次") && presentation.detail.contains("网关同步：最近刷新成功"),
                           "Tooltip/accessibility distinguishes child failure from gateway synchronization")
        var refreshing = store.health(for: account.id)
        refreshing.phase = .refreshing
        try workBuddyVerify(AccountHealthPresentation(account: failed, health: refreshing).summary == presentation.summary,
                           "Refreshing the gateway must not hide a known child failure")

        let snapshot = try repository.snapshot(accountID: account.id)!
        let encoded = try JSONEncoder().encode(snapshot)
        try workBuddyVerify(!String(decoding: encoded, as: UTF8.self).contains("retained historical error"),
                           "Raw upstream last_err must not enter persisted snapshots")
        let persisted = try JSONDecoder().decode(ProviderSnapshot.self, from: encoded)
        try workBuddyVerify(persisted.subAccounts?.first(where: { $0.id == childID })?.consecutiveFailures == 2,
                           "Failure streak survives snapshot serialization")
        let reopened = RelayStore(repository: repository, credentialStore: credentials, adapters: adapters, automaticallyRefresh: false)
        try workBuddyVerify(reopened.accountDetail(for: childID)?.account.status == failed.status, "Reopened store retains failed child state")

        await store.refresh(accountID: account.id)
        try workBuddyVerify(store.accountDetail(for: childID)?.account.consecutiveFailures == 2,
                           "Gateway request failure retains the last known upstream failure streak")
        await store.refresh(accountID: account.id)
        try workBuddyVerify(store.dashboardAccounts.allSatisfy { $0.status == .ok && $0.consecutiveFailures == 0 },
                           "Zero current failure streak clears only after a successful refresh, even with retained last_err")
        try workBuddyVerify(!store.hasAnyWarning, "Recovered children clear overall warning state")
        let invalid = WorkBuddy2APIAdapter(client: WorkBuddyFixtureClient(statusPayloads: [try payload(failures: -1)]))
        do {
            _ = try await invalid.fetchSnapshot(for: account, credential: ProviderCredential(secret: "fixture"),
                                               rate: snapshot.rate, now: Date(), calendar: .current)
            throw WorkBuddyCheckFailure(description: "Negative failure streak was accepted")
        } catch ProviderError.incompatibleResponse {}
        print("PASSED: real-shaped wb2api consecutive_fails, healthy siblings, retained historical errors, shared status presentation, persistence and recovery")
    }
}
