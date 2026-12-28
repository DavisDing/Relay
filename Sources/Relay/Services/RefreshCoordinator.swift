import Foundation

public struct AccountRefreshResult: Sendable {
    public let accountID: UUID
    public let snapshot: ProviderSnapshot?
    public let error: ProviderError?
    public let isCancelled: Bool
    public var isSuccess: Bool { snapshot != nil && error == nil && !isCancelled }
    public init(accountID: UUID, snapshot: ProviderSnapshot?, error: ProviderError?, isCancelled: Bool = false) {
        self.accountID = accountID; self.snapshot = snapshot; self.error = error; self.isCancelled = isCancelled
    }
    public static func cancelled(_ id: UUID) -> Self {
        Self(accountID: id, snapshot: nil, error: nil, isCancelled: true)
    }
}

@MainActor
public final class RefreshCoordinator {
    private let repository: any LocalRepository
    private let credentialStore: any CredentialStore
    private let adapters: ProviderAdapterRegistry
    private let rateService: RateService
    private let calendar: Calendar
    private let maxRetryCount: Int
    private let clock: RefreshClock
    private let maxConcurrentAccounts: Int
    public private(set) var health: [UUID: AccountHealth] = [:]
    public var onHealthChange: ((UUID, AccountHealth) -> Void)?
    public var onResult: ((AccountRefreshResult) -> Void)?
    public var onRepositoryError: ((String) -> Void)?
    public private(set) var historyBackfillStates: [UUID: HistoryBackfillState] = [:]
    public var onHistoryBackfillChange: ((UUID, HistoryBackfillState) -> Void)?
    public var onHistoryBackfillCommit: ((UUID) -> Void)?
    private var historyBackfillTasks: [UUID: (UUID, Task<Void, Never>)] = [:]
    private lazy var historyRequestGate = HistoryBackfillRequestGate(maximum: maxConcurrentAccounts, clock: clock)
    private var healthBeforeRetry: [UUID: AccountHealth] = [:]
    private lazy var scheduler: RefreshScheduler = {
        let scheduler = RefreshScheduler(maxConcurrentAccounts: maxConcurrentAccounts, clock: clock, attemptOperation: { [weak self] account, force, attempt in
            guard let self else { return .completed(.cancelled(account.id)) }
            return await self.execute(account: account, forceRateRefresh: force, attempt: attempt)
        })
        scheduler.onCancellation = { [weak self] id in
            guard let self, let previous = self.healthBeforeRetry.removeValue(forKey: id) else { return }
            self.restoreFailureState(id, from: previous)
        }
        scheduler.onPhaseChange = { [weak self] id, phase in
            self?.updateHealth(id) {
                $0.phase = phase
                if case .backingOff(let until) = phase {
                    $0.retryAt = until
                    if self?.healthBeforeRetry[id] == nil { $0.issue = .rateLimit }
                }
            }
        }
        return scheduler
    }()

    public init(
        repository: any LocalRepository,
        credentialStore: any CredentialStore,
        adapters: ProviderAdapterRegistry,
        rateService: RateService = RateService(),
        calendar: Calendar = .current,
        maxRetryCount: Int = 2,
        maxConcurrentAccounts: Int = 3,
        clock: RefreshClock? = nil
    ) {
        self.repository = repository
        self.credentialStore = credentialStore
        self.adapters = adapters
        self.rateService = rateService
        self.calendar = calendar
        self.maxRetryCount = max(0, maxRetryCount)
        self.maxConcurrentAccounts = max(1, maxConcurrentAccounts)
        self.clock = clock ?? RefreshClock()
    }

    public func refreshAll(forceRateRefresh: Bool = false, source: RefreshSource = .manualAll) async -> [AccountRefreshResult] {
        let accounts: [AccountConfiguration]
        do { accounts = try repository.fetchAccounts().filter(\.isEnabled) }
        catch { onRepositoryError?("无法读取账户列表，保留上次成功数据。"); return [] }
        return await withTaskGroup(of: AccountRefreshResult.self) { group in
            for account in accounts {
                group.addTask { await self.scheduler.refresh(account: account, forceRateRefresh: forceRateRefresh, source: source) }
            }
            var results: [UUID: AccountRefreshResult] = [:]
            for await result in group { results[result.accountID] = result }
            return accounts.compactMap { results[$0.id] }
        }
    }

    public func refresh(accountID: UUID, forceRateRefresh: Bool = false, source: RefreshSource = .manualAccount) async -> AccountRefreshResult {
        do {
            guard let account = try repository.account(id: accountID), account.isEnabled else {
                return .cancelled(accountID)
            }
            return await scheduler.refresh(account: account, forceRateRefresh: forceRateRefresh, source: source)
        } catch { return AccountRefreshResult(accountID: accountID, snapshot: nil, error: sanitized(error)) }
    }

    private var scheduledTasks: [UUID: (UUID, Task<Void, Never>)] = [:]
    private var scheduledAt: [UUID: Date] = [:]

    /// One subscriber per scheduled account, independent of whole-round completion.
    public func enqueueScheduledRefreshes(interval: TimeInterval) {
        let accounts: [AccountConfiguration]
        do { accounts = try repository.fetchAccounts().filter(\.isEnabled) }
        catch { onRepositoryError?("无法读取账户列表，保留上次成功数据。"); return }
        for account in accounts {
            guard scheduledTasks[account.id] == nil,
                  clock.now().timeIntervalSince(scheduledAt[account.id] ?? .distantPast) >= interval else { continue }
            let token = UUID()
            scheduledAt[account.id] = clock.now()
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                _ = await self.scheduler.refresh(account: account, forceRateRefresh: false, source: .scheduled)
                if self.scheduledTasks[account.id]?.0 == token { self.scheduledTasks.removeValue(forKey: account.id) }
            }
            scheduledTasks[account.id] = (token, task)
        }
    }

    public func cancel(accountID: UUID) {
        cancelHistoryBackfill(accountID: accountID)
        scheduledTasks.removeValue(forKey: accountID)?.1.cancel()
        scheduledAt.removeValue(forKey: accountID)
        scheduler.cancel(accountID: accountID)
    }
    public func cancelAll() {
        cancelAllHistoryBackfills()
        for (_, task) in scheduledTasks.values { task.cancel() }
        scheduledTasks.removeAll()
        scheduledAt.removeAll()
        scheduler.cancelAll()
    }

    private func updateHealth(_ id: UUID, _ update: (inout AccountHealth) -> Void) {
        var state = health[id] ?? AccountHealth()
        update(&state)
        health[id] = state
        onHealthChange?(id, state)
    }

    private func restoreFailureState(_ id: UUID, from previous: AccountHealth) {
        updateHealth(id) {
            $0.issue = previous.issue; $0.retryAt = previous.retryAt
            $0.consecutiveFailures = previous.consecutiveFailures
        }
    }

    private func execute(account: AccountConfiguration, forceRateRefresh: Bool, attempt: Int) async -> RefreshScheduler.AttemptResult {
        if attempt == 0 { healthBeforeRetry[account.id] = health[account.id] ?? AccountHealth() }
        do {
            try Task.checkCancellation()
            let snapshot = try await performRefresh(account: account, forceRateRefresh: forceRateRefresh)
            healthBeforeRetry.removeValue(forKey: account.id)
            updateHealth(account.id) {
                $0.lastSuccessAt = snapshot.fetchedAt; $0.consecutiveFailures = 0
                $0.issue = nil; $0.retryAt = nil; $0.freshness = snapshot.accountFreshness
            }
            let result = AccountRefreshResult(accountID: account.id, snapshot: snapshot, error: nil)
            onResult?(result)
            return .completed(result)
        } catch {
            let providerError = sanitized(error)
            // A received Retry-After is authoritative even after cancellation.
            let until: Date?
            if case .rateLimited(let retryAfter) = providerError {
                until = scheduler.recordRateLimit(for: account.siteOrigin, retryAfter: retryAfter)
                if let until { historyRequestGate.recordRateLimit(account.siteOrigin, until: until) }
            } else { until = nil }
            if Task.isCancelled || error is CancellationError || !scheduler.hasInterestedSubscribers(accountID: account.id) {
                if let previous = healthBeforeRetry.removeValue(forKey: account.id) {
                    restoreFailureState(account.id, from: previous)
                }
                return .completed(.cancelled(account.id))
            }
            guard attempt < maxRetryCount, isRetryable(providerError) else {
                healthBeforeRetry.removeValue(forKey: account.id)
                updateHealth(account.id) {
                    $0.issue = AccountHealthIssue(error: providerError)
                    $0.consecutiveFailures += 1; $0.retryAt = until
                }
                let result = AccountRefreshResult(accountID: account.id, snapshot: nil, error: providerError)
                onResult?(result)
                return .completed(result)
            }
            let retryAt = until ?? clock.now().addingTimeInterval(retryDelay(for: providerError, attempt: attempt))
            updateHealth(account.id) {
                $0.issue = AccountHealthIssue(error: providerError)
                $0.retryAt = retryAt
            }
            return .retry(at: retryAt)
        }
    }

    private func performRefresh(account: AccountConfiguration, forceRateRefresh: Bool) async throws -> ProviderSnapshot {
        try await historyRequestGate.acquire(account.siteOrigin)
        defer { historyRequestGate.release(account.siteOrigin) }
        let credential = try await credentialStore.read(reference: account.credentialReference)
        let adapter = try adapters.adapter(for: account.providerKind)
        let oldSnapshot = try repository.snapshot(accountID: account.id)
        let rateResolution = try await rateService.resolve(
            account: account,
            credential: credential,
            adapter: adapter,
            persistedRate: oldSnapshot?.rate,
            forceRefresh: forceRateRefresh,
            refreshInterval: try repository.settings().rateRefreshInterval,
            calendar: calendar,
            now: clock.now()
        )
        try Task.checkCancellation()
        let fetched = try await adapter.fetchSnapshot(
            for: account,
            credential: credential,
            rate: rateResolution.rate,
            now: clock.now(),
            calendar: calendar
        )
        try Task.checkCancellation()
        let historyCalendar = account.providerKind == .deepseek ? DeepSeekUsageService.historyCalendar : calendar
        var snapshot = fetched
        var dailyRecord = fetched.todayRecord(for: account.providerKind, calendar: historyCalendar)
        var historyDays: Int?
        if account.providerKind == .agent2api {
            if oldSnapshot == nil {
                historyDays = 7
            } else if let previous = oldSnapshot, !historyCalendar.isDate(previous.fetchedAt, inSameDayAs: fetched.fetchedAt) {
                historyDays = 2
            }
        }
        if var report = fetched.workBuddy, account.providerKind == .workbuddy2api {
            if report.issue == .limited {
                let until = scheduler.recordRateLimit(for: account.siteOrigin, retryAfter: report.retryAfter)
                historyRequestGate.recordRateLimit(account.siteOrigin, until: until)
            }
            if let record = dailyRecord, let window = report.today {
                let history = try repository.dailyUsage(accountID: account.id, limit: nil)
                let existing = history.first(where: { $0.id == record.id })?.workBuddy
                // If only the month failed on first contact, today's row may
                // already be present when the panel next becomes available.
                let firstPanelRead = oldSnapshot == nil ||
                    (oldSnapshot?.workBuddy?.month == nil && oldSnapshot?.workBuddy?.issue != nil)
                if !window.canReplace(existing) {
                    dailyRecord = nil
                    report.today = nil
                    report.issue = .reset
                } else if firstPanelRead, report.issue == nil, history.allSatisfy({ $0.id == record.id }) {
                    // A configured gateway may not yet have any panel history.
                    historyDays = 7
                } else if let prior = oldSnapshot, report.issue == nil {
                    let yesterday = calendar.date(byAdding: .day, value: -1, to: window.from)
                    let last = history.first(where: { $0.day == yesterday })?.workBuddy
                    // A status-only refresh after midnight must not suppress the first successful recheck.
                    if (prior.fetchedAt < window.from || prior.workBuddy?.today == nil)
                        && last?.to != window.from.addingTimeInterval(-1) {
                        historyDays = 2
                    }
                }
            }
            if let previous = oldSnapshot?.workBuddy?.month,
               previous.from == calendar.dateInterval(of: .month, for: fetched.fetchedAt)?.start,
               previous.to <= fetched.fetchedAt, report.month?.canReplace(previous) != true {
                if report.month != nil { report.issue = .reset }
                report.month = previous
            }
            if report.issue == .reset || (report.month != nil && fetched.workBuddy?.month == nil) {
                var capabilities = fetched.capabilities
                if report.today == nil { capabilities.subtract([.requestCount, .modelUsage, .todayUsage]) }
                snapshot = ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil,
                    monthSpend: nil, requestCount: report.today?.totals.requests,
                    capabilities: capabilities, freshness: .partial, fetchedAt: fetched.fetchedAt, rate: fetched.rate,
                    creditMetrics: CreditMetrics(available: fetched.creditMetrics?.available,
                                                 consumedToday: report.today?.totals.points),
                    subAccounts: fetched.subAccounts, workBuddy: report)
            }
        }

        try Task.checkCancellation()
        // Main-actor validation + commit has no suspension: edits/deletion cannot race the write.
        guard scheduler.hasInterestedSubscribers(accountID: account.id),
              let current = try repository.account(id: account.id), current.isEnabled,
              current == account else { throw CancellationError() }
        try repository.commitRefresh(snapshot, dailyUsage: dailyRecord)

        if let historyDays { enqueueHistory(accountID: account.id, count: historyDays) }
        return snapshot
    }

    /// Coalesce repeated clicks for an account. Results commit once, after all
    /// requested dates finish, and never change the snapshot or today's record.
    public func startHistoryBackfill(accountID: UUID, days: Int) {
        enqueueHistory(accountID: accountID, count: days == 30 ? 30 : 7)
    }

    private func enqueueHistory(accountID: UUID, count: Int) {
        guard historyBackfillTasks[accountID] == nil else { return }
        do {
            guard let account = try repository.account(id: accountID), account.isEnabled else {
                publishHistory(accountID, HistoryBackfillState(requestedDays: count, phase: .unavailable,
                    message: "账户已停用或已移除，无法回填。")); return
            }
            guard account.providerKind != .custom else {
                publishHistory(accountID, HistoryBackfillState(requestedDays: count, phase: .unavailable,
                    message: "该供应商不支持历史回填。")); return
            }
            let token = UUID()
            publishHistory(accountID, HistoryBackfillState(requestedDays: count))
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.performHistoryBackfill(account: account, days: count)
                if self.historyBackfillTasks[accountID]?.0 == token { self.historyBackfillTasks.removeValue(forKey: accountID) }
            }
            historyBackfillTasks[accountID] = (token, task)
        } catch {
            publishHistory(accountID, HistoryBackfillState(requestedDays: count, phase: .failed,
                message: "本地存储不可用，未执行历史查询。"))
        }
    }

    public func cancelHistoryBackfill(accountID: UUID) {
        historyBackfillTasks[accountID]?.1.cancel()
        if var state = historyBackfillStates[accountID], state.isActive {
            state.phase = .cancelling; state.message = "正在取消，已保存的历史保持不变。"
            publishHistory(accountID, state)
        }
    }

    public func cancelAllHistoryBackfills() {
        for id in Array(historyBackfillTasks.keys) { cancelHistoryBackfill(accountID: id) }
    }

    private func publishHistory(_ id: UUID, _ state: HistoryBackfillState) {
        historyBackfillStates[id] = state; onHistoryBackfillChange?(id, state)
    }

    private func performHistoryBackfill(account: AccountConfiguration, days: Int) async {
        var state = HistoryBackfillState(requestedDays: days)
        do {
            let credential = try await credentialStore.read(reference: account.credentialReference)
            if account.providerKind == .deepseek,
               credential.deepSeekUserToken?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                state.phase = .unavailable
                state.message = "DeepSeek 历史需要手动填写平台 userToken；API Key 仅支持余额查询。"
                publishHistory(account.id, state); return
            }
            let adapter = try adapters.adapter(for: account.providerKind)
            let historyCalendar = account.providerKind == .deepseek ? DeepSeekUsageService.historyCalendar : calendar
            let today = historyCalendar.startOfDay(for: clock.now())
            let oldest = historyCalendar.date(byAdding: .day, value: -(days - 1), to: today)!
            let persistedRate = try repository.snapshot(accountID: account.id)?.rate
            var records: [String: DailyUsageRecord] = [:]
            var resolvedRate: AccountRate?
            if account.providerKind == .deepseek || account.providerKind == .agent2api {
                state.phase = .running
                state.message = "正在查询近 \(days) 日平台历史；今天由正常刷新更新。"
                publishHistory(account.id, state)
                let fetched = try await fetchHistoryRange(account: account, credential: credential, adapter: adapter,
                    persistedRate: persistedRate, endingAt: today, days: days, calendar: historyCalendar)
                try Task.checkCancellation()
                for record in fetched {
                    let day = historyCalendar.startOfDay(for: record.day)
                    guard record.accountID == account.id, day >= oldest, day < today else { continue }
                    if account.providerKind == .agent2api {
                        guard record.agent2api?.valid == true, record.spend == nil, record.day == day else {
                            throw ProviderError.incompatibleResponse
                        }
                    } else {
                        guard let spend = record.spend, !spend.amount.isNaN, spend.amount >= 0 else { continue }
                    }
                    let normalized = DailyUsageRecord(accountID: account.id, day: day, spend: record.spend,
                        modelUsages: record.modelUsages, agent2api: record.agent2api, agentAccounts: record.agentAccounts, updatedAt: clock.now())
                    records[normalized.id] = normalized
                }
                state.processedDays = days - 1; state.availableDays = records.count
                publishHistory(account.id, state)
            } else {
            for offset in 1..<days {
                try Task.checkCancellation()
                guard let current = try repository.account(id: account.id), current == account, current.isEnabled else { throw CancellationError() }
                let day = historyCalendar.date(byAdding: .day, value: -offset, to: today)!
                state.phase = .running
                state.message = "查询已完成日期 \(offset)/\(days - 1)；今天由正常刷新更新。"
                publishHistory(account.id, state)
                let fetched = try await fetchHistoryDay(account: account, credential: credential, adapter: adapter,
                    persistedRate: persistedRate, resolvedRate: &resolvedRate, day: day, calendar: historyCalendar)
                try Task.checkCancellation()
                for record in fetched {
                    let normalizedDay = historyCalendar.startOfDay(for: record.day)
                    guard record.accountID == account.id, normalizedDay >= oldest, normalizedDay < today,
                          normalizedDay == day else { continue }
                    if account.providerKind == .workbuddy2api {
                        guard let window = record.workBuddy, window.valid, window.from == day,
                              window.to == historyCalendar.date(byAdding: .day, value: 1, to: day)?.addingTimeInterval(-1)
                        else { throw ProviderError.incompatibleResponse }
                        records[record.id] = DailyUsageRecord(accountID: account.id, day: day, spend: nil,
                            workBuddy: window, updatedAt: clock.now())
                        continue
                    }
                    guard let spend = record.spend, !spend.amount.isNaN, spend.amount >= 0 else { continue }
                    let normalized = DailyUsageRecord(accountID: account.id, day: normalizedDay,
                        spend: spend, modelUsages: record.modelUsages, updatedAt: clock.now())
                    records[normalized.id] = normalized
                }
                state.processedDays = offset; state.availableDays = records.count
                publishHistory(account.id, state)
            }
            }
            try Task.checkCancellation()
            guard let current = try repository.account(id: account.id), current == account, current.isEnabled else { throw CancellationError() }
            if account.providerKind == .workbuddy2api {
                guard historyCalendar.isDate(today, inSameDayAs: clock.now()) else { throw CancellationError() }
                for old in try repository.dailyUsage(accountID: account.id, limit: nil) {
                    if let new = records[old.id], new.workBuddy?.canReplace(old.workBuddy) != true {
                        throw ProviderError.incompatibleResponse
                    }
                }
            }
            if !records.isEmpty { try repository.commitDailyUsage(Array(records.values)) }
            state.phase = .completed
            if account.providerKind == .agent2api {
                state.message = "已检查 \(days - 1) 天，取得 \(records.count) 天网关用量。"
            } else if account.providerKind == .workbuddy2api {
                let measured = records.values.filter { $0.workBuddy?.totals.points != nil }.count
                state.message = "已检查 \(days - 1) 天，取得 \(records.count) 天用量，\(measured) 天有积分样本。"
            } else {
                state.message = "已检查 \(days - 1) 个已完成日期，取得 \(records.count) 天有效金额；缺失日期仍为未知。"
            }
            publishHistory(account.id, state)
            onHistoryBackfillCommit?(account.id)
        } catch {
            if Task.isCancelled || error is CancellationError {
                state.phase = .cancelled; state.message = "已取消，已保存的历史保持不变。"
            } else {
                state.phase = .failed
                state.message = error is LocalRepositoryError ? "历史保存失败，原有数据保持不变。" : "历史查询失败，原有数据保持不变。请检查凭据或稍后重试。"
            }
            publishHistory(account.id, state)
        }
    }

    private func fetchHistoryRange(account: AccountConfiguration, credential: ProviderCredential,
        adapter: any ProviderAdapter, persistedRate: AccountRate?, endingAt: Date, days: Int,
        calendar: Calendar) async throws -> [DailyUsageRecord] {
        for attempt in 0...maxRetryCount {
            try await historyRequestGate.acquire(account.siteOrigin)
            do {
                let rate = try await rateService.resolve(account: account, credential: credential,
                    adapter: adapter, persistedRate: persistedRate, forceRefresh: false,
                    refreshInterval: try repository.settings().rateRefreshInterval, calendar: calendar, now: clock.now()).rate
                try Task.checkCancellation()
                let result = try await adapter.fetchDailyUsage(for: account, credential: credential,
                    rate: rate, endingAt: endingAt, days: days, calendar: calendar)
                historyRequestGate.release(account.siteOrigin)
                return result
            } catch {
                let providerError = sanitized(error)
                if case .rateLimited(let retryAfter) = providerError {
                    let until = scheduler.recordRateLimit(for: account.siteOrigin, retryAfter: retryAfter)
                    historyRequestGate.recordRateLimit(account.siteOrigin, until: until)
                }
                historyRequestGate.release(account.siteOrigin)
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                guard attempt < maxRetryCount, isRetryable(providerError) else { throw error }
                try await clock.sleep(retryDelay(for: providerError, attempt: attempt))
            }
        }
        return []
    }

    private func fetchHistoryDay(account: AccountConfiguration, credential: ProviderCredential,
        adapter: any ProviderAdapter, persistedRate: AccountRate?, resolvedRate: inout AccountRate?,
        day: Date, calendar: Calendar) async throws -> [DailyUsageRecord] {
        for attempt in 0...maxRetryCount {
            try await historyRequestGate.acquire(account.siteOrigin)
            do {
                if resolvedRate == nil {
                    resolvedRate = try await rateService.resolve(account: account, credential: credential,
                        adapter: adapter, persistedRate: persistedRate, forceRefresh: false,
                        refreshInterval: try repository.settings().rateRefreshInterval, calendar: calendar, now: clock.now()).rate
                }
                try Task.checkCancellation()
                let closedDay = account.providerKind == .pipio || account.providerKind == .workbuddy2api
                let endingAt = closedDay ? calendar.date(byAdding: .day, value: 1, to: day)! : day
                let result = try await adapter.fetchDailyUsage(for: account, credential: credential,
                    rate: resolvedRate!, endingAt: endingAt, days: closedDay ? 2 : 1, calendar: calendar)
                historyRequestGate.release(account.siteOrigin)
                return result
            } catch {
                let providerError = sanitized(error)
                if case .rateLimited(let retryAfter) = providerError {
                    let until = scheduler.recordRateLimit(for: account.siteOrigin, retryAfter: retryAfter)
                    historyRequestGate.recordRateLimit(account.siteOrigin, until: until)
                }
                historyRequestGate.release(account.siteOrigin)
                if Task.isCancelled || error is CancellationError { throw CancellationError() }
                guard attempt < maxRetryCount, isRetryable(providerError) else { throw error }
                try await clock.sleep(retryDelay(for: providerError, attempt: attempt))
            }
        }
        return []
    }

    private func isRetryable(_ error: ProviderError) -> Bool {
        switch error {
        case .transport, .rateLimited: return true
        case .server(let status): return status >= 500 && status < 600
        default: return false
        }
    }

    private func retryDelay(for error: ProviderError, attempt: Int) -> TimeInterval {
        if case .rateLimited(let retryAfter) = error, let retryAfter {
            return RefreshScheduler.safeRetryDelay(retryAfter)
        }
        return min(pow(2, Double(attempt + 1)), 30)
    }

    private func sanitized(_ error: Error) -> ProviderError {
        if let providerError = error as? ProviderError { return providerError }
        if let usageError = error as? DeepSeekUsageServiceError {
            switch usageError {
            case .invalidUserToken, .userTokenUnauthorized: return .invalidCredential
            case .invalidDateRange, .rangeTooLarge, .invalidResponse: return .incompatibleResponse
            }
        }
        if error is LocalRepositoryError { return .storageUnavailable }
        if let credentialError = error as? CredentialStoreError {
            return credentialError == .notFound ? .invalidCredential : .storageUnavailable
        }
        return .transport
    }
}
