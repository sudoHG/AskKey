import AskKeyDevices
import Foundation
import GRDB

/// Why this Mac holds content back in both directions (credential-sync spec → Freeze and branch choice). When several
/// stand, the first in this order is kept.
package enum SyncFreezeReason: String, Codable, Sendable {
    /// The chain has a fork that nobody has decided on this Mac. Only a choice ends it.
    case fork
    /// The last head of a member has another statement at a position this Mac has.
    case differs
    /// The last head of a member is at a position that a complete fetch did not reach: this Mac may have been removed,
    /// or changes are being held back.
    case ahead
    /// The same, for a head that this Mac cannot open because its record names an epoch beyond this Mac's.
    case unopened
}

/// This Mac as its own Found names it.
package struct SyncFounderPayload: Codable, Equatable, Sendable {
    private let card: Data
    private let headID: Data
    private let displayName: String

    init(_ member: SyncStatement.Member) {
        (card, headID, displayName) = (member.card.bytes, member.headID.rawValue, member.displayName)
    }

    func member() throws -> SyncStatement.Member {
        guard let headID = SyncID(rawValue: headID) else { throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue) }
        return .init(card: try DeviceCard(bytes: card), headID: headID, displayName: displayName)
    }
}

/// The `binding` row of `sync_state` (credential-sync spec → Local storage): the library this Mac
/// syncs with, or synced with last. Every field after `libraryID` is optional, so a payload that an
/// earlier task stored still reads.
package struct SyncBindingPayload: Codable, Equatable, Sendable {
    package enum State: String, Codable, Sendable {
        /// Founding, or waiting to merge: the chain is followed, and no credential is bound yet.
        case joining
        case member
        /// Ended by this Mac's own Leave, by a Remove, or by an identity reset.
        case left, removed, reset
        /// Ended while it was joining: the deadline has passed without an Add, or the other Mac has cancelled.
        case notAdded
    }

    package let libraryID: Data
    /// Nil in the first payload, which only a member stored.
    package internal(set) var state: State?
    /// Random for each binding, so that work begun under one never counts for the next, even when
    /// the Mac joins the same library again.
    package internal(set) var id: Data?
    package internal(set) var userRecordName: String?
    /// While this Mac founds the library: only a consent to exactly this member lets the founding go on.
    package internal(set) var founder: SyncFounderPayload?
    /// This Mac founded the library, and still offers its person a recovery key for it (`Vault.endSyncRecoveryKeyOffer`).
    package internal(set) var offersRecoveryKey: Bool?
    /// This Mac's own admission, once its Found or Add is on the chain.
    package internal(set) var admission: Data?
    /// The statement this Mac followed last.
    package internal(set) var following: Data?
    /// The chain's tip when the departures on it were last applied to what this Mac holds. While it is another
    /// statement than `following`, a departure may still have to be, also after a crash between the two commits.
    package internal(set) var departuresSettled: Data?
    /// Nil while content flows. `Vault.setSyncFreeze` alone changes it, together with the bound rows.
    package internal(set) var freeze: SyncFreezeReason?
    /// The bound rows carry the `freeze` reason, so a row bound from now on takes it too. False while Use Allow from
    /// other Macs reads off.
    package internal(set) var freezeCapsRows: Bool?
    /// The statements the person chose at forks, each the child that this Mac's path continues on.
    package internal(set) var chosen: [Data]?
    /// The statements whose notice the person dismissed (`MemberNotices.swift`).
    package internal(set) var dismissed: [Data]?
    /// The Adds of this Mac for which a **Cancel** came too late, so that it says them like another member's.
    package internal(set) var lateCancels: [Data]?
    /// The person dismissed that this binding has ended.
    package internal(set) var isEndDismissed: Bool?
    /// The Mac that this one waited for, from a join that ended as `notAdded` until the person dismisses that.
    package internal(set) var declinedBy: String?
    /// This Mac's database is an older copy: CloudKit had a head of this Mac's that nothing here knew of. The position of
    /// the chain's tip at that time, until the person dismisses it.
    package internal(set) var restoredAt: UInt32?
    /// The library was founded by a restore, which left nothing out: the old one, until the person deletes or keeps it.
    package internal(set) var restored: SyncRestoredLibrary?

    package init(libraryID: SyncID) {
        self.libraryID = libraryID.rawValue
    }

    package init(encoded: Data) throws {
        self = try PropertyListDecoder().decode(Self.self, from: encoded)
    }

    package func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }

    package var isMember: Bool { state == nil || state == .member }
    package var hasEnded: Bool { !isMember && state != .joining }

    /// No pass judges the freeze of a binding that has ended, so nothing may act on it any more, as a change of Use Allow
    /// from other Macs would. The bound rows keep their `freeze` reason until the person chooses a permission.
    mutating func end(as state: State) {
        (self.state, freeze, freezeCapsRows, restored) = (state, nil, nil, nil)
    }
}

package enum SyncChoiceCopy {
    /// Canonical (English) reason for the system authentication behind a choice at a fork.
    package static let reason = "choose the Mac list"
}

extension Vault {
    /// The consent behind a choice at a fork (credential-sync spec → Freeze and branch choice): the management session
    /// and fresh system authentication. Returns the session, which must still be open when the choice is stored.
    package func authorizeSyncChoice(using authenticator: ManagementAuthenticator) throws -> UInt64 {
        try authorizeSyncSession(using: authenticator, reason: SyncChoiceCopy.reason)
    }

    /// Keeps the management session `id` open while a flow that the person began in it still runs. False once that one has
    /// ended, and nothing opens it again.
    package func renewManagementSession(_ id: UInt64) -> Bool {
        managementSessionID == id && (try? requireManagementSession()) != nil
    }

    func authorizeSyncSession(using authenticator: ManagementAuthenticator, reason: String) throws -> UInt64 {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: reason)
        _ = try requireKey()
        guard let session = managementSessionID else { throw VaultError.managementAuthenticationRequired }
        return session
    }
}

extension VaultStore {
    /// Makes this Mac a member in the caller's transaction, the one that binds the library's
    /// credentials, so every local change from that commit on records its intent. A binding to this
    /// library that stands is kept, and one that was joining becomes a member's. One to another
    /// library, one that has ended, or one this reader cannot read is refused. A Mac that was no
    /// member until now starts without what an earlier membership left.
    func storeSyncBinding(_ db: Database, libraryID: SyncID, now: Date) throws {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        var binding = SyncBindingPayload(libraryID: libraryID)
        if let stored = try tables.state(.binding) {
            guard let current = try? SyncBindingPayload(encoded: stored), current.libraryID == libraryID.rawValue,
                  !current.hasEnded else { throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue) }
            if current.isMember { return }
            binding = current
            binding.state = .member
            if binding.founder != nil { (binding.founder, binding.offersRecoveryKey) = (nil, true) }
        }
        // Before the binding: a name may come from a change that was never sent, and a member of this library reads none that
        // was made for another one.
        try tables.keepShownExposures()
        try tables.setState(.binding, binding.encoded())
        try tables.clearEarlierMembership(now: now)
    }
}

extension SyncTables {
    /// What an earlier membership left ends with the transaction that makes this Mac a member (credential-sync spec →
    /// Local storage → Becoming a member): under the new admission an old version would count as confirmed, an old item
    /// would keep its credential from being published, and an old intent would publish old content. The rows go by their
    /// columns alone, so one that does not open stops nothing. A recycled credential that had a record, which may hold the
    /// conflict that kept it from the purge, gets its 30 days again first. Credentials to Change has kept what it shows
    /// (`keepShownExposures`).
    fileprivate func clearEarlierMembership(now: Date) throws {
        let recycled = try String.fetchAll(db, sql: """
            SELECT "id" FROM "credentials" WHERE "deleted_at" IS NOT NULL
                AND "id" IN (SELECT "credential_id" FROM "sync_records")
            """)
        for id in recycled { try startRecycleClock(credentialID: id, at: now) }
        for table in [SyncTable.records, .held, .setAside] { try delete(table) }
        try deleteItemSends()
    }

    /// The decisions that end once this Mac becomes a member of `library`: the undecided conflicts, holds and collisions of
    /// another library, or every one for a library that is founded and has no ID yet. A change of this Mac's that a Keep put
    /// on a branch counts whatever the library, until it is confirmed: no library has it. Rows that do not open are passed
    /// over.
    func decisionsEnding(joining library: SyncID?) throws -> Int {
        var count = 0
        func add(_ version: SyncItemVersion) { if library == nil || version.libraryID != library { count += 1 } }
        for item in try recordedItems() {
            try autoreleasepool {
                guard let record = try ifReadable({ try itemRecord(item) }) ?? nil else { return }
                let payload = record.payload
                if record.kind == .credential {
                    for conflict in payload.conflicts ?? [] { add(try conflict.version()) }
                } else if record.kind == .branch, payload.closed != true, payload.withdrawn != true, payload.createdHere != true {
                    if let applied = try payload.applied?.version() {
                        add(applied)
                    } else if try ifReadable({ try builtVersion(item) != nil || heldPlan(branchID: item) != nil }) == true {
                        count += 1
                    }
                }
            }
        }
        for row in try heldRows() where !row.arrival.decided && row.reason != .newerFormat {
            let version = try row.version
            // A group is decided without the person, and nothing decides a newer format, whatever it is held for.
            if version.kind != .group, version.meaning != .newerContent { add(version) }
        }
        return count
    }

    /// Whether this Mac is a member of a library: only then does a local change record an intent. A
    /// binding this reader cannot read counts, so that no change goes unrecorded.
    func isBound() throws -> Bool {
        guard let stored = try state(.binding) else { return false }
        return (try? SyncBindingPayload(encoded: stored))?.isMember ?? true
    }

    /// The library this Mac is a member of; nil when there is none, or when the payload is not one
    /// this reader knows, which leaves Use Allow from other Macs reading off.
    package func boundLibraryID() throws -> SyncID? {
        guard let binding = try binding(), binding.isMember else { return nil }
        return SyncID(rawValue: binding.libraryID)
    }

    func binding() throws -> SyncBindingPayload? {
        try state(.binding).flatMap { try? SyncBindingPayload(encoded: $0) }
    }

    /// Whether a credential bound to an item now takes the `freeze` reason. The stored state says so, because there may be
    /// no other bound row to ask.
    func freezesNewRows() throws -> Bool {
        guard let binding = try binding(), binding.isMember else { return false }
        return binding.freeze != nil && binding.freezeCapsRows == true
    }

    /// The freeze as the bound rows have it from this transaction on. Without a binding there is nothing to keep it in.
    func saveFreeze(_ reason: SyncFreezeReason?, capsRows: Bool) throws {
        guard var binding = try binding() else { return }
        (binding.freeze, binding.freezeCapsRows) = (reason, reason == nil ? nil : capsRows)
        try setState(.binding, binding.encoded())
    }

    /// The binding `id` names, or `bindingEnded` once it has ended or another one replaced it.
    func liveBinding(_ id: Data) throws -> SyncBindingPayload {
        guard let binding = try binding(), binding.id == id, !binding.hasEnded else { throw SyncStorageError.bindingEnded }
        return binding
    }

    /// What `Vault.beginSyncBinding` writes, for a transaction that does more: the commit of a restore.
    func beginBinding(_ libraryID: SyncID, userRecordName: String, founder: SyncStatement.Member?,
                      restored: SyncRestoredLibrary? = nil, replacing gone: Data? = nil) throws -> SyncBindingPayload {
        if try isInLibrary() {
            guard let gone, let binding = try binding(), binding.isMember, binding.id == gone else {
                throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
            }
        }
        try deleteLibraryState()
        try deleteState(.enrollment)
        var binding = SyncBindingPayload(libraryID: libraryID)
        (binding.state, binding.id, binding.userRecordName) = (.joining, SyncID.random().rawValue, userRecordName)
        (binding.founder, binding.restored) = (founder.map(SyncFounderPayload.init), restored)
        try setState(.binding, binding.encoded())
        return binding
    }

    /// Ends the binding, if there is one, as an identity reset does. One this reader cannot read goes.
    func endBinding(_ state: SyncBindingPayload.State) throws {
        try deleteState(.removals)
        guard var binding = try binding() else { return try deleteState(.binding) }
        guard !binding.hasEnded else { return }
        binding.end(as: state)
        try setState(.binding, binding.encoded())
    }

    /// What the chain, the transport, the inbound queue and the recovery key hold for one binding, and the merge planned under it.
    fileprivate func deleteLibraryState() throws {
        for table in [SyncTable.chain, .envelopes, .heads, .inbound] { try delete(table) }
        for key in [SyncStateKey.transport, .failing, .lastSync, .repairs, .unrecorded, .pendingPlan, .recoveryEnvelope,
                    .goneRecoveryEnvelopes, .pendingRecoveryKey, .removals] { try deleteState(key) }
        try deleteAppend()
    }

    /// Ends a `binding` under which this Mac never was a member, with its enrollment and everything it read of the library,
    /// the keys above all. What an earlier membership left stays, except the records set aside, which do not say whose they
    /// are and count for nothing outside a library. Without a `state` the binding goes too, and this Mac is in no library.
    func endJoin(_ binding: SyncBindingPayload, as state: SyncBindingPayload.State?) throws {
        try deleteLibraryState()
        try delete(.setAside)
        try deleteState(.enrollment)
        guard let state else { return try deleteState(.binding) }
        var binding = binding
        binding.end(as: state)
        try setState(.binding, binding.encoded())
    }
}

extension Vault {
    package func syncBinding() throws -> SyncBindingPayload? {
        try store.readSyncTables { try $0.binding() }
    }

    /// The same for whoever decides whether sync may run: nil means that no row says anything about a library. A payload
    /// that this reader does not know is refused, as a row that does not open is.
    package func requireReadableSyncBinding() throws -> SyncBindingPayload? {
        try store.readSyncTables { tables in
            guard let stored = try tables.state(.binding) else { return nil }
            guard let binding = try? SyncBindingPayload(encoded: stored) else {
                throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
            }
            return binding
        }
    }

    /// Whether the binding `id` names still stands: a permit's `verifyStorage`.
    package func isSyncBindingLive(_ id: Data) throws -> Bool {
        try store.readSyncTables { (try? $0.liveBinding(id)) != nil }
    }

    /// How many undecided conflicts, holds and collisions end once this Mac founds a library, or joins `library`: some hold
    /// content that exists nowhere else, so the person may decide them first. Those of the library that it joins again are
    /// still there, except a change of this Mac's own that is not confirmed.
    package func syncDecisionsEnding(joining library: SyncID? = nil) throws -> Int {
        try store.readSyncTables { try $0.decisionsEnding(joining: library) }
    }

    /// Ends sync on this Mac alone, where it cannot go on (credential-sync spec → Removal, leaving, erase and reset): the
    /// binding ends as after a Leave, but no statement says so. Nothing is read of a row that does not open: it goes. The
    /// credentials keep what a freeze lowered them to, until the person chooses a permission. A Mac that was being added goes
    /// with it.
    ///
    /// A counter mark that does not open goes too, or this Mac could send nothing in a later library either. That is last:
    /// until the binding has ended, only the refused mark keeps this Mac from giving out a counter again. If it stays, the
    /// next library says so, and can be ended in the same way.
    package func endSyncOnThisMac() throws {
        try requireManagementSession()
        try endSync()
    }

    /// The same for the binding `id`, once this Mac has deleted its library from iCloud. The person has authenticated for that,
    /// and nothing takes it back, so nobody is asked again.
    package func endDeletedSyncLibrary(_ id: Data) throws { try endSync(only: id) }

    private func endSync(only id: Data? = nil) throws {
        try writeSyncTables { tables in
            if let binding = try tables.ifReadable({ try tables.binding() }) ?? nil {
                guard !binding.hasEnded, id == nil || binding.id == id else { return }
                if binding.state == .joining { return try tables.endJoin(binding, as: nil) }
                try tables.endBinding(.left)
            } else {
                guard id == nil else { return }
                try tables.deleteState(.binding)
            }
            for key in [SyncStateKey.enrollment, .removals] { try tables.deleteState(key) }
            try tables.deleteAppend()
        }
        try? deleteRefusedSyncWriterMark()
    }

    /// Starts a binding for founding or joining a library, while no other stands, and in the same transaction the
    /// `enrollment` that it belongs to, if there is one: a joining Mac's own, or that of the first Mac a founder adds. What
    /// the chain, the transport, the inbound queue, the recovery key and an enrollment held for an earlier one goes, and so does
    /// a merge plan made under it. The item mapping stays, and so do the earlier library's versions, decisions, unsent changes and
    /// intents: until this Mac is a member (`storeSyncBinding`) it can still give up, and a merge reads the mapping.
    ///
    /// `gone` is the ID of a member's binding whose library is no longer in iCloud. It ends in the same transaction, as with
    /// `endSyncOnThisMac`, also with regard to the counter mark.
    package func beginSyncBinding(libraryID: SyncID, userRecordName: String, founder: SyncStatement.Member? = nil,
                                  enrollment: SyncEnrollment? = nil, replacing gone: Data? = nil) throws -> SyncBindingPayload {
        try requireManagementSession()
        let binding = try writeSyncTables { tables in
            let binding = try tables.beginBinding(libraryID, userRecordName: userRecordName, founder: founder, replacing: gone)
            if let enrollment { try tables.beginEnrollment(enrollment, for: binding) }
            return binding
        }
        if gone != nil { try? deleteRefusedSyncWriterMark() }
        return binding
    }
}

/// A founding that has begun and not finished: this Mac is no member yet, and nothing of its credentials was sent.
package struct SyncUnfinishedFounding: Equatable, Sendable {
    /// The binding's ID.
    package let binding: Data
    package let libraryID: SyncID
    package let founder: SyncStatement.Member
    /// The iCloud account that it is founded in.
    package let userRecordName: String
    /// The signed Found while it is not on the chain here. CloudKit may have it, so no other one may take its place.
    package let found: Data?
    /// The Found is on the chain: the library exists, and only its credentials are not bound yet.
    package let isFounded: Bool
}

extension Vault {
    package func unfinishedSyncFounding() throws -> SyncUnfinishedFounding? {
        try store.readSyncTables { tables in
            guard let binding = try tables.binding(), binding.state == .joining, let founder = try binding.founder?.member(),
                  let id = binding.id, let libraryID = SyncID(rawValue: binding.libraryID), let account = binding.userRecordName else { return nil }
            return SyncUnfinishedFounding(binding: id, libraryID: libraryID, founder: founder, userRecordName: account,
                                          found: try tables.pendingAppend()?.statement, isFounded: binding.admission != nil)
        }
    }

    /// Starts founding the library as `founder`, while no other binding stands, for the `enrollment` of the first other Mac
    /// if there is one. The person's answer to Use Allow from other Macs is kept first, so that a founding which goes on
    /// after a relaunch still has it. `gone` as with `beginSyncBinding`: its library has an answer too, which is lost then.
    package func beginSyncFounding(libraryID: SyncID, as founder: SyncStatement.Member, allowRemote: Bool, userRecordName: String,
                                   enrollment: SyncEnrollment? = nil, replacing gone: Data? = nil) throws -> SyncBindingPayload {
        try requireManagementSession()
        // The answer would take the place of the one that a standing library has.
        if let binding = try requireReadableSyncBinding(), !binding.hasEnded, gone == nil || binding.id != gone {
            throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
        }
        try saveSyncAllowRemote(allowRemote, libraryID: libraryID)
        return try beginSyncBinding(libraryID: libraryID, userRecordName: userRecordName, founder: founder, enrollment: enrollment,
                                    replacing: gone)
    }

    /// Lets go of the founding that began the binding `id`, with everything stored for it. False, and nothing goes, once
    /// its Found is on the chain, or while one is stored that is not `absent`: the Found that CloudKit has just said it
    /// does not have. `isElsewhere` says that nobody can ask CloudKit, because another account than the founding's is signed
    /// in, and then it goes whatever is there.
    package func endSyncFounding(_ id: Data, absent: Data? = nil, isElsewhere: Bool = false) throws -> Bool {
        try writeSyncTables { tables in
            guard let binding = try tables.binding(), binding.id == id else { return true }
            guard binding.state == .joining, binding.founder != nil else { return false }
            guard try isElsewhere || binding.admission == nil && tables.pendingAppend()?.statement == absent else { return false }
            try tables.deleteLibraryState()
            for key in [SyncStateKey.enrollment, .binding] { try tables.deleteState(key) }
            return true
        }
    }
}
