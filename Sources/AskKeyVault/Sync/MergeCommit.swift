import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

extension Vault {
    /// Merges this Mac's credentials with the library's, as `plan` says, and makes this Mac a member (credential-sync spec →
    /// Joining and the merge plan, *committing*). `inventory` is a new scan's, and `session` what `authorizeSyncMerge`
    /// returned. Use Allow from other Macs is written before the transaction that relies on it, as for every new binding, and
    /// only for a binding that may merge: it is one value for the whole Mac, which may be another library's by now. The rest
    /// is one transaction under the exclusive management change, so a failure anywhere leaves everything as it was.
    ///
    /// It signs nothing: what this Mac publishes waits as intents. It records no event, because the person has just read
    /// what changes. The staged records stay, and the first pass ignores those that this applied.
    package func commitSyncMerge(_ plan: SyncMergePlan, with inventory: SyncMergeInventory, allowRemote: Bool,
                                 session: UInt64, under permit: SyncPermit) throws {
        let key = try requireKey()
        func requireSession() throws {
            guard managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
        }
        try requireSession()
        guard plan.binding == inventory.binding, permit.libraryID == inventory.libraryID else { throw SyncMergeError.refused }
        try store.readSyncTables { try $0.requireMergeable(inventory) }
        guard inventory.digest == plan.digests.remote else { throw SyncMergeError.changed }
        try saveSyncAllowRemote(allowRemote, libraryID: inventory.libraryID)

        var environment = SyncApplyEnvironment(eligibility: inventory.eligibility, allowRemote: allowRemote, frozen: false,
                                               now: currentDate, ownDevice: inventory.ownDevice)
        environment.recordsEvents = false
        let isWithoutCredentials = try withSyncBackgroundChange(gate: .management) { [environment] store in
            let merge = try permit.checked {
                try requireSession()
                return try store.writeSyncTables { tables in
                    try tables.requireMergeable(inventory)
                    var merge = SyncMergeTransaction(store: store, tables: tables, key: key, plan: plan, inventory: inventory,
                                                     environment: environment) { [self] in
                        prepareSyncArrival($0, verdict: $1, key: key)
                    }
                    try merge.run()
                    return merge
                }
            }
            return (merge.changed.isEmpty, merge.changed.sorted())
        }
        // The list of groups, or who may see one, has changed at most.
        if isWithoutCredentials { notifySnapshotRelevantChange() }
    }
}

/// The transaction of a merge. Nothing here calls the Vault but `prepare`, which reads no database.
private struct SyncMergeTransaction {
    /// The settings that a link publishes. Its content stays in the database until then.
    private struct Publication {
        let link: SyncMergePlan.Link
        let permission: CredentialPermission
        let limits: SyncRowLimits
    }

    let store: VaultStore
    let tables: SyncTables
    let key: SymmetricKey
    let plan: SyncMergePlan
    let environment: SyncApplyEnvironment
    let prepare: (SyncInboundItem, SyncEligibility.Verdict) -> SyncPreparedArrival?
    private let inventory: SyncMergeInventory
    private let records: [SyncID: SyncMergeRecord]
    /// The credentials whose row changed or went.
    private(set) var changed: Set<String> = []
    private var publications: [Publication] = []
    /// The spelling that this Mac uses for a group, by normalized name.
    private var spellings: [String: String] = [:]

    init(store: VaultStore, tables: SyncTables, key: SymmetricKey, plan: SyncMergePlan, inventory: SyncMergeInventory,
         environment: SyncApplyEnvironment, prepare: @escaping (SyncInboundItem, SyncEligibility.Verdict) -> SyncPreparedArrival?) {
        self.store = store
        self.tables = tables
        self.key = key
        self.plan = plan
        self.inventory = inventory
        self.environment = environment
        self.prepare = prepare
        records = Dictionary(inventory.records.map { ($0.itemID, $0) }) { first, _ in first }
    }

    private var db: Database { tables.db }

    mutating func run() throws {
        guard try tables.mergeLocalState(vaultKey: key).digest == plan.digests.local else { throw SyncMergeError.changed }
        try store.storeSyncBinding(db, libraryID: inventory.libraryID, now: environment.now)
        try giveUp()
        try prepareAdditions()
        // Before the library's groups enter the list, which says what was here.
        for group in try CredentialGroupsConfig.read(db, vaultKey: key).sorted()
        where !plan.libraryGroups.contains(CredentialName.normalized(group)) {
            try store.captureSyncGroupCreation(db, name: group)
        }
        try freeNames()
        for link in plan.links { try autoreleasepool { try self.link(link) } }
        let linked = Set(plan.links.map(\.item))
        for arrival in plan.arrivals where !linked.contains(arrival.item) { try autoreleasepool { try apply(arrival) } }
        // Only now: a branch that this Mac wrote in an earlier membership would count as covered by what it has yet to
        // publish, and its conflict would never open.
        for publication in publications { try autoreleasepool { try publish(publication) } }
        for addition in plan.additions {
            let change = try store.bindSyncPermission(db, credentialID: addition.credentialID, itemID: .random(), binding: .local,
                                                      allowRemote: environment.allowRemote)
            if change.changed { changed.insert(addition.credentialID) }
        }
        for key in [SyncStateKey.pendingPlan, .enrollment] { try tables.deleteState(key) }
    }

    // MARK: This Mac's credentials

    private func row(_ id: String) throws -> CredentialRecord { try store.storedPermission(db, credentialID: id).record }

    /// The library's identical ones arrive in their place, as on a Mac that has none.
    private mutating func giveUp() throws {
        for id in plan.givenUp {
            try row(id).delete(db)
            changed.insert(id)
        }
        try tables.deleteRecycleClocks(credentialIDs: plan.givenUp)
    }

    /// New names and moves to the Recycle Bin come before anything is bound, since a create publishes the row as it is then.
    private mutating func prepareAdditions() throws {
        for addition in plan.additions where addition.name != nil || addition.isRecycled {
            var row = try row(addition.credentialID)
            if let name = addition.name {
                row.nameIndex = nameIndex(name)
                row.encryptedDisplayName = try VaultCrypto.encrypt(name, using: key)
            }
            if addition.isRecycled { row.deletedAt = sharedDateFormatter.string(from: environment.now) }
            try store.credentialForPersistence(row).update(db)
            changed.insert(addition.credentialID)
        }
    }

    private func nameIndex(_ name: String) -> Data {
        CredentialIndex.hash(normalizedName: CredentialName.normalized(name), vaultKey: key)
    }

    // MARK: Links

    /// A link may take the name that another one gives up, so every one that changes its name gives it up first.
    private func freeNames() throws {
        for link in plan.links {
            var row = try row(link.credentialID)
            guard row.nameIndex != nameIndex(link.name) else { continue }
            row.nameIndex = VaultStore.temporaryNameIndex(row.id)
            try store.credentialForPersistence(row).update(db)
        }
    }

    /// The credential here becomes the library's: its content, group and recycle state under this Mac's ID, with the stricter
    /// permission and the earlier expiry of the two.
    private mutating func link(_ link: SyncMergePlan.Link) throws {
        let arrival = try arrival(link.item), current = try row(link.credentialID)
        guard case .credential(let content) = arrival.content, var row = arrival.record else {
            throw SyncMergeError.unexpected(.setAside)
        }
        let state = SyncPermissionTable.initial(.link(remote: content.permission), own: link.permission,
                                                allowRemote: environment.allowRemote)
        var record = SyncItemRecord(itemID: link.item, kind: .credential, credentialID: link.credentialID,
                                    payload: SyncRecordPayload(permission: state))
        try record.apply(arrival.item)
        try tables.save(record)

        let library = SyncRowLimits(deletedAt: row.deletedAt, expiresAt: row.expiresAt)
        let expiresAt = try library.folding(.init(expiresAt: current.expiresAt)).expiresAt
        (row.id, row.permission, row.expiresAt) = (link.credentialID, state.effective.rawValue, expiresAt)
        if let group = content.groupName { row.encryptedGroupName = try VaultCrypto.encrypt(spelling(of: group), using: key) }
        if row.deletedAt != nil { try tables.startRecycleClock(credentialID: row.id, at: environment.now) }
        try store.credentialForPersistence(row).update(db)
        changed.insert(row.id)

        guard state.synced != content.permission || expiresAt != library.expiresAt else { return }
        publications.append(.init(link: link, permission: state.synced,
                                  limits: .init(deletedAt: library.deletedAt, expiresAt: expiresAt)))
    }

    /// Queues the update over the library's version. A cleanup that applied since has set the row to that version's limits,
    /// so the row takes them once more: what is published, with every decision that is still open.
    private func publish(_ publication: Publication) throws {
        guard let record = try tables.itemRecord(publication.link.item), let version = try record.payload.applied?.version(),
              case .credential(var content) = try SyncItemContent(version) else { throw SyncMergeError.unexpected(.setAside) }
        // A revision says that the person changed content.
        var revision: Data?
        if publication.limits.expiresAt != SyncItemContent.credential(content).limits(now: environment.now).expiresAt {
            content.expiresAt = publication.limits.expiresAt.flatMap(sharedDateFormatter.date(from:))
            revision = try SyncObjectCoding.encode(content)
        }
        let change = SyncIntentChange.update(revision: revision, permission: publication.permission,
                                             recycledAt: publication.limits.deletedAt)
        try tables.record(SyncIntentReducer.reduce(nil, change, item: tables.intentItem(record)), for: record)
        _ = try store.recomputeSyncLimits(tables, credentialID: publication.link.credentialID, original: record, now: environment.now)
    }

    /// As `existingGroupSpelling`, which reads every row, once for each group.
    private mutating func spelling(of group: String) throws -> String {
        let normalized = CredentialName.normalized(group)
        if let known = spellings[normalized] { return known }
        let stored = try CredentialGroupsConfig.read(db, vaultKey: key).sorted()
        let spelling = try stored.first { CredentialName.normalized($0) == normalized }
            ?? store.assignedSyncGroupSpelling(db, group, excluding: nil) ?? group
        spellings[normalized] = spelling
        return spelling
    }

    // MARK: The library's records

    private func arrival(_ item: SyncID) throws -> SyncPreparedArrival {
        guard let record = records[item] else { throw SyncMergeError.changed }
        guard let arrival = try prepare(inventory.item(record, tables), record.verdict) else {
            throw SyncMergeError.unexpected(.setAside)
        }
        return arrival
    }

    private mutating func apply(_ expected: SyncMergePlan.Arrival) throws {
        let step = try store.applySyncArrival(db, arrival(expected.item), environment: environment)
        guard let outcome = step.outcomes.first, expected.outcomes.contains(outcome) else {
            throw SyncMergeError.unexpected(step.outcomes.first ?? .failed)
        }
        changed.formUnion(step.changed)
    }
}
