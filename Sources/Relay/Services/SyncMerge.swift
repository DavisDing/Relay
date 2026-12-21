import Foundation

/// Deterministic record-level merge, shared by the file and in-memory stores.
/// Ties have a canonical winner; deletion wins a tie with an account edit.
enum SyncMerge {
    static func merge(_ local: RelaySyncData, _ remote: RelaySyncData) throws -> RelaySyncData {
        guard local.schemaVersion == RelaySyncData.currentSchemaVersion,
              remote.schemaVersion == RelaySyncData.currentSchemaVersion,
              local.settings.schemaVersion == RelaySettings.currentSchemaVersion,
              remote.settings.schemaVersion == RelaySettings.currentSchemaVersion else {
            throw LocalRepositoryError.unsupportedVersion
        }
        guard local.hasValidPanelUsage, remote.hasValidPanelUsage,
              local.hasValidThresholds, remote.hasValidThresholds,
              RelaySettings.refreshIntervalRange.contains(local.settings.refreshIntervalSeconds),
              RelaySettings.refreshIntervalRange.contains(remote.settings.refreshIntervalSeconds) else {
            throw LocalRepositoryError.corruptData
        }
        let tombstones = local.deletedAccountIDs.merging(remote.deletedAccountIDs, uniquingKeysWith: max)
        // A device-private reference must not influence the canonical winner of a tie.
        let portable = (local.accounts + remote.accounts).map { account in
            var copy = account
            copy.credentialReference = account.id.uuidString
            return copy
        }
        let accounts = try records(portable, id: { $0.id.uuidString }, date: { $0.updatedAt })
            .filter { second(tombstones[$0.id] ?? .distantPast) < second($0.updatedAt) }
        // Records have no origin of their own. Check each source against the
        // winning configuration *before* comparing record timestamps.
        let winners = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
        func matchingIDs(_ source: RelaySyncData) throws -> Set<UUID> {
            guard Set(source.accounts.map(\.id)).count == source.accounts.count else {
                throw LocalRepositoryError.corruptData
            }
            return Set(source.accounts.compactMap { candidate in
                guard winners[candidate.id]?.destination == candidate.destination else { return nil }
                return candidate.id
            })
        }
        let left = try matchingIDs(local), right = try matchingIDs(remote)
        let snapshots = try records(local.snapshots.filter { left.contains($0.accountID) } +
            remote.snapshots.filter { right.contains($0.accountID) }, id: { $0.accountID.uuidString }, date: { $0.fetchedAt })
        let usage = try records(local.dailyUsage.filter { left.contains($0.accountID) } +
            remote.dailyUsage.filter { right.contains($0.accountID) }, id: { $0.id }, date: { $0.updatedAt })

        var localPreferences = local.settings
        var remotePreferences = remote.settings
        // Directory authorization and sync opt-in belong to this device only.
        localPreferences.iCloudFileSyncEnabled = false
        remotePreferences.iCloudFileSyncEnabled = false
        let localDate = local.settingsUpdatedAt ?? .distantPast
        let remoteDate = remote.settingsUpdatedAt ?? .distantPast
        var preferences = try winner(localPreferences, remotePreferences, leftDate: localDate, rightDate: remoteDate)
        preferences.iCloudFileSyncEnabled = local.settings.iCloudFileSyncEnabled
        return RelaySyncData(
            exportedAt: max(local.exportedAt, remote.exportedAt),
            accounts: accounts, snapshots: snapshots, dailyUsage: usage,
            settings: preferences,
            settingsUpdatedAt: max(localDate, remoteDate),
            deletedAccountIDs: tombstones
        )
    }

    private static func records<T: Encodable & Equatable>(_ values: [T], id: (T) -> String, date: (T) -> Date) throws -> [T] {
        var result: [String: T] = [:]
        for value in values {
            let key = id(value)
            if let existing = result[key] {
                result[key] = try winner(existing, value, leftDate: date(existing), rightDate: date(value))
            } else {
                result[key] = value
            }
        }
        return result.keys.sorted().compactMap { result[$0] }
    }

    // Persisted JSON uses second-precision ISO8601. Compare at that same
    // precision so a serialized tombstone cannot lose to an in-memory edit
    // from the same second. Deletion wins that tie, on every device.
    private static func second(_ date: Date) -> Double {
        floor(date.timeIntervalSince1970)
    }

    private static func winner<T: Encodable & Equatable>(_ left: T, _ right: T, leftDate: Date, rightDate: Date) throws -> T {
        if left == right { return left }
        if second(leftDate) != second(rightDate) { return second(leftDate) > second(rightDate) ? left : right }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let leftData = try encoder.encode(left)
        let rightData = try encoder.encode(right)
        return leftData.lexicographicallyPrecedes(rightData) ? right : left
    }
}
