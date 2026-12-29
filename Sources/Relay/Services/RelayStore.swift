import Foundation
import SwiftUI
import UserNotifications
import AppKit
import Combine

/// Main-actor application store that connects the UI to the local business layer.
/// It owns no secret values: credentials are read only while a provider request is
/// running and are kept by FileCredentialStore outside of the UI state.
@MainActor
public final class RelayStore: ObservableObject {
    @Published public private(set) var accounts: [AccountModel] = []
    @Published public private(set) var snapshots: [ProviderSnapshot] = []
    @Published public private(set) var isRefreshing = false
    @Published public private(set) var lastSyncedAt: Date?
    @Published public private(set) var pendingCredentialCleanupCount = 0
    @Published public private(set) var globalErrorMessage: String?
    @Published public private(set) var syncErrorMessage: String?
    @Published public private(set) var syncStatus: SyncStatus = .idle
    @Published public private(set) var syncConflictReport: SyncConflictReport?
    @Published public private(set) var presentationDate = Date()
    @Published public private(set) var transferRevision = 0
    @Published public private(set) var historyBackfillStates: [UUID: HistoryBackfillState] = [:]
    @Published public private(set) var accountHealthStates: [UUID: AccountHealth] = [:]
    @Published public private(set) var accountErrors: [String: String] = [:]
    @Published public private(set) var settings: RelaySettings

    @Published public private(set) var storageAvailability: StorageAvailability = .available
    @Published public private(set) var repositoryErrorMessage: String?
    // Retain a complete, last-successful read for detail pages independently of
    // enabled/hidden dashboard filtering and transient repository failures.
    public private(set) var projectionReloadMilliseconds: Double = 0
    private var detailConfigurations: [AccountConfiguration] = []
    private var detailSnapshots: [ProviderSnapshot] = []
    private var detailHistory: [UUID: [DailyUsageRecord]] = [:]

    private let repository: any LocalRepository
    private let accountService: AccountService
    private let refreshCoordinator: RefreshCoordinator
    private let rateService: RateService
    private let calendar: Calendar
    private let automaticallyRefresh: Bool
    private let backupService: LocalBackupService
    private var activeAccountMutations = 0
    private var expectedAccountIDs: Set<UUID> = []
    private var presentationTask: Task<Void, Never>?
    private var clockObservers: Set<AnyCancellable> = []
    private var refreshLoopTask: Task<Void, Never>?
    private var isApplyingTransferredData = false
    private var syncResolutionInProgress = false
    private var syncReloadPending = false
    private var syncReloadTask: Task<Void, Never>?
    private var pendingLowBalanceNotificationIDs: Set<UUID> = []
    private var pendingBudgetNotificationIDs: Set<UUID> = []
    private var budgetAlertState = BudgetAlertState()
    private var backupTask: Task<Void, Never>?
    @Published public private(set) var backupErrorMessage: String?

    public init(
        repository: any LocalRepository,
        credentialStore: any CredentialStore,
        adapters: ProviderAdapterRegistry,
        rateService: RateService = RateService(),
        calendar: Calendar = .autoupdatingCurrent,
        automaticallyRefresh: Bool = true,
        backupService: LocalBackupService = .shared
    ) {
        if let recoverable = repository as? RecoverableLocalRepository {
            storageAvailability = recoverable.availability
        }
        let initialSettings = (try? repository.settings()) ?? RelaySettings()
        self.backupService = backupService
        self.automaticallyRefresh = automaticallyRefresh
        self.repository = repository
        self.rateService = rateService
        self.calendar = calendar
        self.accountService = AccountService(
            repository: repository,
            credentialStore: credentialStore,
            adapters: adapters,
            rateService: rateService,
            calendar: calendar
        )
        self.refreshCoordinator = RefreshCoordinator(
            repository: repository,
            credentialStore: credentialStore,
            adapters: adapters,
            rateService: rateService,
            calendar: calendar
        )
        if let data = UserDefaults.standard.data(forKey: "relay-budget-alert-state"),
           let state = try? JSONDecoder().decode(BudgetAlertState.self, from: data) { budgetAlertState = state }
        self.settings = initialSettings
        refreshCoordinator.onHealthChange = { [weak self] id, state in
            guard let self else { return }
            self.accountHealthStates[id] = state
            self.isRefreshing = self.accountHealthStates.values.contains { $0.phase.isActive }
            self.rebuildHealthProjection()
            if state.phase == .idle {
                self.notifyLowBalanceAccountsIfNeeded()
                self.notifyBudgetAccountsIfNeeded()
            }
        }
        refreshCoordinator.onHistoryBackfillChange = { [weak self] id, state in self?.historyBackfillStates[id] = state }
        refreshCoordinator.onHistoryBackfillCommit = { [weak self] _ in self?.reloadFromRepository() }
        refreshCoordinator.onResult = { [weak self] result in self?.applyRefreshResult(result) }
        refreshCoordinator.onRepositoryError = { [weak self] message in self?.globalErrorMessage = message }
        reloadFromRepository()
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.refreshLoopTask?.cancel()
                self?.presentationTask?.cancel()
                self?.cancelRefreshes()
            }.store(in: &clockObservers)
        if automaticallyRefresh && storageAvailability.isAvailable {
            startAutomaticRefresh(refreshImmediately: true)
            startPresentationUpdates()
        }
    }

    public static func production() throws -> RelayStore {
        let repository = RecoverableLocalRepository(recoveryFileURL: try FileLocalRepository.defaultFileURL()) { try FileLocalRepository() }
        let credentialStore = FileCredentialStore()
        let rateService = RateService()
        return RelayStore(
            repository: repository,
            credentialStore: credentialStore,
            adapters: .production(),
            rateService: rateService
        )
    }

    /// The same service identity can reopen storage after a startup failure.
    public static func unavailable(_ error: Error) -> RelayStore {
        RelayStore(repository: RecoverableLocalRepository(error: error, recoveryFileURL: try? FileLocalRepository.defaultFileURL(), open: { try FileLocalRepository() }),
                   credentialStore: FileCredentialStore(), adapters: .production())
    }

    public func retryOpeningStorage() {
        guard let recoverable = repository as? RecoverableLocalRepository, !storageAvailability.isAvailable else { return }
        do {
            try recoverable.retryOpening()
            storageAvailability = recoverable.availability
            reloadFromRepository(synchronize: false)
            guard repositoryErrorMessage == nil else { return }
            startAutomaticRefresh(refreshImmediately: true)
            if automaticallyRefresh { startPresentationUpdates() }
            scheduleSyncReload()
        } catch {
            storageAvailability = recoverable.availability
            repositoryErrorMessage = storageAvailability.message
            globalErrorMessage = storageAvailability.message
        }
    }

    public func previewStorageRecovery(_ entry: LocalBackupEntry) async throws -> StorageRecoveryPreview {
        guard let recoverable = repository as? RecoverableLocalRepository, !isApplyingTransferredData else { throw LocalRepositoryError.unavailable }
        let original = try recoverable.recoveryOriginal()
        let backup = try await backupService.preview(entry)
        return StorageRecoveryPreview(backup: backup, originalBytes: original)
    }

    public func restoreDamagedStorage(_ preview: StorageRecoveryPreview) async throws {
        guard let recoverable = repository as? RecoverableLocalRepository, !storageAvailability.isAvailable,
              !isApplyingTransferredData, activeAccountMutations == 0 else { throw DataTransferError.operationInProgress }
        isApplyingTransferredData = true
        defer { isApplyingTransferredData = false }
        refreshLoopTask?.cancel(); refreshCoordinator.cancelAll()
        let pending = syncReloadTask; pending?.cancel(); syncReloadTask = nil
        await pending?.value
        let reread = try await backupService.preview(preview.backup.entry)
        guard reread.data.hasSameContent(as: preview.backup.data), reread.data.exportedAt == preview.backup.data.exportedAt else {
            throw DataTransferError.stalePreview
        }
        try recoverable.recover(reread.data, expectedOriginal: preview.originalBytes)
        storageAvailability = recoverable.availability
        reloadFromRepository(synchronize: false)
        transferRevision += 1
        // Restart only after the guard is released, without an immediate cloud upload.
        Task { @MainActor [weak self] in
            self?.startAutomaticRefresh()
            if self?.automaticallyRefresh == true { self?.startPresentationUpdates() }
        }
    }

    private func requireStorage() throws {
        guard !isApplyingTransferredData else { throw LocalRepositoryError.unavailable }
        if case .unavailable(let error) = storageAvailability { throw error }
    }

    public func addAccount(_ draft: AccountDraft) async throws {
        try requireStorage()
        activeAccountMutations += 1
        defer { activeAccountMutations -= 1 }
        globalErrorMessage = nil
        let account: AccountConfiguration
        do { account = try await accountService.addAccount(draft) }
        catch {
            if !(error is CancellationError) { globalErrorMessage = Self.userFacingMessage(for: error) }
            throw error
        }
        accountErrors.removeValue(forKey: account.id.uuidString)
        lastSyncedAt = Date()
        reloadFromRepository()
    }

    public func probe(_ draft: AccountDraft) async throws -> ProviderSnapshot {
        try requireStorage()
        return try await accountService.probe(draft)
    }

    public func refreshAll(forceRateRefresh: Bool = false, source: RefreshSource = .manualAll) async {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        globalErrorMessage = nil
        _ = await refreshCoordinator.refreshAll(forceRateRefresh: forceRateRefresh, source: source)
        if !Task.isCancelled { reloadFromRepository() }
    }

    public func refresh(accountID: UUID, forceRateRefresh: Bool = false) async {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        let result = await refreshCoordinator.refresh(accountID: accountID, forceRateRefresh: forceRateRefresh)
        // Read failures happen before the coordinator operation/health callback.
        if result.error == .storageUnavailable { applyRefreshResult(result) }
        if !Task.isCancelled && !result.isCancelled { reloadFromRepository() }
    }

    public func cancelRefreshes() {
        refreshCoordinator.cancelAll()
        syncReloadTask?.cancel()
        syncReloadTask = nil
    }

    public func health(for accountID: UUID) -> AccountHealth {
        var state = accountHealthStates[accountID] ?? AccountHealth()
        if state.lastSuccessAt == nil, let snapshot = detailSnapshots.first(where: { $0.accountID == accountID }) {
            state.lastSuccessAt = snapshot.fetchedAt
            state.freshness = snapshot.accountFreshness
        }
        if let lastSuccessAt = state.lastSuccessAt,
           presentationDate.timeIntervalSince(lastSuccessAt) > settings.snapshotMaximumAge,
           state.freshness == .fresh { state.freshness = .stale }
        return state
    }

    private func applyRefreshResult(_ result: AccountRefreshResult) {
        guard !result.isCancelled else { return }
        if let error = result.error {
            accountErrors[result.accountID.uuidString] = AccountHealthIssue(error: error).guidance
        } else if let snapshot = result.snapshot {
            accountErrors.removeValue(forKey: result.accountID.uuidString)
            lastSyncedAt = max(lastSyncedAt ?? .distantPast, snapshot.fetchedAt)
        }
        reloadFromRepository(synchronize: false)
        if result.isSuccess {
            notifyLowBalanceAccountsIfNeeded()
            scheduleSyncReload()
        }
    }

    private func scheduleSyncReload() {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        if syncReloadTask != nil || syncResolutionInProgress { syncReloadPending = true; return }
        syncReloadTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            repeat {
                self.syncReloadPending = false
                await self.synchronizeFiles()
            } while self.syncReloadPending && !Task.isCancelled
            self.syncReloadTask = nil
        }
    }

    private func synchronizeFiles() async {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        guard settings.iCloudFileSyncEnabled else {
            syncStatus = .idle; syncConflictReport = nil; syncErrorMessage = nil
            return
        }
        guard let directory = FileSyncService.configuredDirectoryURL() else {
            syncStatus = .unavailable
            syncErrorMessage = "尚未选择 iCloud 同步文件夹；本机数据仍然可用。"
            return
        }
        syncStatus = .uploading
        do {
            let status = try await FileSyncService.exchangeAsync(repository: repository, directory: directory, isEnabled: { [weak self] in
                guard let self else { return false }
                return self.storageAvailability.isAvailable && self.settings.iCloudFileSyncEnabled &&
                    FileSyncService.configuredDirectoryURL() == directory
            })
            guard !Task.isCancelled else { return }
            syncStatus = status
            syncConflictReport = FileSyncService.lastConflictReport
            syncErrorMessage = status == .conflicted ? "存在待用户处理的同步冲突。" : nil
        } catch {
            guard !Task.isCancelled else { return }
            syncStatus = .failed
            syncConflictReport = FileSyncService.lastConflictReport
            syncErrorMessage = "文件同步失败：" + Self.userFacingMessage(for: error)
        }
        reloadFromRepository(synchronize: false)
        notifyLowBalanceAccountsIfNeeded()
    }

    private func rebuildHealthProjection() {
        accounts = detailConfigurations.map { configuration in
            makeAccountModel(configuration: configuration,
                snapshot: detailSnapshots.first(where: { $0.accountID == configuration.id }),
                errorMessage: accountErrors[configuration.id.uuidString], now: presentationDate)
        }
    }

    /// Applies a user's explicit conflict decision. A failed decision leaves
    /// the report visible and keeps local data available for another attempt.
    @discardableResult
    public func resolveSyncConflict(_ decision: SyncConflictDecision) async -> String? {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return storageAvailability.message ?? "正在应用导入数据，请稍后。" }
        guard let report = syncConflictReport else {
            let message = SyncConflictError.noPendingConflict.localizedDescription
            syncErrorMessage = message
            return message
        }
        guard !syncResolutionInProgress else { return "正在处理同步冲突，请稍候。" }
        syncResolutionInProgress = true
        let previousSync = syncReloadTask
        previousSync?.cancel()
        await previousSync?.value
        syncReloadTask = nil
        defer {
            syncResolutionInProgress = false
            if syncReloadPending { scheduleSyncReload() }
        }
        do {
            try await FileSyncService.resolveAsync(repository: repository, report: report, decision: decision,
                                                   isEnabled: { [weak self] in self?.storageAvailability.isAvailable == true })
            syncStatus = .merged
            syncConflictReport = nil
            syncErrorMessage = nil
            reloadFromRepository(synchronize: false)
            return nil
        } catch {
            // A failed remote write may follow a successful local commit. Refresh
            // the projection and obtain a fresh report before another decision.
            reloadFromRepository(synchronize: false)
            if case FileSyncError.dataChanged = error {
                syncReloadPending = true
            } else if let current = try? repository.syncData(), !report.matchesLocal(current) {
                syncReloadPending = true
            }
            let message = "无法处理同步冲突：" + Self.userFacingMessage(for: error)
            syncStatus = .conflicted
            syncErrorMessage = message
            return message
        }
    }

    public func deleteAccount(id: UUID) async {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        activeAccountMutations += 1
        defer { activeAccountMutations -= 1 }
        refreshCoordinator.cancel(accountID: id)
        do {
            try await accountService.deleteAccount(id: id)
            globalErrorMessage = nil
        } catch AccountServiceError.cleanupPending {
            globalErrorMessage = AccountServiceError.cleanupPending.localizedDescription
        } catch {
            globalErrorMessage = Self.userFacingMessage(for: error)
            return
        }
        // The deletion and tombstone are already durable even if cleanup failed.
        accountHealthStates.removeValue(forKey: id)
        accountErrors.removeValue(forKey: id.uuidString)
        historyBackfillStates.removeValue(forKey: id)
        reloadFromRepository()
    }

    func retryCredentialCleanup() async {
        guard storageAvailability.isAvailable, !isApplyingTransferredData, pendingCredentialCleanupCount > 0 else { return }
        activeAccountMutations += 1
        defer { activeAccountMutations -= 1 }
        do {
            try await accountService.retryCredentialCleanup()
            if globalErrorMessage == AccountServiceError.cleanupPending.localizedDescription { globalErrorMessage = nil }
        } catch { globalErrorMessage = Self.userFacingMessage(for: error) }
        reloadFromRepository(synchronize: false)
    }

    public func setEnabled(accountID: UUID, enabled: Bool) {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        do {
            try accountService.setEnabled(accountID: accountID, enabled: enabled)
            if !enabled { refreshCoordinator.cancel(accountID: accountID) }
            globalErrorMessage = nil
            reloadFromRepository()
        } catch {
            globalErrorMessage = Self.userFacingMessage(for: error)
        }
    }

    public func setHidden(accountID: UUID, hidden: Bool) {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        do {
            try accountService.setHidden(accountID: accountID, hidden: hidden)
            globalErrorMessage = nil
            reloadFromRepository()
        } catch {
            globalErrorMessage = Self.userFacingMessage(for: error)
        }
    }

    public func updateAccount(
        accountID: UUID,
        displayName: String,
        lowBalanceThreshold: Decimal?,
        replacementCredential: ProviderCredential? = nil,
        replacementBaseURL: String? = nil,
        manualUSDToCNY: ManualExchangeRateUpdate = .unchanged,
        deepSeekUserTokenUpdate: OptionalStringUpdate = .unchanged,
        preferences: AccountPreferencesUpdate = .unchanged
    ) async throws {
        try requireStorage()
        activeAccountMutations += 1
        defer { activeAccountMutations -= 1 }
        refreshCoordinator.cancel(accountID: accountID)
        do {
            try await accountService.updateAccount(
                accountID: accountID,
                displayName: displayName,
                lowBalanceThreshold: lowBalanceThreshold,
                replacementCredential: replacementCredential,
                replacementBaseURL: replacementBaseURL,
                manualUSDToCNY: manualUSDToCNY,
                deepSeekUserTokenUpdate: deepSeekUserTokenUpdate,
                preferences: preferences
            )
            accountErrors.removeValue(forKey: accountID.uuidString)
            reloadFromRepository()
        } catch {
            if !(error is CancellationError) { globalErrorMessage = Self.userFacingMessage(for: error) }
            throw error
        }
    }

    /// Rebase only fields the user actually edited. The caller saves immediately
    /// in this MainActor turn; unchanged drafts never trigger history pruning.
    func settingsToSave(_ draft: RelaySettings, basedOn baseline: RelaySettings) throws -> RelaySettings? {
        guard draft != baseline else { return nil }
        let latest = try repository.settings()
        var result = latest
        func apply<Value: Equatable>(_ key: WritableKeyPath<RelaySettings, Value>) throws {
            guard draft[keyPath: key] != baseline[keyPath: key] else { return }
            guard latest[keyPath: key] == baseline[keyPath: key] || latest[keyPath: key] == draft[keyPath: key] else {
                throw SettingsEditError.concurrentChange
            }
            result[keyPath: key] = draft[keyPath: key]
        }
        try apply(\.refreshIntervalSeconds)
        try apply(\.rateRefreshInterval)
        try apply(\.showTodayInMenuBar)
        try apply(\.baseCurrency)
        try apply(\.defaultLowBalanceThreshold)
        try apply(\.historyRetention)
        try apply(\.iCloudFileSyncEnabled)
        return result == latest ? nil : result
    }

    @discardableResult
    public func updateSettings(_ newSettings: RelaySettings) -> String? {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else {
            return storageAvailability.message ?? "正在应用导入数据，请稍后保存。"
        }
        do {
            guard MoneyValue.isValidAmount(newSettings.defaultLowBalanceThreshold) else { throw AccountServiceError.invalidThreshold }
            try repository.updateSettings(newSettings)
            globalErrorMessage = nil
            reloadFromRepository()
            return nil
        } catch {
            let message = Self.userFacingMessage(for: error)
            globalErrorMessage = message
            return message
        }
    }

    public func startHistoryBackfill(accountID: UUID, days: Int) {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        refreshCoordinator.startHistoryBackfill(accountID: accountID, days: days)
    }

    public func cancelHistoryBackfill(accountID: UUID) {
        refreshCoordinator.cancelHistoryBackfill(accountID: accountID)
    }

    public func transferSnapshot() throws -> RelaySyncData {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { throw LocalRepositoryError.unavailable }
        return try repository.syncData()
    }

    public func importConfiguration(_ preview: ConfigurationImportPreview, expectedLocal: RelaySyncData) async throws {
        let bytes = try DataTransferService.exportConfiguration(RelaySyncData(accounts: preview.archive.accounts, snapshots: [], dailyUsage: [], settings: preview.archive.settings))
        let validated = try DataTransferService.previewConfiguration(bytes, existingAccountIDs: Set(expectedLocal.accounts.map(\.id)))
        var accounts = expectedLocal.accounts
        for imported in validated.archive.accounts {
            if let index = accounts.firstIndex(where: { $0.id == imported.id }) { accounts[index] = imported }
            else { accounts.append(imported) }
        }
        var tombstones = expectedLocal.deletedAccountIDs
        for account in validated.archive.accounts { tombstones.removeValue(forKey: account.id) }
        let changedDestinations = Set(validated.archive.accounts.filter { imported in
            expectedLocal.accounts.contains { $0.id == imported.id && $0.destination != imported.destination }
        }.map(\.id))
        let candidate = RelaySyncData(accounts: accounts, snapshots: expectedLocal.snapshots.filter { !changedDestinations.contains($0.accountID) },
            dailyUsage: expectedLocal.dailyUsage.filter { !changedDestinations.contains($0.accountID) }, settings: validated.archive.settings,
            settingsUpdatedAt: Date(), deletedAccountIDs: tombstones)
        try await applyTransferredData(candidate, expected: expectedLocal, configurationIDs: Set(validated.archive.accounts.map(\.id)))
    }

    public func restoreBackup(_ preview: LocalBackupPreview, expectedLocal: RelaySyncData) async throws {
        let validated = try DataTransferService.decodeBackup(DataTransferService.exportBackup(preview.data))
        try await applyTransferredData(validated, expected: expectedLocal, configurationIDs: Set(validated.accounts.map(\.id)))
    }

    private func applyTransferredData(_ source: RelaySyncData, expected: RelaySyncData, configurationIDs: Set<UUID>) async throws {
        try requireStorage()
        guard activeAccountMutations == 0, !syncResolutionInProgress else { throw DataTransferError.operationInProgress }
        guard try repository.syncData().hasSameContent(as: expected) else { throw DataTransferError.stalePreview }
        isApplyingTransferredData = true
        refreshLoopTask?.cancel()
        refreshLoopTask = nil
        refreshCoordinator.cancelAll()
        let pendingSync = syncReloadTask
        pendingSync?.cancel()
        syncReloadTask = nil
        syncReloadPending = false
        defer {
            isApplyingTransferredData = false
            startAutomaticRefresh()
        }
        await pendingSync?.value
        guard try repository.syncData().hasSameContent(as: expected) else { throw DataTransferError.stalePreview }
        // Saving a recovery point must succeed before any existing data is replaced.
        _ = try await backupService.create(expected)
        guard try repository.syncData().hasSameContent(as: expected) else { throw DataTransferError.stalePreview }
        let existing = Dictionary(uniqueKeysWithValues: expected.accounts.map { ($0.id, $0) })
        let now = Date()
        let configurations = source.accounts.map { original -> AccountConfiguration in
            var account = original
            if let local = existing[account.id], local.destination == account.destination {
                account.credentialReference = local.credentialReference
            } else {
                // A changed destination must never receive a credential saved for another origin.
                account.credentialReference = UUID().uuidString
            }
            if configurationIDs.contains(account.id) {
                account.updatedAt = Date(timeIntervalSince1970: max(floor(now.timeIntervalSince1970),
                    (existing[account.id]?.updatedAt.timeIntervalSince1970 ?? 0) + 1,
                    (expected.deletedAccountIDs[account.id]?.timeIntervalSince1970 ?? 0) + 1,
                    account.updatedAt.timeIntervalSince1970 + 1))
            }
            return account
        }
        var preferences = source.settings
        preferences.iCloudFileSyncEnabled = expected.settings.iCloudFileSyncEnabled
        let validIDs = Set(configurations.map(\.id))
        var tombstones = expected.deletedAccountIDs.merging(source.deletedAccountIDs, uniquingKeysWith: max)
        for removed in expected.accounts where !validIDs.contains(removed.id) {
            tombstones[removed.id] = Date(timeIntervalSince1970: max(floor(now.timeIntervalSince1970), removed.updatedAt.timeIntervalSince1970 + 1))
        }
        for restored in configurations { tombstones.removeValue(forKey: restored.id) }
        let candidate = RelaySyncData(accounts: configurations,
            snapshots: source.snapshots.filter { validIDs.contains($0.accountID) },
            dailyUsage: source.dailyUsage.filter { validIDs.contains($0.accountID) },
            settings: preferences, settingsUpdatedAt: Date(timeIntervalSince1970: max(floor(now.timeIntervalSince1970), (expected.settingsUpdatedAt?.timeIntervalSince1970 ?? 0) + 1)),
            deletedAccountIDs: tombstones)
        guard try repository.replaceNonsecretData(candidate, expected: expected) else { throw DataTransferError.stalePreview }
        reloadFromRepository(synchronize: false)
        transferRevision += 1
        // Restoration is local. The next normal synchronization still uses conflict protection.
    }

    public func consumptionOverview() -> [ConsumptionOverviewRow] {
        ConsumptionOverviewService.rows(accounts: detailConfigurations, history: detailHistory.values.flatMap { $0 }, at: presentationDate, calendar: calendar)
    }

    public func diagnosticReport() -> RelayDiagnosticReport {
        let performance = (repository as? FileLocalRepository)?.performanceDiagnostics ?? (repository as? RecoverableLocalRepository)?.performanceDiagnostics
        let issues = Dictionary(grouping: accountHealthStates.values.compactMap(\.issue), by: \.rawValue).mapValues(\.count)
        let storage: String
        switch storageAvailability {
        case .available: storage = "available"
        case .unavailable(let error):
            switch error {
            case .unavailable: storage = "unavailable"
            case .unreadable: storage = "unreadable"
            case .corruptData: storage = "corrupt"
            case .unsupportedVersion: storage = "unsupported-version"
            }
        }
        // These values originate from the bundle/system, never account input.
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        return RelayDiagnosticReport(applicationVersion: version, systemVersion: "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
            storageState: storage, accountCount: detailConfigurations.count, historyCount: detailHistory.values.reduce(0) { $0 + $1.count },
            activeRefreshCount: accountHealthStates.values.filter { $0.phase.isActive }.count, issueCounts: issues,
            projectionMilliseconds: projectionReloadMilliseconds, localFileBytes: performance?.fileBytes,
            localLoadMilliseconds: performance?.reloadMilliseconds, localCommitMilliseconds: performance?.commitMilliseconds,
            lastCommitSucceeded: performance?.lastCommitSucceeded, syncMilliseconds: FileSyncService.performanceDiagnostics.totalMilliseconds,
            syncStatus: syncStatus.rawValue, backupHasError: backupErrorMessage != nil)
    }

    public func organizeAccounts(_ ids: Set<UUID>, group: String? = nil, changeGroup: Bool = false,
                                 hidden: Bool? = nil, enabled: Bool? = nil) throws {
        try requireStorage()
        guard activeAccountMutations == 0, !syncResolutionInProgress else { throw DataTransferError.operationInProgress }
        let normalized = group?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (normalized?.count ?? 0) <= 40 else { throw DataTransferError.invalidAccounts }
        let current = try repository.syncData()
        guard !ids.isEmpty, ids.isSubset(of: Set(current.accounts.map(\.id))) else { throw DataTransferError.stalePreview }
        let now = Date()
        let changed = current.accounts.map { original -> AccountConfiguration in
            guard ids.contains(original.id) else { return original }
            var account = original
            if changeGroup { account.groupName = normalized?.isEmpty == false ? normalized : nil }
            if let hidden { account.isHidden = hidden }
            if let enabled { account.isEnabled = enabled }
            account.updatedAt = Date(timeIntervalSince1970: max(floor(now.timeIntervalSince1970), original.updatedAt.timeIntervalSince1970 + 1))
            return account
        }
        let candidate = RelaySyncData(accounts: changed, snapshots: current.snapshots, dailyUsage: current.dailyUsage,
            settings: current.settings, settingsUpdatedAt: current.settingsUpdatedAt, deletedAccountIDs: current.deletedAccountIDs)
        guard try repository.replaceNonsecretData(candidate, expected: current) else { throw DataTransferError.stalePreview }
        if enabled == false { for id in ids { refreshCoordinator.cancel(accountID: id) } }
        globalErrorMessage = nil
        reloadFromRepository()
    }

    /// Persist the complete parent-account order in one compare-and-swap transaction.
    /// No credential, pin, group, history, or enabled/hidden state is changed.
    public func reorderAccounts(_ orderedIDs: [UUID]) throws {
        try requireStorage()
        guard activeAccountMutations == 0, !syncResolutionInProgress else { throw DataTransferError.operationInProgress }
        let current = try repository.syncData()
        guard orderedIDs.count == current.accounts.count,
              Set(orderedIDs).count == orderedIDs.count,
              Set(orderedIDs) == Set(current.accounts.map(\.id)) else { throw DataTransferError.stalePreview }
        guard orderedIDs != AccountOrganizationService.manualOrder(current.accounts).map(\.id) else { return }
        let positions = Dictionary(uniqueKeysWithValues: orderedIDs.enumerated().map { ($0.element, $0.offset) })
        let now = floor(Date().timeIntervalSince1970)
        let changed = current.accounts.map { original -> AccountConfiguration in
            guard let position = positions[original.id], original.sortOrder != position else { return original }
            var account = original
            account.sortOrder = position
            account.updatedAt = Date(timeIntervalSince1970: max(now, original.updatedAt.timeIntervalSince1970 + 1))
            return account
        }
        let candidate = RelaySyncData(schemaVersion: current.schemaVersion, accounts: changed,
            snapshots: current.snapshots, dailyUsage: current.dailyUsage, settings: current.settings,
            settingsUpdatedAt: current.settingsUpdatedAt, deletedAccountIDs: current.deletedAccountIDs)
        guard try repository.replaceNonsecretData(candidate, expected: current) else { throw DataTransferError.stalePreview }
        globalErrorMessage = nil
        reloadFromRepository()
    }

    public var accountConfigurations: [AccountConfiguration] { detailConfigurations }

    public func accountConfiguration(id: UUID) -> AccountConfiguration? {
        detailConfigurations.first { $0.id == id }
    }

    public func accountSnapshot(id: UUID) -> ProviderSnapshot? {
        detailSnapshots.first { $0.accountID == id }
    }

    @discardableResult
    public func updateAccountPreferences(id: UUID, monthlyBudget: MoneyValue?, groupName: String?, isPinned: Bool) -> String? {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return storageAvailability.message ?? "正在应用导入数据，请稍后。" }
        if let monthlyBudget, monthlyBudget.amount.isNaN || monthlyBudget.amount <= 0 {
            return "月预算必须是大于 0 的金额。"
        }
        do {
            guard var account = try repository.account(id: id) else { return "账户已移除。" }
            try AccountPreferencesValidation.validate(monthlyBudget: monthlyBudget, groupName: groupName, provider: account.providerKind)
            let group = groupName?.trimmingCharacters(in: .whitespacesAndNewlines)
            account.monthlyBudget = monthlyBudget
            account.groupName = group?.isEmpty == false ? group : nil
            account.isPinned = isPinned
            account.updatedAt = Date(timeIntervalSince1970: max(floor(Date().timeIntervalSince1970), account.updatedAt.timeIntervalSince1970 + 1))
            try repository.upsertAccount(account)
            reloadFromRepository()
            return nil
        } catch { return Self.userFacingMessage(for: error) }
    }

    public func dailyUsage(accountID: UUID, limit: Int? = 30) -> [DailyUsageRecord] {
        let records = (detailHistory[accountID] ?? []).sorted { $0.day < $1.day }
        guard let limit, limit > 0 else { return records }
        return Array(records.suffix(limit))
    }

    /// Resolve by stable identity on every view update, including gateway children
    /// whose IDs are not UUIDs. Only the gateway owns the panel's model rows.
    public func accountDetail(for accountID: String) -> AccountDetailData? {
        let account: AccountModel
        if let parent = accounts.first(where: { $0.id == accountID }) {
            account = parent
        } else if let prefix = accountID.split(separator: ":").first,
                  let id = UUID(uuidString: String(prefix)),
                  let parent = accounts.first(where: { $0.id == id.uuidString && $0.kind == .agent2api }),
                  let snapshot = detailSnapshots.first(where: { $0.accountID == id }),
                  let member = snapshot.agent2api?.members.first(where: { parent.id + ":" + $0.key == accountID }) {
            account = makeAgentMember(member, parent: parent, snapshot: snapshot)
        } else {
            guard let snapshot = detailSnapshots.first(where: { $0.subAccounts?.contains(where: { $0.id == accountID }) == true }),
                  let parent = accounts.first(where: { $0.id == snapshot.accountID.uuidString }),
                  let child = snapshot.subAccounts?.first(where: { $0.id == accountID }) else { return nil }
            account = makeSubAccountModel(child, parent: parent, snapshot: snapshot)
        }
        guard let snapshotID = account.parentAccountID ?? UUID(uuidString: account.id) else { return nil }
        let points = DailyModelUsageService.trendPoints(accountID: snapshotID, provider: account.kind,
            records: detailHistory[snapshotID] ?? [], currency: account.currency, now: presentationDate, calendar: calendar,
            uid: account.externalID, realm: account.panelInfo?.realm)
        let snapshot = detailSnapshots.first(where: { $0.accountID == snapshotID })
        let models: [ModelUsageItem]?
        if !account.showsModelUsage {
            models = nil
        } else if account.kind == .workbuddy2api {
            models = DailyModelUsageService.panelModels(DailyModelUsageService.panelWindow(accountID: snapshotID,
                day: presentationDate, records: detailHistory[snapshotID] ?? [], calendar: calendar))
        } else {
            models = snapshot?.modelUsages.map { ModelUsageItem.items(from: $0, currency: account.currency) }
        }
        return AccountDetailData(
            account: account,
            spendPoints: points,
            modelUsages: models ?? [],
            deepSeekUsageReport: deepSeekUsageReport(for: snapshotID)
        )
    }

    public func accountDetailState(for accountID: String) -> AccountDetailState {
        let data = accountDetail(for: accountID)
        if let message = repositoryErrorMessage { return .unavailable(data, message: message) }
        if data == nil, let parent = accounts.first(where: { $0.kind == .agent2api && accountID.hasPrefix($0.id + ":") }),
           let id = UUID(uuidString: parent.id), Agent2APIMember.validKey(String(accountID.dropFirst(parent.id.count + 1))),
           detailSnapshots.first(where: { $0.accountID == id })?.agent2api?.directoryUnavailable == true {
            return .unavailable(nil, message: "账号列表暂不可用，刷新后重试。")
        }
        return data.map(AccountDetailState.available) ?? .removed
    }

    /// Builds the detail-page projection from the same persisted snapshot and
    /// daily history used by the main popover. Credentials never enter this
    /// projection; the report is only a view model for already-fetched data.
    public func deepSeekUsageReport(for accountID: UUID) -> DeepSeekUsageReport? {
        guard accounts.first(where: { UUID(uuidString: $0.id) == accountID })?.kind == .deepseek,
              let snapshot = detailSnapshots.first(where: { $0.accountID == accountID }) else {
            return nil
        }
        // A fresh balance-only snapshot means no platform token was configured.
        // Do not turn its empty usage fields into a "complete" usage report.
        if snapshot.freshness == .fresh,
           !snapshot.capabilities.contains(.monthlyUsage),
           !snapshot.capabilities.contains(.requestCount),
           !snapshot.capabilities.contains(.modelUsage) {
            return .unsupported(accountID: accountID, reason: .userTokenNotConfigured, fetchedAt: snapshot.fetchedAt)
        }
        let dailyCalendar = DeepSeekUsageService.historyCalendar
        let daily = (detailHistory[accountID] ?? []).suffix(30).map { record in
            DeepSeekDailyUsage(
                day: dailyCalendar.startOfDay(for: record.day),
                spend: record.spend
            )
        }
        let models = snapshot.modelUsages?.map { summary in
            DeepSeekModelUsage(
                modelName: summary.modelName,
                spend: summary.spend,
                tokenCount: summary.tokenCount,
                requestCount: summary.requestCount
            )
        }
        return DeepSeekUsageReport(
            accountID: accountID,
            coverage: snapshot.freshness == .partial ? .partial : .complete,
            daily: daily,
            models: models,
            fetchedAt: snapshot.fetchedAt
        )
    }

    public func accountModel(id: UUID) -> AccountModel? {
        accounts.first(where: { UUID(uuidString: $0.id) == id })
    }

    private var manualExchangeRates: [UUID: Decimal] {
        Dictionary(uniqueKeysWithValues: accounts.compactMap { account in
            guard let id = UUID(uuidString: account.id), let rate = account.manualUSDToCNY else { return nil }
            return (id, rate)
        })
    }

    private var maximumSnapshotAge: TimeInterval { settings.snapshotMaximumAge }

    private var providerKinds: [UUID: ProviderKind] {
        Dictionary(uniqueKeysWithValues: detailConfigurations.map { ($0.id, $0.providerKind) })
    }

    /// Home projection: gateway configurations remain editable in settings, while
    /// the dashboard groups the read-only internal accounts by region or channel.
    public var dashboardAccounts: [AccountModel] {
        accounts.flatMap { parent -> [AccountModel] in
            guard !parent.isHidden else { return [] }
            guard parent.kind.isGateway else { return [parent] }
            guard let id = UUID(uuidString: parent.id),
                  let snapshot = snapshots.first(where: { $0.accountID == id }) else { return [] }
            if let report = snapshot.agent2api {
                return report.members.isEmpty ? [parent] : report.members.map {
                    makeAgentMember($0, parent: parent, snapshot: snapshot)
                }
            }
            return (snapshot.subAccounts ?? []).map { child in
                makeSubAccountModel(child, parent: parent, snapshot: snapshot)
            }
        }
    }

    private func makeAgentMember(_ member: Agent2APIMember, parent: AccountModel, snapshot: ProviderSnapshot) -> AccountModel {
        var model = AccountModel(id: parent.id + ":" + member.key, name: member.name, kind: .agent2api,
            baseURL: parent.baseURL, balance: nil, currency: .usd, status: parent.status,
            lastUpdated: snapshot.fetchedAt, isEnabled: parent.isEnabled, parentAccountID: snapshot.accountID,
            externalID: member.key, disabled: member.enabled == false)
        model.agentMember = member
        if case .error = parent.status { return model }
        if member.needsRelogin == true { model.status = .error("需要重新登录") }
        else if member.enabled == false { model.status = .warning("已停用") }
        else if member.available == false { model.status = .warning("账号不可用") }
        let calendar = BudgetService.calendar(for: .agent2api, fallback: self.calendar)
        if parent.isEnabled, snapshot.isCurrent(at: presentationDate, maximumAge: maximumSnapshotAge),
           calendar.isDate(snapshot.fetchedAt, inSameDayAs: presentationDate) {
            model.agentToday = snapshot.agent2api?.todayAccounts?[member.key]
            model.agentChannelToday = snapshot.agent2api?.todayProviders?[member.provider]
            // The gateway polls wallets independently, often much less frequently
            // than Relay polls the gateway. Label older readings separately.
            if let burn = member.quota?.burn, burn.applies(at: presentationDate, calendar: calendar) {
                model.agentDailyBurn = burn.amount
                model.agentBurnPartial = burn.partial(calendar: calendar)
                if presentationDate.timeIntervalSince(burn.currentAt) > maximumSnapshotAge {
                    model.agentBurnCachedAt = burn.currentAt
                }
            }
            if let quota = member.quota, quota.state == .measured, let sampled = quota.sampledAt,
               calendar.isDate(sampled, inSameDayAs: presentationDate),
               sampled <= presentationDate.addingTimeInterval(60) {
                model.agentBalance = quota.available
                model.agentUnlimited = quota.unlimited
                if presentationDate.timeIntervalSince(sampled) > maximumSnapshotAge {
                    model.agentCachedAt = sampled
                }
            }
        }
        return model
    }

    private func makeSubAccountModel(_ child: ProviderSubAccountSnapshot, parent: AccountModel, snapshot: ProviderSnapshot) -> AccountModel {
        let status: AccountStatus
        if case .error(let message) = parent.status { status = .error("网关同步失败：" + message) }
        else if !parent.isEnabled { status = .warning("网关已停用") }
        else if child.panelInfo?.authState == "restricted" { status = .error("账号受限") }
        else if child.panelInfo?.authState == "reauth" { status = .error("需要重新登录") }
        else if child.disabled || child.panelInfo?.authState == "disabled" { status = .warning("已停用") }
        else if child.paused { status = .warning("暂停选号") }
        else if child.panelInfo?.capped == true { status = .warning("已达日限额") }
        else if child.panelInfo?.reserveBlocked == true { status = .warning("已达保留积分") }
        else if child.cooling { status = .warning("冷却中") }
        else if let failures = child.consecutiveFailures, failures > 0 { status = .error("连续失败 \(failures) 次") }
        else if child.panelInfo?.authState == "session_dead" { status = .warning("会话异常") }
        else if child.panelInfo?.authState == "renew_dead" { status = .warning("续期失效") }
        else if child.panelInfo?.authState != "ok" { status = .warning("认证状态未知") }
        else { status = parent.status }
        let consumed = currentPanelPoints(snapshot, uid: child.externalID, realm: child.panelInfo?.realm)
        return AccountModel(
            id: child.id, name: child.displayName, kind: .workbuddy2api,
            baseURL: parent.baseURL, balance: nil, currency: .cny,
            status: status, lastUpdated: child.fetchedAt, isEnabled: parent.isEnabled,
            availablePoints: child.availablePoints, todayCreditUsage: consumed, parentAccountID: child.parentAccountID,
            externalID: child.externalID, disabled: child.disabled,
            panelInfo: child.panelInfo, paused: child.paused, cooling: child.cooling,
            consecutiveFailures: child.consecutiveFailures
        )
    }

    public var gatewayNotices: [String] {
        accounts.filter { $0.kind.isGateway && !$0.isHidden && $0.isEnabled }.compactMap { gateway in
            if let error = accountErrors[gateway.id] { return "\(gateway.name)：\(error)" }
            guard let id = UUID(uuidString: gateway.id),
                  let snapshot = snapshots.first(where: { $0.accountID == id }) else {
                return "\(gateway.name)：尚未同步内部账号"
            }
            if let report = snapshot.agent2api {
                if report.directoryUnavailable { return "\(gateway.name)：账号列表不可用，仅显示报表中的账号" }
                if report.members.isEmpty { return "\(gateway.name)：暂无内部账号" }
                let states = Set(report.members.compactMap { $0.quota?.state })
                let issues = [
                    states.contains(.denied) ? "额度权限不足" : nil,
                    states.contains(.unavailable) ? "额度读取异常" : nil,
                    states.contains(.failed) ? "额度查询失败" : nil,
                    states.contains(.stale) ? "额度已失效" : nil,
                    states.contains(.missing) ? "缺少额度快照" : nil
                ].compactMap { $0 }
                return issues.isEmpty ? nil : gateway.name + "：" + issues.joined(separator: " · ")
            }
            return snapshot.subAccounts?.isEmpty == true ? "\(gateway.name)：暂无内部账号" : nil
        }
    }

    private func currentPanelPoints(_ snapshot: ProviderSnapshot, at date: Date? = nil,
                                    uid: String? = nil, realm: String? = nil) -> CreditDashboardTotal? {
        let now = date ?? presentationDate
        guard snapshot.isCurrent(at: now, maximumAge: maximumSnapshotAge),
              accountErrors[snapshot.accountID.uuidString] == nil,
              let window = snapshot.workBuddy?.today,
              window.from == calendar.startOfDay(for: now),
              let usage = window.metrics(uid: uid, realm: realm), let points = usage.points else { return nil }
        let notes = [usage.sampleNote, window.partial ? "今日用量仅部分覆盖" : nil].compactMap { $0 }
        return CreditDashboardTotal(value: points, isComplete: usage.complete && !window.partial,
                                    coverageNote: notes.isEmpty ? nil : notes.joined(separator: " · "))
    }

    public func creditTotal(for kind: ProviderKind = .workbuddy2api, accountIDs: Set<UUID>? = nil, consumed: Bool = false) -> CreditDashboardTotal {
        let gateways = accounts.filter {
            $0.kind == kind && $0.isEnabled && !$0.isHidden &&
            (accountIDs == nil || UUID(uuidString: $0.id).map { accountIDs!.contains($0) } == true)
        }
        guard !gateways.isEmpty else { return CreditDashboardTotal(value: nil, isComplete: true) }
        var excluded = Set<UUID>()
        var total = Decimal.zero
        var coverageNote: String?
        func reading(_ snapshot: ProviderSnapshot) -> CreditDashboardTotal? {
            if consumed { return currentPanelPoints(snapshot) }
            return snapshot.creditMetrics?.available.map { CreditDashboardTotal(value: $0, isComplete: true) }
        }
        // A panel key addresses the whole pool. Duplicate configurations of
        // the same origin must not multiply either its credits or its usage.
        for group in Dictionary(grouping: gateways, by: SiteAccountGroup.identity).values {
            let ids = Set(group.compactMap { UUID(uuidString: $0.id) })
            let candidates = snapshots.filter { ids.contains($0.accountID) }
            guard candidates.count == ids.count,
                  let latest = candidates.max(by: { $0.fetchedAt < $1.fetchedAt }),
                  latest.isCurrent(at: presentationDate, maximumAge: maximumSnapshotAge),
                  accountErrors[latest.accountID.uuidString] == nil,
                  let result = reading(latest), let value = result.value,
                  candidates.filter({ $0.fetchedAt == latest.fetchedAt }).allSatisfy({ reading($0) == result }) else {
                excluded.formUnion(ids)
                continue
            }
            total += value
            if let note = result.coverageNote {
                coverageNote = coverageNote == nil ? note : "多个网关用量仅部分覆盖"
            }
        }
        return CreditDashboardTotal(value: excluded.isEmpty ? total : nil,
                                    isComplete: excluded.isEmpty && coverageNote == nil, excludedAccountIDs: excluded,
                                    coverageNote: excluded.isEmpty ? coverageNote : nil)
    }

    /// Agent2API reports cover the whole gateway, regardless of which key read them.
    func agentUsage(for ids: Set<UUID>) -> Agent2APIUsage? {
        let calendar = BudgetService.calendar(for: .agent2api, fallback: self.calendar)
        return snapshots.filter {
            ids.contains($0.accountID) && $0.agent2api != nil &&
            $0.isCurrent(at: presentationDate, maximumAge: maximumSnapshotAge) &&
            calendar.isDate($0.fetchedAt, inSameDayAs: presentationDate)
        }.max { $0.fetchedAt < $1.fetchedAt }?.agent2api?.today
    }

    public func balanceTotal(for kind: ProviderKind) -> DashboardTotal {
        let ids = Set(accounts.filter { $0.kind == kind && $0.isEnabled && !$0.isHidden }.compactMap { UUID(uuidString: $0.id) })
        return DashboardAggregator.balanceTotal(snapshots: snapshots.filter { ids.contains($0.accountID) },
            targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: ids,
            manualUSDToCNY: manualExchangeRates, maximumAge: maximumSnapshotAge)
    }

    public func todaySpendTotal(for kind: ProviderKind) -> DashboardTotal {
        let ids = Set(accounts.filter { $0.kind == kind && $0.isEnabled && !$0.isHidden }.compactMap { UUID(uuidString: $0.id) })
        return DashboardAggregator.todaySpendTotal(snapshots: snapshots.filter { ids.contains($0.accountID) },
            targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: ids,
            calendar: calendar, manualUSDToCNY: manualExchangeRates,
            maximumAge: maximumSnapshotAge, providerKinds: providerKinds)
    }

    /// Site-scoped totals share the dashboard's clock, FX and completeness rules.
    /// Search only changes which rows are visible, never the members of this set.
    public func balanceTotal(forAccountIDs ids: Set<UUID>) -> DashboardTotal {
        let eligible = ids.intersection(expectedAccountIDs)
        return DashboardAggregator.balanceTotal(snapshots: snapshots.filter { eligible.contains($0.accountID) },
            targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: eligible,
            manualUSDToCNY: manualExchangeRates, maximumAge: maximumSnapshotAge)
    }

    public func todaySpendTotal(forAccountIDs ids: Set<UUID>) -> DashboardTotal {
        let eligible = ids.intersection(expectedAccountIDs)
        return DashboardAggregator.todaySpendTotal(snapshots: snapshots.filter { eligible.contains($0.accountID) },
            targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: eligible,
            calendar: calendar, manualUSDToCNY: manualExchangeRates,
            maximumAge: maximumSnapshotAge, providerKinds: providerKinds)
    }

    public var balanceTotalCNY: DashboardTotal {
        DashboardAggregator.balanceTotal(snapshots: snapshots, targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: expectedAccountIDs, manualUSDToCNY: manualExchangeRates, maximumAge: maximumSnapshotAge)
    }

    public var todaySpendTotalCNY: DashboardTotal {
        DashboardAggregator.todaySpendTotal(snapshots: snapshots, targetCurrency: settings.baseCurrency, now: presentationDate, expectedAccountIDs: expectedAccountIDs, calendar: calendar, manualUSDToCNY: manualExchangeRates, maximumAge: maximumSnapshotAge, providerKinds: providerKinds)
    }

    /// Each provider's local day follows the same calendar as its detail page.
    /// Use the live dashboard total for today and cached daily records for earlier days.
    public var dashboardSpendTrend: [Decimal?] {
        let ids = expectedAccountIDs
        return (-6...0).map { offset in
            if offset == 0 {
                let today = todaySpendTotalCNY
                return today.isComplete ? today.value?.amount : nil
            }
            var values = [UUID: MoneyValue]()
            for configuration in detailConfigurations where ids.contains(configuration.id) {
                let providerCalendar = BudgetService.calendar(for: configuration.providerKind, fallback: calendar)
                guard let day = providerCalendar.date(byAdding: .day, value: offset,
                    to: providerCalendar.startOfDay(for: presentationDate)) else { continue }
                let record = detailHistory[configuration.id]?.filter {
                    providerCalendar.isDate($0.day, inSameDayAs: day)
                }.max { $0.updatedAt < $1.updatedAt }
                values[configuration.id] = record?.spend
            }
            return DashboardAggregator.historicalSpendTotal(values: values, snapshots: snapshots,
                expectedAccountIDs: ids, targetCurrency: settings.baseCurrency, now: presentationDate,
                manualUSDToCNY: manualExchangeRates)
        }
    }

    public var hasLowBalance: Bool {
        accounts.contains { account in
            guard account.isEnabled, !account.isHidden else { return false }
            if case .warning(let message) = account.status { return message == "余额低于阈值" }
            return false
        }
    }

    public var hasAnyWarning: Bool {
        dashboardAccounts.contains { account in
            switch account.status {
            case .ok: return false
            case .warning, .error, .retrying: return true
            }
        }
    }

    private func startAutomaticRefresh(refreshImmediately: Bool = false) {
        guard automaticallyRefresh && storageAvailability.isAvailable && !isApplyingTransferredData else { return }
        refreshLoopTask?.cancel()
        let interval = settings.refreshSleepNanoseconds
        refreshLoopTask = Task { @MainActor [weak self] in
            if refreshImmediately { self?.enqueueAutomaticRefreshes() }
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
                guard !Task.isCancelled, self != nil else { return }
                self?.enqueueAutomaticRefreshes()
            }
        }
    }

    private func enqueueAutomaticRefreshes() {
        guard automaticallyRefresh && storageAvailability.isAvailable && !isApplyingTransferredData else { return }
        refreshCoordinator.enqueueScheduledRefreshes(interval: Double(max(60, settings.refreshIntervalSeconds)))
    }

    /// Invalidate day-scoped values even when offline or provider refresh fails.
    /// Also serves as a deterministic clock seam for regression checks.
    func updateTemporalPresentation(at now: Date) {
        reloadFromRepository(synchronize: false, now: now)
    }

    private func startPresentationUpdates() {
        presentationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let calendar = self?.calendar else { return }
                let now = Date()
                let midnight = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) ?? now.addingTimeInterval(60)
                let delay = max(0.1, min(60, midnight.timeIntervalSince(now)))
                do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.updateTemporalPresentation(at: Date())
                self?.enqueueAutomaticRefreshes()
            }
        }
        // Re-evaluate immediately after sleep, activation, or timezone changes.
        let notifications = [
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification),
            NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange),
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
        ]
        for publisher in notifications {
            publisher.receive(on: RunLoop.main).sink { [weak self] _ in
                self?.updateTemporalPresentation(at: Date())
                self?.enqueueAutomaticRefreshes()
            }.store(in: &clockObservers)
        }
    }

    deinit {
        refreshLoopTask?.cancel()
        presentationTask?.cancel()
        syncReloadTask?.cancel()
    }

    private func reloadFromRepository(synchronize: Bool = true, now: Date = Date()) {
        let started = RepositoryPerformanceClock.now()
        defer { projectionReloadMilliseconds = RepositoryPerformanceClock.elapsedMilliseconds(since: started) }
        guard storageAvailability.isAvailable else {
            repositoryErrorMessage = storageAvailability.message
            globalErrorMessage = storageAvailability.message
            syncStatus = .unavailable
            return
        }
        do {
            // Publish the local projection immediately; file exchange runs serially off-actor.
            let previousInterval = settings.refreshIntervalSeconds
            let loadedSettings = try repository.settings()
            let configurations = try repository.fetchAccounts()
            let cleanupCount = try repository.pendingCredentialCleanup().count
            var loadedSnapshots: [ProviderSnapshot] = []
            var loadedHistory: [UUID: [DailyUsageRecord]] = [:]
            var loadedAccounts: [AccountModel] = []
            for configuration in configurations {
                let snapshot = try repository.snapshot(accountID: configuration.id)
                if let snapshot { loadedSnapshots.append(snapshot) }
                loadedHistory[configuration.id] = try repository.dailyUsage(accountID: configuration.id, limit: nil)
                loadedAccounts.append(makeAccountModel(
                    configuration: configuration,
                    snapshot: snapshot,
                    errorMessage: accountErrors[configuration.id.uuidString],
                    now: now
                ))
            }
            // Publish only after the entire read succeeds; failures cannot look
            // like deletions or discard the last complete detail projection.
            if let previousError = repositoryErrorMessage, globalErrorMessage == previousError {
                globalErrorMessage = nil
            }
            settings = loadedSettings
            pendingCredentialCleanupCount = cleanupCount
            presentationDate = now
            expectedAccountIDs = Set(configurations.filter { $0.isEnabled && !$0.isHidden && !$0.providerKind.isGateway }.map(\.id))
            detailConfigurations = configurations
            detailSnapshots = loadedSnapshots
            detailHistory = loadedHistory
            accounts = loadedAccounts
            let enabledIDs = Set(configurations.filter(\.isEnabled).map(\.id))
            snapshots = loadedSnapshots.filter { enabledIDs.contains($0.accountID) }
            repositoryErrorMessage = nil
            if previousInterval != settings.refreshIntervalSeconds { startAutomaticRefresh() }
            scheduleAutomaticBackup()
            if synchronize {
                notifyBudgetAccountsIfNeeded()
                notifyLowBalanceAccountsIfNeeded()
                scheduleSyncReload()
            }
        } catch {
            // The last complete read remains authoritative, but clock-scoped
            // values must still expire while storage is unavailable.
            presentationDate = now
            accounts = detailConfigurations.map { configuration in
                makeAccountModel(
                    configuration: configuration,
                    snapshot: detailSnapshots.first(where: { $0.accountID == configuration.id }),
                    errorMessage: accountErrors[configuration.id.uuidString],
                    now: now
                )
            }
            let message = Self.userFacingMessage(for: error)
            repositoryErrorMessage = message
            globalErrorMessage = message
        }
    }

    private func scheduleAutomaticBackup() {
        guard automaticallyRefresh, storageAvailability.isAvailable, !isApplyingTransferredData,
              backupTask == nil, let data = try? repository.syncData(), !data.accounts.isEmpty else { return }
        backupTask = Task { @MainActor [weak self] in
            defer { self?.backupTask = nil }
            do {
                _ = try await self?.backupService.createIfNeeded(data)
                self?.backupErrorMessage = nil
            } catch { self?.backupErrorMessage = "本机备份未能保存：" + error.localizedDescription }
        }
    }

    private func nextBudgetEvent(for id: UUID, at now: Date) -> BudgetAlertEvent? {
        guard let account = detailConfigurations.first(where: { $0.id == id }), account.isEnabled, !account.isHidden,
              let snapshot = detailSnapshots.first(where: { $0.accountID == id }),
              now.timeIntervalSince(snapshot.fetchedAt) <= settings.snapshotMaximumAge,
              snapshot.fetchedAt <= now.addingTimeInterval(60) else { return nil }
        return BudgetService.nextAlert(accountID: id, accountName: account.displayName,
            isEnabled: account.isEnabled, budget: account.monthlyBudget, snapshot: snapshot,
            state: budgetAlertState, now: now, calendar: BudgetService.calendar(for: account.providerKind, fallback: calendar))
    }

    private func notifyBudgetAccountsIfNeeded() {
        guard automaticallyRefresh, storageAvailability.isAvailable, !isApplyingTransferredData,
              UserDefaults.standard.bool(forKey: "budgetNotificationsEnabled") else { return }
        let events = detailConfigurations.compactMap { account -> BudgetAlertEvent? in
            guard !pendingBudgetNotificationIDs.contains(account.id) else { return nil }
            return nextBudgetEvent(for: account.id, at: Date())
        }
        for event in events {
            pendingBudgetNotificationIDs.insert(event.key.accountID)
            Task { @MainActor [weak self] in
                guard let self else { return }
                defer { self.pendingBudgetNotificationIDs.remove(event.key.accountID) }
                let center = UNUserNotificationCenter.current()
                let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) == true
                await NotificationStatusService.shared.refresh()
                guard granted,
                      UserDefaults.standard.bool(forKey: "budgetNotificationsEnabled"),
                      !self.isApplyingTransferredData,
                      let current = self.nextBudgetEvent(for: event.key.accountID, at: Date()), current.key == event.key else { return }
                let content = UNMutableNotificationContent()
                content.title = current.title
                content.body = current.message
                content.sound = .default
                do {
                    try await center.add(UNNotificationRequest(identifier: current.notificationIdentifier, content: content, trigger: nil))
                    NotificationStatusService.shared.recordSuccess()
                    self.budgetAlertState.markDelivered(current)
                    let provider = self.accountConfiguration(id: current.key.accountID)?.providerKind ?? .pipio
                    self.budgetAlertState.retain(month: BudgetService.monthKey(at: Date(), calendar: BudgetService.calendar(for: provider, fallback: self.calendar)), accountID: current.key.accountID)
                    if let bytes = try? JSONEncoder().encode(self.budgetAlertState) { UserDefaults.standard.set(bytes, forKey: "relay-budget-alert-state") }
                } catch { NotificationStatusService.shared.recordFailure() }
            }
        }
    }

    private func notifyLowBalanceAccountsIfNeeded() {
        guard storageAvailability.isAvailable, !isApplyingTransferredData else { return }
        guard UserDefaults.standard.bool(forKey: "lowBalanceNotificationsEnabled") else { return }
        let today = calendar.startOfDay(for: Date())
        let lowBalanceAccounts = accounts.filter { account in
            guard account.isEnabled, !account.isHidden else { return false }
            if case .warning(let message) = account.status { return message == "余额低于阈值" }
            return false
        }
        let pending = lowBalanceAccounts.compactMap { account -> (AccountModel, UUID)? in
            guard let id = UUID(uuidString: account.id),
                  !pendingLowBalanceNotificationIDs.contains(id),
                  storedLowBalanceNotificationDate(for: id) != today else { return nil }
            return (account, id)
        }
        guard !pending.isEmpty else { return }
        pendingLowBalanceNotificationIDs.formUnion(pending.map(\.1))
        Task { @MainActor [weak self] in
            guard let self else { return }
            let center = UNUserNotificationCenter.current()
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            await NotificationStatusService.shared.refresh()
            guard granted else {
                self.pendingLowBalanceNotificationIDs.subtract(pending.map(\.1))
                return
            }
            for (_, id) in pending {
                guard self.storageAvailability.isAvailable,
                      UserDefaults.standard.bool(forKey: "lowBalanceNotificationsEnabled"),
                      self.calendar.isDate(Date(), inSameDayAs: today),
                      self.storedLowBalanceNotificationDate(for: id) != today,
                      let account = self.accounts.first(where: { $0.id == id.uuidString }),
                      account.isEnabled, !account.isHidden,
                      let threshold = account.lowBalanceThreshold, let balance = account.balance,
                      balance < threshold else { continue }
                let content = UNMutableNotificationContent()
                content.title = "Relay 低余额提醒"
                content.body = "账号“\(account.name)”已低于余额阈值。"
                content.sound = .default
                let request = UNNotificationRequest(
                    identifier: "relay.low-balance.\(id.uuidString).\(Int(today.timeIntervalSince1970))",
                    content: content,
                    trigger: nil
                )
                do {
                    try await center.add(request)
                    NotificationStatusService.shared.recordSuccess()
                    UserDefaults.standard.set(today.timeIntervalSince1970, forKey: lowBalanceNotificationKey(for: id))
                } catch {
                    self.pendingLowBalanceNotificationIDs.remove(id)
                    NotificationStatusService.shared.recordFailure()
                }
            }
            self.pendingLowBalanceNotificationIDs.subtract(pending.map(\.1))
        }
    }

    private func storedLowBalanceNotificationDate(for id: UUID) -> Date? {
        guard let timestamp = UserDefaults.standard.object(forKey: lowBalanceNotificationKey(for: id)) as? Double else { return nil }
        return calendar.startOfDay(for: Date(timeIntervalSince1970: timestamp))
    }

    private func lowBalanceNotificationKey(for id: UUID) -> String {
        "relay.low-balance-notified.\(id.uuidString)"
    }

    private func makeAccountModel(
        configuration: AccountConfiguration,
        snapshot: ProviderSnapshot?,
        errorMessage: String?,
        now: Date
    ) -> AccountModel {
        let status: AccountStatus
        if !configuration.isEnabled {
            status = .warning("已停用")
        } else if accountHealthStates[configuration.id]?.phase.isActive == true {
            let retryAt = accountHealthStates[configuration.id]?.retryAt
            let seconds = retryAt.map { Int(max(0, min(86_400, $0.timeIntervalSince(now)))) } ?? 0
            status = .retrying(seconds: seconds)
        } else if let errorMessage {
            status = .error(errorMessage)
        } else if let snapshot {
            if !snapshot.isCurrent(at: now, maximumAge: maximumSnapshotAge) {
                status = .warning("使用上次成功数据")
            } else if let threshold = configuration.lowBalanceThreshold,
               let balance = snapshot.balance?.amount, balance < threshold {
                status = .warning("余额低于阈值")
            } else {
                status = snapshot.accountFreshness == .partial ? .warning("部分指标不可用") : .ok
            }
        } else {
            status = .warning("尚未同步")
        }

        let dailyCalendar = BudgetService.calendar(for: configuration.providerKind, fallback: calendar)
        let sameMonth = snapshot.map { dailyCalendar.isDate($0.fetchedAt, equalTo: now, toGranularity: .month) } ?? false
        return AccountModel(
            id: configuration.id.uuidString,
            name: configuration.displayName,
            kind: configuration.providerKind,
            baseURL: configuration.siteOrigin.absoluteString,
            balance: snapshot?.balance?.amount,
            currency: snapshot?.balance?.currency ?? snapshot?.rate.nativeCurrency ?? .cny,
            todaySpend: snapshot?.todaySpend(on: now, calendar: dailyCalendar)?.amount,
            monthSpend: sameMonth ? snapshot?.monthSpend?.amount : nil,
            status: status,
            lastUpdated: snapshot?.fetchedAt,
            isEnabled: configuration.isEnabled,
            isHidden: configuration.isHidden,
            lowBalanceThreshold: configuration.lowBalanceThreshold,
            manualUSDToCNY: configuration.manualUSDToCNY,
            quotaPerUnit: snapshot?.rate.quotaPerUnit,
            siteUSDToCNY: snapshot?.rate.nativeCurrency == .usd ? snapshot?.rate.conversionToCNY : nil,
            siteRateIsExpired: snapshot?.rate.isExpired(at: now) ?? false,
            availablePoints: snapshot?.creditMetrics?.available,
            todayCreditUsage: snapshot.flatMap { currentPanelPoints($0, at: now) }
        )
    }

    private static func userFacingMessage(for error: Error) -> String {
        if let localized = error as? LocalizedError, let description = localized.errorDescription {
            return description
        }
        return "本地数据暂时不可用。"
    }
}

enum SettingsEditError: LocalizedError {
    case concurrentChange
    var errorDescription: String? { "同一项设置已在其他位置修改。请放弃更改后重新打开设置，核对最新值。" }
}
