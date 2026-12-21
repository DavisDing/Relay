import Foundation

private struct FormPreferencesAdapter: ProviderAdapter {
    var kind: ProviderKind = .pipio
    var duringValidation: (@MainActor @Sendable (UUID) async throws -> Void)?
    func fetchAccountRate(for account: AccountConfiguration, credential: ProviderCredential) async throws -> AccountRate {
        AccountRate(accountID: account.id, source: .providerNativeCurrency, nativeCurrency: .cny)
    }
    func validateAccount(_ account: AccountConfiguration, credential: ProviderCredential) async throws {
        try await duringValidation?(account.id)
    }
    func fetchSnapshot(for account: AccountConfiguration, credential: ProviderCredential, rate: AccountRate,
                       now: Date, calendar: Calendar) async throws -> ProviderSnapshot {
        if kind == .workbuddy2api {
            return ProviderSnapshot(accountID: account.id, balance: nil, todaySpend: nil, monthSpend: nil,
                requestCount: nil, capabilities: [], freshness: .fresh, fetchedAt: now, rate: rate)
        }
        return ProviderSnapshot(accountID: account.id, balance: MoneyValue(amount: 50, currency: .cny),
                         todaySpend: MoneyValue(amount: 2, currency: .cny), monthSpend: MoneyValue(amount: 10, currency: .cny),
                         requestCount: nil, capabilities: [.balance, .monthlyUsage], freshness: .fresh, fetchedAt: now, rate: rate)
    }
}

private actor RetryCleanupCredentials: CredentialStore {
    private var fail = true
    var removed: [String] = []
    func save(_ credential: ProviderCredential, reference: String) async throws {}
    func read(reference: String) async throws -> ProviderCredential { throw CredentialStoreError.notFound }
    func delete(reference: String) async throws {
        if fail { fail = false; throw CredentialStoreError.writeFailed }
        removed.append(reference)
    }
}

private enum FormPreferencesFailure: Error { case injected }

@MainActor
private final class FormPreferencesRepository: LocalRepository {
    let underlying = InMemoryLocalRepository()
    var failAccountSave = false
    var writes = 0
    func fetchAccounts() throws -> [AccountConfiguration] { try underlying.fetchAccounts() }
    func account(id: UUID) throws -> AccountConfiguration? { try underlying.account(id: id) }
    func commitNewAccount(_ account: AccountConfiguration, snapshot: ProviderSnapshot, history: [DailyUsageRecord]) throws {
        if failAccountSave { throw FormPreferencesFailure.injected }
        writes += 1
        try underlying.commitNewAccount(account, snapshot: snapshot, history: history)
    }
    func upsertAccount(_ account: AccountConfiguration) throws {
        if failAccountSave { throw FormPreferencesFailure.injected }
        writes += 1
        try underlying.upsertAccount(account)
    }
    func deleteAccount(id: UUID) throws { try underlying.deleteAccount(id: id) }
    func snapshot(accountID: UUID) throws -> ProviderSnapshot? { try underlying.snapshot(accountID: accountID) }
    func upsertSnapshot(_ snapshot: ProviderSnapshot) throws { try underlying.upsertSnapshot(snapshot) }
    func commitRefresh(_ snapshot: ProviderSnapshot, dailyUsage: DailyUsageRecord?) throws { try underlying.commitRefresh(snapshot, dailyUsage: dailyUsage) }
    func dailyUsage(accountID: UUID, limit: Int?) throws -> [DailyUsageRecord] { try underlying.dailyUsage(accountID: accountID, limit: limit) }
    func upsertDailyUsage(_ record: DailyUsageRecord) throws { try underlying.upsertDailyUsage(record) }
    func settings() throws -> RelaySettings { try underlying.settings() }
    func updateSettings(_ settings: RelaySettings) throws { try underlying.updateSettings(settings) }
    func syncData() throws -> RelaySyncData { try underlying.syncData() }
    func mergeSyncData(_ data: RelaySyncData) throws { try underlying.mergeSyncData(data) }
}

@MainActor
enum AccountFormPreferencesChecks {
    static func run() async throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw NSError(domain: "AccountFormPreferencesChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
        }
        try await checkWritesAndDefaults()
        try await checkDeletionDuringValidation()
        try await checkDestinationChange()
        try await checkCleanupRetry()
        let repository = FormPreferencesRepository()
        let credentials = InMemoryCredentialStore()
        let service = AccountService(repository: repository, credentialStore: credentials,
                                     adapters: ProviderAdapterRegistry(adapters: [FormPreferencesAdapter()]))
        let secret = ProviderCredential(secret: "fixture-only", pipioUserID: "1")
        let initialBudget = MoneyValue(amount: 100, currency: .cny)
        let draft = AccountDraft(displayName: "Initial", providerKind: .pipio, baseURL: "https://example.invalid",
                                 credential: secret, monthlyBudget: initialBudget, groupName: " production ", isPinned: true)
        let created = try await service.addAccount(draft)
        let stored = try repository.account(id: created.id)!
        try require(stored.monthlyBudget == initialBudget && stored.groupName == "production" && stored.isPinned,
                    "Add form preferences persist alongside account identity")
        let writesBefore = repository.writes
        let editedBudget = MoneyValue(amount: 200, currency: .usd)
        try await service.updateAccount(accountID: created.id, displayName: "Edited", lowBalanceThreshold: 15,
                                        preferences: .set(monthlyBudget: editedBudget, groupName: " research ", isPinned: false))
        let edited = try repository.account(id: created.id)!
        try require(repository.writes == writesBefore + 1 && edited.displayName == "Edited" && edited.lowBalanceThreshold == 15
                    && edited.monthlyBudget == editedBudget && edited.groupName == "research" && !edited.isPinned,
                    "Edit writes all metadata once, with no separate preference transaction")
        let credentialAfterEdit = try await credentials.read(reference: created.credentialReference)
        try require(credentialAfterEdit == secret, "Preferences-only editing retains credentials")
        try await service.updateAccount(accountID: created.id, displayName: "Legacy", lowBalanceThreshold: 18)
        let legacy = try repository.account(id: created.id)!
        try require(legacy.monthlyBudget == editedBudget && legacy.groupName == "research" && !legacy.isPinned,
                    "Default unchanged preserves preferences for legacy edit callers")
        let beforeInvalid = try repository.syncData()
        for preference in [AccountPreferencesUpdate.set(monthlyBudget: MoneyValue(amount: 0, currency: .cny), groupName: "valid", isPinned: true),
                           .set(monthlyBudget: nil, groupName: String(repeating: "a", count: 41), isPinned: true)] {
            do {
                try await service.updateAccount(accountID: created.id, displayName: "Must not save", lowBalanceThreshold: 0,
                                                replacementCredential: ProviderCredential(secret: "replacement", pipioUserID: "2"),
                                                preferences: preference)
                throw NSError(domain: "Expected invalid preferences", code: 1)
            } catch AccountPreferencesError.invalidBudget {} catch AccountPreferencesError.groupTooLong {}
        }
        let afterInvalid = try repository.syncData()
        let credentialAfterInvalid = try await credentials.read(reference: created.credentialReference)
        try require(afterInvalid.hasSameContent(as: beforeInvalid) && credentialAfterInvalid == secret,
                    "Invalid preferences leave all metadata and secrets unchanged")

        repository.failAccountSave = true
        do {
            try await service.updateAccount(accountID: created.id, displayName: "Must roll back", lowBalanceThreshold: 1,
                                            replacementCredential: ProviderCredential(secret: "replacement", pipioUserID: "2"),
                                            preferences: .set(monthlyBudget: nil, groupName: nil, isPinned: true))
            throw NSError(domain: "Expected account save failure", code: 1)
        } catch FormPreferencesFailure.injected {}
        let afterFailure = try repository.syncData()
        let credentialAfterFailure = try await credentials.read(reference: created.credentialReference)
        try require(afterFailure.hasSameContent(as: beforeInvalid) && credentialAfterFailure == secret,
                    "Failed combined account save preserves metadata and rolls back changed credentials")
        repository.failAccountSave = false
        try await service.updateAccount(accountID: created.id, displayName: "Cleared", lowBalanceThreshold: 20,
                                        preferences: .set(monthlyBudget: nil, groupName: "  ", isPinned: false))
        let cleared = try repository.account(id: created.id)!
        try require(cleared.monthlyBudget == nil && cleared.groupName == nil && !cleared.isPinned,
                    "Explicit empty form values clear optional preferences")

        let invalidAddService = AccountService(repository: repository, credentialStore: credentials,
                                              adapters: ProviderAdapterRegistry(adapters: []))
        let invalidDraft = AccountDraft(displayName: "Bad", providerKind: .pipio, baseURL: "https://example.invalid",
                                        credential: secret, monthlyBudget: MoneyValue(amount: -1, currency: .cny))
        for probe in [true, false] {
            do {
                if probe { _ = try await invalidAddService.probe(invalidDraft) }
                else { _ = try await invalidAddService.addAccount(invalidDraft) }
                throw NSError(domain: "Expected preflight validation", code: 1)
            } catch AccountPreferencesError.invalidBudget {}
        }
        try require(try repository.fetchAccounts().count == 1, "Invalid add or probe creates no extra account")
        let gateway = AccountConfiguration(displayName: "Gateway", providerKind: .workbuddy2api,
                                           siteOrigin: URL(string: "http://localhost:7863")!, groupName: "old", isPinned: false)
        try repository.upsertAccount(gateway)
        try await service.updateAccount(accountID: gateway.id, displayName: "Gateway", lowBalanceThreshold: nil,
                                        preferences: .set(monthlyBudget: nil, groupName: "gateway-group", isPinned: true))
        let gatewayEdited = try repository.account(id: gateway.id)!
        try require(gatewayEdited.monthlyBudget == nil && gatewayEdited.groupName == "gateway-group" && gatewayEdited.isPinned,
                    "Gateway supports group and pin without reliable monthly spend")
        do {
            try await service.updateAccount(accountID: gateway.id, displayName: "Gateway", lowBalanceThreshold: nil,
                                            preferences: .set(monthlyBudget: initialBudget, groupName: nil, isPinned: false))
            throw NSError(domain: "Expected unsupported gateway budget", code: 1)
        } catch AccountPreferencesError.unsupportedBudget {}
        print("PASSED: add/edit atomic preferences, validation preservation, unchanged secrets, credential rollback and gateway limits")
    }

    private static func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !value() { throw NSError(domain: "AccountFormPreferencesChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message]) }
    }

    private static func checkWritesAndDefaults() async throws {
        let repo = InMemoryLocalRepository()
        let baseline = RelaySettings(defaultLowBalanceThreshold: 53, historyRetention: .oneMonth)
        try repo.updateSettings(baseline)
        let service = AccountService(repository: repo, credentialStore: InMemoryCredentialStore(),
                                     adapters: .init(adapters: [FormPreferencesAdapter()]))
        func add(_ threshold: Decimal? = nil) async throws -> AccountConfiguration {
            try await service.addAccount(AccountDraft(displayName: "fixture", providerKind: .pipio,
                baseURL: "https://a.invalid", credential: ProviderCredential(secret: "fixture", pipioUserID: "1"),
                lowBalanceThreshold: threshold))
        }
        let account = try await add()
        let explicit = try await add(0)
        try check(account.lowBalanceThreshold == 53 && explicit.lowBalanceThreshold == 0,
                  "Same-currency additions inherit the saved default, unless explicitly overridden")
        var foreign = baseline
        foreign.baseCurrency = .usd
        try repo.updateSettings(foreign)
        let differentCurrency = try await add()
        try check(differentCurrency.lowBalanceThreshold == 20, "Do not convert an unrelated currency preference without a conversion policy")
        try repo.updateSettings(baseline)
        try check(MoneyValue.parseThreshold(" 0.25 ") == 0.25 && MoneyValue.parseThreshold("3usd") == nil &&
                  MoneyValue.parseThreshold("1000000000000") != nil && MoneyValue.parseThreshold("-1") == nil,
                  "Threshold parser accepts bounded full numbers only")
        let before = try repo.syncData()
        for invalid: Decimal in [-1, 1_000_000_000_001, .nan] {
            do { _ = try await add(invalid); throw FormPreferencesFailure.injected }
            catch AccountServiceError.invalidThreshold {}
            do {
                try await service.updateAccount(accountID: account.id, displayName: "bad", lowBalanceThreshold: invalid)
                throw FormPreferencesFailure.injected
            } catch AccountServiceError.invalidThreshold {}
            var remote = account
            remote.lowBalanceThreshold = invalid
            do {
                try repo.mergeSyncData(RelaySyncData(accounts: [remote], snapshots: [], dailyUsage: [], settings: baseline))
                throw FormPreferencesFailure.injected
            } catch LocalRepositoryError.corruptData {}
        }
        try check(try repo.syncData().hasSameContent(as: before), "Rejected thresholds leave all account and history data unchanged")
        _ = try DataTransferService.exportConfiguration(repo.syncData())
        _ = try DataTransferService.decodeBackup(DataTransferService.exportBackup(repo.syncData()))
        let store = RelayStore(repository: repo, credentialStore: InMemoryCredentialStore(), adapters: .init(adapters: []), automaticallyRefresh: false)
        let old = Calendar.current.date(byAdding: .day, value: -70, to: Date())!
        let record = DailyUsageRecord(accountID: account.id, day: old, spend: MoneyValue(amount: 1, currency: .cny))
        var remote = baseline
        remote.historyRetention = .oneYear
        remote.defaultLowBalanceThreshold = 70
        try repo.mergeSyncData(RelaySyncData(accounts: before.accounts, snapshots: [], dailyUsage: [record],
            settings: remote, settingsUpdatedAt: Date().addingTimeInterval(60)))
        try check(try store.settingsToSave(baseline, basedOn: baseline) == nil, "Closing untouched settings skips writing stale values")
        var draft = baseline
        draft.showTodayInMenuBar.toggle()
        let rebased = try store.settingsToSave(draft, basedOn: baseline)!
        try check(store.updateSettings(rebased) == nil && rebased.historyRetention == .oneYear && rebased.defaultLowBalanceThreshold == 70,
                  "Unrelated local edits keep newly synced fields")
        try check(try repo.syncData().dailyUsage.contains(record) && repo.account(id: account.id)?.lowBalanceThreshold == 53,
                  "A settings save neither prunes newly synchronized history nor resets existing thresholds")
        draft.historyRetention = .halfYear
        do { _ = try store.settingsToSave(draft, basedOn: baseline); throw FormPreferencesFailure.injected }
        catch SettingsEditError.concurrentChange {}
        print("PASSED: default and bounded thresholds, export/backup, no-op settings, independent edits and concurrent conflict")
    }

    private static func checkDeletionDuringValidation() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("data.json")
        let repo = try FileLocalRepository(fileURL: url), credentials = InMemoryCredentialStore()
        let account = AccountConfiguration(displayName: "A", providerKind: .pipio, siteOrigin: URL(string: "https://a.invalid")!)
        try repo.upsertAccount(account)
        try await credentials.save(ProviderCredential(secret: "before"), reference: account.credentialReference)
        let deleting = AccountService(repository: repo, credentialStore: credentials, adapters: .init(adapters: []))
        let adapter = FormPreferencesAdapter(duringValidation: { id in try await deleting.deleteAccount(id: id) })
        let editing = AccountService(repository: repo, credentialStore: credentials, adapters: .init(adapters: [adapter]))
        do {
            try await editing.updateAccount(accountID: account.id, displayName: "B", lowBalanceThreshold: 1,
                replacementCredential: ProviderCredential(secret: "after"))
            throw FormPreferencesFailure.injected
        } catch AccountServiceError.accountChanged {}
        let reopened = try FileLocalRepository(fileURL: url).syncData()
        try check(reopened.accounts.isEmpty && reopened.deletedAccountIDs[account.id] != nil,
                  "An account deleted during provider validation stays deleted after reopening")
        do {
            _ = try await credentials.read(reference: account.credentialReference)
            throw FormPreferencesFailure.injected
        } catch CredentialStoreError.notFound {}
        print("PASSED: deletion during validation preserves the tombstone and cannot recreate account or credential")
    }

    private static func checkDestinationChange() async throws {
        let repo = InMemoryLocalRepository(), credentials = InMemoryCredentialStore()
        let adapter = FormPreferencesAdapter(kind: .workbuddy2api)
        let rates = RateService()
        let service = AccountService(repository: repo, credentialStore: credentials,
            adapters: .init(adapters: [adapter]), rateService: rates)
        let gateway = try await service.addAccount(AccountDraft(displayName: "gateway", providerKind: .workbuddy2api,
            baseURL: "https://a.invalid", credential: ProviderCredential(secret: "offline")))
        let day = Calendar.current.startOfDay(for: Date())
        let record = DailyUsageRecord(accountID: gateway.id, day: day, spend: nil,
            workBuddy: WorkBuddyWindow(from: day, to: Date(), totals: WorkBuddyMetrics(requests: 1, credits: 4, creditSamples: 1)))
        try repo.upsertDailyUsage(record)
        let original = try repo.syncData()
        try check(!original.snapshots.isEmpty && gateway.lowBalanceThreshold == nil, "Gateway has baseline but no currency threshold")
        try await service.updateAccount(accountID: gateway.id, displayName: "B", lowBalanceThreshold: nil,
                                        replacementBaseURL: "https://b.invalid")
        let moved = try repo.syncData()
        try check(moved.snapshots.isEmpty && moved.dailyUsage.isEmpty, "Local origin edit clears old records")
        for result in [try SyncMerge.merge(original, moved), try SyncMerge.merge(moved, original)] {
            let repeated = try SyncMerge.merge(result, original)
            try check(repeated.accounts.first?.siteOrigin.host == "b.invalid" && repeated.snapshots.isEmpty && repeated.dailyUsage.isEmpty,
                      "Stale origin cannot reintroduce snapshots or history in either merge direction")
        }
        var renamed = gateway; renamed.displayName = "renamed"; renamed.updatedAt = Date().addingTimeInterval(10)
        let changed = RelaySyncData(accounts: [renamed], snapshots: [], dailyUsage: [], settings: original.settings)
        let retained = try SyncMerge.merge(original, changed)
        try check(retained.snapshots == original.snapshots && retained.dailyUsage == [record], "Renames preserve same-destination records")
        await rates.seed(AccountRate(accountID: gateway.id, source: .providerNativeCurrency, nativeCurrency: .usd), for: gateway)
        let fresh = try await rates.resolve(account: moved.accounts[0], credential: ProviderCredential(secret: "offline"),
            adapter: adapter, persistedRate: nil, forceRefresh: false, refreshInterval: .manual)
        try check(fresh.rate.nativeCurrency == .cny, "A cached rate must not follow the account to a different destination")
        print("PASSED: local gateway move, bidirectional sync, repeated merge, same-site rename and rate isolation")
    }

    private static func checkCleanupRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("data.json")
        let repo = try FileLocalRepository(fileURL: url), credentials = RetryCleanupCredentials()
        let account = AccountConfiguration(displayName: "remove", providerKind: .pipio,
            siteOrigin: URL(string: "https://a.invalid")!, credentialReference: "local-pending-reference")
        try repo.upsertAccount(account)
        func store(_ repository: FileLocalRepository) -> RelayStore {
            RelayStore(repository: repository, credentialStore: credentials, adapters: .init(adapters: []), automaticallyRefresh: false)
        }
        let first = store(repo)
        await first.deleteAccount(id: account.id)
        try check(try first.accounts.isEmpty && first.globalErrorMessage != nil && first.pendingCredentialCleanupCount == 1 &&
                  repo.syncData().deletedAccountIDs[account.id] != nil, "Partial cleanup publishes the persisted deletion and error")
        let backup = try DataTransferService.exportBackup(repo.syncData())
        try check(!String(decoding: backup, as: UTF8.self).contains(account.credentialReference), "Cleanup references stay local")
        let reopened = store(try FileLocalRepository(fileURL: url))
        try check(reopened.pendingCredentialCleanupCount == 1, "Retry survives reopening the repository")
        await reopened.retryCredentialCleanup()
        await reopened.retryCredentialCleanup()
        let removed = await credentials.removed
        try check(try removed == [account.credentialReference] && FileLocalRepository(fileURL: url).pendingCredentialCleanup().isEmpty,
                  "Successful retry acknowledges the local cleanup exactly once")
        print("PASSED: committed deletion, failed cleanup, restart and idempotent local retry")
    }
}
