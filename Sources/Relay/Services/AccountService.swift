import Foundation

public struct AccountDraft: Sendable {
    public let displayName: String
    public let providerKind: ProviderKind
    public let baseURL: String
    public let credential: ProviderCredential
    public let lowBalanceThreshold: Decimal?
    public let monthlyBudget: MoneyValue?
    public let groupName: String?
    public let isPinned: Bool

    public init(
        displayName: String,
        providerKind: ProviderKind,
        baseURL: String,
        credential: ProviderCredential,
        lowBalanceThreshold: Decimal? = nil,
        monthlyBudget: MoneyValue? = nil,
        groupName: String? = nil,
        isPinned: Bool = false
    ) {
        self.displayName = displayName
        self.providerKind = providerKind
        self.baseURL = baseURL
        self.credential = credential
        self.lowBalanceThreshold = lowBalanceThreshold
        self.monthlyBudget = monthlyBudget
        self.groupName = groupName
        self.isPinned = isPinned
    }
}

extension AccountDraft {
    /// Validate all missing fields before URL parsing, provider calls or persistence.
    func validateRequiredFields() throws {
        guard providerKind != .custom else { throw ProviderError.unsupportedProvider }
        func isBlank(_ value: String?) -> Bool {
            value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
        }
        var fields: [String] = []
        if isBlank(displayName) { fields.append("账号显示名称") }
        if isBlank(baseURL) { fields.append("站点地址") }
        if providerKind == .pipio, isBlank(credential.pipioUserID) { fields.append("Pipio 用户 ID") }
        if isBlank(credential.secret) { fields.append(providerKind == .pipio ? "Pipio 系统令牌" : (providerKind == .workbuddy2api ? "网关 API Key" : "DeepSeek API Key")) }
        if !fields.isEmpty { throw AccountServiceError.missingRequiredFields(fields) }
    }
}

@MainActor
public final class AccountService {
    private let repository: any LocalRepository
    private let credentialStore: any CredentialStore
    private let adapters: ProviderAdapterRegistry
    private let rateService: RateService
    private let calendar: Calendar
    private var credentialEdits = Set<UUID>()

    public init(
        repository: any LocalRepository,
        credentialStore: any CredentialStore,
        adapters: ProviderAdapterRegistry,
        rateService: RateService = RateService(),
        calendar: Calendar = .current
    ) {
        self.repository = repository
        self.credentialStore = credentialStore
        self.adapters = adapters
        self.rateService = rateService
        self.calendar = calendar
    }

    public func addAccount(_ draft: AccountDraft) async throws -> AccountConfiguration {
        var account = try makeAccount(from: draft)
        let adapter = try adapters.adapter(for: account.providerKind)

        // Validate against the provider before persisting any local state.
        let settings = try repository.settings()
        let rate = try await adapter.fetchAccountRate(for: account, credential: draft.credential)
            .applying(settings.rateRefreshInterval, calendar: calendar)
        try await adapter.validateAccount(account, credential: draft.credential)
        let snapshot = try await adapter.fetchSnapshot(
            for: account,
            credential: draft.credential,
            rate: rate,
            now: Date(),
            calendar: calendar
        )
        if draft.providerKind != .workbuddy2api, draft.lowBalanceThreshold == nil,
           (snapshot.balance?.currency ?? snapshot.rate.nativeCurrency) == settings.baseCurrency {
            guard MoneyValue.isValidAmount(settings.defaultLowBalanceThreshold) else { throw AccountServiceError.invalidThreshold }
            account.lowBalanceThreshold = settings.defaultLowBalanceThreshold
        }
        let historyCalendar = account.providerKind == .deepseek
            ? DeepSeekUsageService.historyCalendar
            : calendar

        var history: [DailyUsageRecord]
        do {
            history = try await adapter.fetchDailyUsage(for: account, credential: draft.credential, rate: rate,
                endingAt: snapshot.fetchedAt, days: 7, calendar: historyCalendar)
        } catch is CancellationError { throw CancellationError() }
        catch { history = [] }
        try Task.checkCancellation()
        let today = historyCalendar.startOfDay(for: snapshot.fetchedAt)
        history = history.filter { $0.accountID == account.id && historyCalendar.startOfDay(for: $0.day) < today }
        // Normalize duplicate provider days before the one business-data commit.
        history = Array(Dictionary(history.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest }).values)
        if account.providerKind != .workbuddy2api {
            history.append(DailyUsageRecord(accountID: account.id, day: today, spend: snapshot.todaySpend, modelUsages: snapshot.modelUsages, updatedAt: snapshot.fetchedAt))
        }
        try await credentialStore.save(draft.credential, reference: account.credentialReference)
        do {
            try Task.checkCancellation()
            try repository.commitNewAccount(account, snapshot: snapshot, history: history)
        } catch {
            do { try await credentialStore.delete(reference: account.credentialReference) }
            catch { throw AccountServiceError.credentialRollbackFailed }
            throw error
        }
        await rateService.seed(snapshot.rate, for: account)
        return account
    }

    /// Performs the same live provider checks as account creation without writing
    /// the account or credential. The UI uses this for the explicit probe button.
    public func probe(_ draft: AccountDraft) async throws -> ProviderSnapshot {
        let account = try makeAccount(from: draft)
        let adapter = try adapters.adapter(for: account.providerKind)
        let rate = try await adapter.fetchAccountRate(for: account, credential: draft.credential)
        try await adapter.validateAccount(account, credential: draft.credential)
        return try await adapter.fetchSnapshot(
            for: account,
            credential: draft.credential,
            rate: rate,
            now: Date(),
            calendar: calendar
        )
    }

    private func makeAccount(from draft: AccountDraft) throws -> AccountConfiguration {
        try draft.validateRequiredFields()
        if draft.providerKind != .workbuddy2api, let threshold = draft.lowBalanceThreshold,
           !MoneyValue.isValidAmount(threshold) { throw AccountServiceError.invalidThreshold }
        try AccountPreferencesValidation.validate(monthlyBudget: draft.monthlyBudget, groupName: draft.groupName, provider: draft.providerKind)
        let name = draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = draft.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let inputURL = URL(string: address) else {
            throw ProviderError.invalidBaseURL
        }

        let origin: URL
        switch draft.providerKind {
        case .pipio:
            origin = try ProviderURLNormalizer.pipio(from: inputURL).origin
        case .deepseek:
            origin = try ProviderURLNormalizer.secureOrigin(from: inputURL)
        case .workbuddy2api:
            origin = try ProviderURLNormalizer.workbuddyOrigin(from: inputURL)
        case .custom:
            throw ProviderError.unsupportedProvider
        }

        let sortOrder = (try repository.fetchAccounts().map(\.sortOrder).max() ?? -1) + 1
        return AccountConfiguration(
            displayName: name,
            providerKind: draft.providerKind,
            siteOrigin: origin,
            isEnabled: true,
            // A base-currency preference cannot be treated as an FX rate. Keep the
            // product default for other currencies unless an explicit native value is given.
            lowBalanceThreshold: draft.providerKind == .workbuddy2api ? nil : (draft.lowBalanceThreshold ?? RelaySettings.initialLowBalanceThreshold),
            monthlyBudget: draft.monthlyBudget,
            groupName: AccountOrganizationService.normalizedGroup(draft.groupName),
            isPinned: draft.isPinned,
            sortOrder: sortOrder
        )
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
        guard let original = try repository.account(id: accountID) else { throw AccountServiceError.accountChanged }
        var account = original
        if account.providerKind != .workbuddy2api, let lowBalanceThreshold,
           !MoneyValue.isValidAmount(lowBalanceThreshold) { throw AccountServiceError.invalidThreshold }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw AccountServiceError.missingRequiredFields(["账号显示名称"]) }
        if case let .set(monthlyBudget, groupName, isPinned) = preferences {
            try AccountPreferencesValidation.validate(monthlyBudget: monthlyBudget, groupName: groupName, provider: account.providerKind)
            account.monthlyBudget = monthlyBudget
            account.groupName = AccountOrganizationService.normalizedGroup(groupName)
            account.isPinned = isPinned
        }

        if case let .set(value) = manualUSDToCNY {
            if let value, !USDToCNYRate.isValid(value) {
                throw AccountServiceError.invalidExchangeRate
            }
            account.manualUSDToCNY = value
        }

        let tokenUpdateApplies = account.providerKind == .deepseek && {
            if case .set = deepSeekUserTokenUpdate { return true }
            return false
        }()
        let credentialNeedsRead = replacementCredential != nil || tokenUpdateApplies || replacementBaseURL != nil
        if credentialNeedsRead, !credentialEdits.insert(accountID).inserted { throw AccountServiceError.accountChanged }
        defer { if credentialNeedsRead { credentialEdits.remove(accountID) } }
        let previousCredential: ProviderCredential?
        if credentialNeedsRead {
            do {
                previousCredential = try await credentialStore.read(reference: account.credentialReference)
            } catch CredentialStoreError.notFound {
                previousCredential = nil
            }
        } else {
            previousCredential = nil
        }

        if let replacementBaseURL {
            guard account.providerKind == .workbuddy2api,
                  let url = URL(string: replacementBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw ProviderError.invalidBaseURL
            }
            account.siteOrigin = try ProviderURLNormalizer.workbuddyOrigin(from: url)
        }

        var effectiveCredential = previousCredential
        if let replacementCredential {
            let preservedDeepSeekToken: String?
            if account.providerKind == .deepseek, previousCredential != nil {
                preservedDeepSeekToken = previousCredential?.deepSeekUserToken
            } else {
                preservedDeepSeekToken = replacementCredential.deepSeekUserToken
            }
            effectiveCredential = ProviderCredential(
                secret: replacementCredential.secret,
                pipioUserID: replacementCredential.pipioUserID,
                deepSeekUserToken: preservedDeepSeekToken
            )
        }
        if account.providerKind == .deepseek,
           case let .set(value) = deepSeekUserTokenUpdate,
           let existing = effectiveCredential {
            let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines)
            effectiveCredential = ProviderCredential(
                secret: existing.secret,
                pipioUserID: existing.pipioUserID,
                deepSeekUserToken: normalized.flatMap { $0.isEmpty ? nil : $0 }
            )
        }

        let credentialChanged = effectiveCredential != nil && effectiveCredential != previousCredential
        var rateToSeed: AccountRate?
        if credentialNeedsRead {
            guard try repository.account(id: accountID) == original else { throw AccountServiceError.accountChanged }
            guard let credential = effectiveCredential else { throw CredentialStoreError.notFound }
            let adapter = try adapters.adapter(for: account.providerKind)
            let interval = try repository.settings().rateRefreshInterval
            let rate = try await adapter.fetchAccountRate(for: account, credential: credential)
                .applying(interval, calendar: calendar)
            guard try repository.account(id: accountID) == original else { throw AccountServiceError.accountChanged }
            try await adapter.validateAccount(account, credential: credential)
            try Task.checkCancellation()
            guard try repository.account(id: accountID) == original else { throw AccountServiceError.accountChanged }
            if credentialChanged {
                try await credentialStore.save(credential, reference: account.credentialReference)
            }
            if rate.accountID == account.id { rateToSeed = rate }
        }

        account.displayName = name
        account.lowBalanceThreshold = account.providerKind == .workbuddy2api ? nil : lowBalanceThreshold
        account.updatedAt = nextUpdateDate(after: account.updatedAt)
        do {
            try Task.checkCancellation()
            try repository.commitEdit(account, expected: original)
        } catch {
            if credentialChanged, let written = effectiveCredential {
                do {
                    let ref = original.credentialReference
                    // Never restore a deleted account's credentials or undo another writer.
                    if try await credentialStore.read(reference: ref) == written {
                        let live = try repository.account(id: accountID)
                        if live?.credentialReference == ref, let previousCredential {
                            try await credentialStore.save(previousCredential, reference: ref)
                        } else {
                            try await credentialStore.delete(reference: ref)
                        }
                    }
                } catch CredentialStoreError.notFound {
                    // Concurrent deletion already completed cleanup.
                } catch { throw AccountServiceError.credentialRollbackFailed }
            }
            throw error
        }
        if let rateToSeed { await rateService.seed(rateToSeed, for: account) }
    }

    public func performSubAccountAction(parentID: UUID, externalID: String, action: ProviderSubAccountAction) async throws {
        guard let account = try repository.account(id: parentID), account.providerKind == .workbuddy2api else {
            throw ProviderError.subAccountNotFound
        }
        let credential = try await credentialStore.read(reference: account.credentialReference)
        let adapter = try adapters.adapter(for: .workbuddy2api)
        try await adapter.performSubAccountAction(action, for: account, credential: credential, externalID: externalID)
    }

    // The existing sync format keeps whole seconds. Advance local edits at
    // least one serialized tick so a rapid second edit cannot lose to its own
    // older copy during the next exchange.
    private func nextUpdateDate(after previous: Date) -> Date {
        Date(timeIntervalSince1970: max(floor(Date().timeIntervalSince1970), floor(previous.timeIntervalSince1970) + 1))
    }

    public func setEnabled(accountID: UUID, enabled: Bool) throws {
        guard var account = try repository.account(id: accountID) else { return }
        account.isEnabled = enabled
        account.updatedAt = nextUpdateDate(after: account.updatedAt)
        try repository.upsertAccount(account)
    }

    public func setHidden(accountID: UUID, hidden: Bool) throws {
        guard var account = try repository.account(id: accountID) else { return }
        account.isHidden = hidden
        account.updatedAt = nextUpdateDate(after: account.updatedAt)
        try repository.upsertAccount(account)
    }

    public func deleteAccount(id: UUID) async throws {
        guard let account = try repository.account(id: id) else { return }
        // Deleting the persisted account first makes the operation complete even
        // when an old/missing credential entry is already absent.
        try repository.deleteAccount(id: id)
        await rateService.remove(accountID: id)
        do { try await cleanUp(reference: account.credentialReference) }
        catch { throw AccountServiceError.cleanupPending }
    }

    func retryCredentialCleanup() async throws {
        let pending = try repository.pendingCredentialCleanup()
        var failed = false
        for reference in pending {
            do { try await cleanUp(reference: reference) }
            catch { failed = true }
        }
        if failed { throw AccountServiceError.cleanupPending }
    }

    private func cleanUp(reference: String) async throws {
        // A restored account may have reclaimed a reference while cleanup was pending.
        if try !repository.fetchAccounts().contains(where: { $0.credentialReference == reference }) {
            do { try await credentialStore.delete(reference: reference) }
            catch CredentialStoreError.notFound { /* already absent */ }
        }
        try repository.completeCredentialCleanup(reference: reference)
    }
}

public enum AccountServiceError: LocalizedError {
    case missingRequiredFields([String])
    case credentialRollbackFailed
    case invalidExchangeRate
    case accountChanged
    case invalidThreshold
    case cleanupPending

    public var errorDescription: String? {
        switch self {
        case .missingRequiredFields(let fields):
            return "请填写：" + fields.joined(separator: "、") + "。"
        case .credentialRollbackFailed:
            return "账户保存失败，且无法恢复本机凭据。请检查本地存储后重新录入凭据。"
        case .accountChanged:
            return "账户已被删除或修改，请重新打开后再编辑。"
        case .invalidThreshold:
            return "低余额阈值须为 0 至 1,000,000,000,000 之间的有效数字。"
        case .cleanupPending:
            return "账户已删除，本机凭据清理未完成。请在设置的「账户」页重试。"
        case .invalidExchangeRate:
            return "美元/人民币汇率必须是大于 0 的有效数字（例如 7.30）；留空使用站点汇率。"
        }
    }
}
