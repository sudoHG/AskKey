import AskKeyDevices
import Foundation
import GRDB

/// The payload of a `sync_heads` row (credential-sync spec → Local storage). The chain pass replaces the first two
/// fields (`SyncHeadRow`) and the head pass the others, so that neither loses what the other stored.
private struct SyncHeadPayload: Codable {
    var claim: SyncHeadClaim?
    var unopened: Int64?
    /// The counter of the last head read, which a later one must exceed. When that head is set aside it is one less, so
    /// that the same record, fetched again, is judged again.
    var counter: UInt64?
    /// That head, as signed: the versions and branches its member had, and after a Leave its final head.
    var head: Data?
    /// The system fields of the record it came in.
    var systemFields: Data?
    /// This Mac's own heads that were handed over since the last one that CloudKit is known to have.
    var sent: SyncSentHeads?
}

/// Heads that CloudKit may have or not: the counter of the last one, and the epochs that any of them was sealed under.
private struct SyncSentHeads: Codable {
    var counter: UInt64
    var epochs: [UInt32]
}

/// What the receiver is done with after one batch of staged heads, committed in one transaction. The same settlement
/// again changes nothing.
package struct SyncHeadSettlement: Sendable {
    /// The last head read of each member, by admission.
    package var read: [SyncDigest: (head: SyncHead, systemFields: Data)] = [:]
    /// The staged rows it is done with.
    package var processed: [Int64] = []
    /// By record name.
    package var setAside: [String: SyncSetAsideRecord] = [:]
    /// The names whose last copy opened and verified, so that none is set aside any more.
    package var verified: Set<String> = []

    package init() {}
}

/// This Mac's own head, for the next one.
package struct SyncOwnHead: Sendable {
    /// The last one that CloudKit saved, as sent or as fetched.
    package var head: SyncHead?
    /// Those of the record that the next one replaces; nil creates it.
    package var systemFields: Data?
    /// The record under its name is set aside and not ignored, or stays staged, so nothing is saved over it.
    package var isHeldBack = false
    /// The epochs of those sent since `head`. The record may be under any of them.
    package var sentEpochs: [UInt32] = []
}

/// The receiver's storage for heads. As in `InboundStorage.swift`, each write is one short transaction that first
/// checks its binding. A `sync_heads` row that does not open concerns its member alone: it counts as missing, its
/// member is named (`SyncStoredStatus`), and the next head read replaces it. Without a final head, the leaver's
/// versions wait for the Rotate or are held, which is the stricter state.
extension Vault {
    package func settleSyncHeads(_ settlement: SyncHeadSettlement, binding: Data) throws {
        try writeSync(binding) { tables, binding in
            if let own = binding.admission.flatMap(SyncDigest.init(rawValue:)), let read = settlement.read[own],
               try tables.isUnknown(read.head, of: own) {
                try tables.noteRestoredCopy(binding)
            }
            for (member, read) in settlement.read {
                try tables.updateHead(member) {
                    ($0.counter, $0.head, $0.systemFields) = (read.head.counter, read.head.bytes, read.systemFields)
                    if let sent = $0.sent, sent.counter <= read.head.counter { $0.sent = nil }
                }
            }
            for sequence in settlement.processed { try tables.delete(.inbound, where: ["sequence": sequence]) }
            for name in settlement.verified { try tables.deleteSetAside(name) }
            for record in settlement.setAside.values { try tables.mergeSetAside(record) }
        }
    }

    /// The last step before the transport takes this Mac's `head`. Until CloudKit is known to have this one or a later one,
    /// its record may be under this head's epoch, which nothing else here would say if the answer is lost.
    package func handOverSyncHead(_ head: SyncHead, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.updateHead(head.memberAdmission) {
                let epochs = $0.sent?.epochs ?? []
                $0.sent = SyncSentHeads(counter: head.counter, epochs: epochs.contains(head.epoch) ? epochs : epochs + [head.epoch])
            }
        }
    }

    /// By admission, the counter of the last head read.
    package func syncHeadCounters() throws -> [SyncDigest: UInt64] {
        try store.readSyncTables { try $0.scannedHeads { $0.counter }.readable }
    }

    /// The last head read of each of these admissions, of those that have one here.
    package func syncHeads(of admissions: [SyncDigest]) throws -> [SyncHead] {
        try store.readSyncTables { tables in
            try admissions.compactMap { member in try tables.ifReadable { try tables.headPayload(member)?.stored() } ?? nil }
        }
    }

    /// This Mac's own head: `member` is its admission, and `name` that of its head's record.
    package func syncOwnHead(of member: SyncDigest, named name: SyncRecordName) throws -> SyncOwnHead {
        try store.readSyncTables { tables in
            let stored = try tables.ifReadable { try tables.headPayload(member) } ?? nil
            var own = SyncOwnHead()
            (own.head, own.systemFields) = (try tables.ifReadable { try stored?.stored() } ?? nil, stored?.systemFields)
            own.sentEpochs = stored?.sent?.epochs ?? []
            // A marker that does not open is one that nobody ignored.
            if let marker = try tables.ifReadable({ try tables.setAsideRecord(name.text) }) {
                if let marker { (own.systemFields, own.isHeldBack) = (marker.systemFields, !marker.ignored) }
            } else { own.isHeldBack = true }
            if try tables.hasStaged(name.text) { own.isHeldBack = true }
            return own
        }
    }

    /// Sets aside each stored head that names another original for a branch than the branch here has, and returns their
    /// members (credential-sync spec → Heads). A branch that is not here is asked about again after the next items.
    @discardableResult
    package func setAsideSyncHeadsOverBranches(binding: Data) throws -> [SyncDigest] {
        let broken = try store.readSyncTables { tables in
            try tables.scannedHeads { payload in
                try payload.stored().flatMap { try tables.misnamesOriginal($0) ? SyncRecordName.head($0.headID).text : nil }
            }.readable
        }
        guard !broken.isEmpty else { return [] }
        try writeSync(binding) { tables, _ in
            for (member, name) in broken {
                try tables.updateHead(member) {
                    let fields = $0.systemFields
                    ($0.counter, $0.head, $0.systemFields) = ($0.counter.map { $0 - 1 }, nil, nil)
                    try tables.mergeSetAside(SyncSetAsideRecord(recordName: name, systemFields: fields))
                }
            }
        }
        return Array(broken.keys)
    }

    /// The items of which a version that these members' last heads list is not here, by member (credential-sync spec →
    /// Heads). One is here when this Mac's version of the item dominates it or is it. So is one that has arrived and
    /// waits, with a notice of its own or for more of the chain: a conflict side, a held version, or a staged record
    /// that is kept by rule, and one that would change nothing here. A record whose apply fails is not here.
    package func syncMissingItems(listedBy members: [SyncDigest]) throws -> [SyncDigest: Set<SyncID>] {
        try store.readSyncTables { tables in
            let failing = try tables.applyFailures()
            let staged = Set(try tables.stagedRows(orderedBy: #""sequence""#).map(\.name))
            var here = SyncItemsHere(tables)
            var missing: [SyncDigest: Set<SyncID>] = [:]
            for member in members {
                guard let head = try tables.ifReadable({ try tables.headPayload(member)?.stored() }) ?? nil else { continue }
                let origins = head.origins
                for listed in head.versions {
                    let name = SyncRecordName.item(listed.itemID).text
                    if staged.contains(name), failing[name] == nil { continue }
                    // Nothing says which version a damaged row holds; what arrives for it fails.
                    let isHere = try here.has(listed, origin: origins[listed.itemID]) ?? (failing[name] == nil)
                    if !isHere { missing[member, default: []].insert(listed.itemID) }
                }
            }
            return missing
        }
    }

    /// Whether a version that a leaver's final head names is still to be processed (credential-sync spec → Membership
    /// statements → Pending Leaves). Unlike for `syncMissingItems`, one that is staged is, whatever keeps it there, and one
    /// whose record was set aside is not.
    package func syncAwaitsVersions(namedBy head: SyncHead) throws -> Bool {
        try store.readSyncTables { tables in
            // A marker stays while a later copy of its record fails, and says nothing about that one.
            let setAside = Set(try String.fetchAll(tables.db, sql: #"SELECT "record_name" FROM "sync_set_aside""#))
                .subtracting(try tables.applyFailures().keys)
            let origins = head.origins
            var here = SyncItemsHere(tables)
            return try head.versions.contains { listed in
                try here.has(listed, origin: origins[listed.itemID]) != true && !setAside.contains(SyncRecordName.item(listed.itemID).text)
            }
        }
    }

    /// What a head of this Mac's lists (credential-sync spec → Heads): for each item of `libraryID` its newest version
    /// that CloudKit has saved, branches and tombstones included, and the branches of those that are still open. An item
    /// whose row does not open is left out.
    package func syncHeadLists(libraryID: SyncID) throws -> (versions: [SyncHead.Version], branches: [SyncHead.Branch]) {
        try store.readSyncTables { tables in
            var versions: [SyncHead.Version] = []
            var branches: [SyncHead.Branch] = []
            for id in try tables.recordedItems() {
                try autoreleasepool {
                    guard let record = try tables.ifReadable({ try tables.itemRecord(id) }) ?? nil,
                          let version = try tables.savedVersion(of: record, in: libraryID)?.version else { return }
                    versions.append(.init(itemID: id, vector: version.vector, digest: version.digest))
                    // Whatever closes a branch says so, a cleanup too; a tombstone alone is an open branch of a deletion.
                    if record.payload.closed != true, let origin = version.originID { branches.append(.init(originID: origin, branchID: id)) }
                }
            }
            return (versions, branches)
        }
    }
}

private extension SyncHeadPayload {
    init(encoded: Data) throws {
        guard let payload = try? PropertyListDecoder().decode(Self.self, from: encoded) else {
            throw SyncStorageError.rowRefused(table: SyncTable.heads.rawValue)
        }
        self = payload
    }

    /// The stored head; bytes that no longer parse are refused, never read.
    func stored() throws -> SyncHead? {
        try head.map {
            guard let head = try? SyncHead(bytes: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.heads.rawValue) }
            return head
        }
    }
}

extension SyncTables {
    /// What the chain pass keeps of each member's heads, and the members whose row does not open.
    func headClaims() throws -> (readable: [SyncDigest: SyncHeadRow], refused: [SyncDigest]) {
        try scannedHeads { payload in
            var row = SyncHeadRow()
            (row.claim, row.unopened) = (payload.claim, payload.unopened)
            return row
        }
    }

    /// The epoch of each last head read, by admission. A row that does not open says none.
    func headEpochs() throws -> [SyncDigest: UInt32] { try scannedHeads { try $0.stored()?.epoch }.readable }

    /// The epochs of the heads sent since the last one read, by admission. Only this Mac's own row has any.
    func sentHeadEpochs() throws -> [SyncDigest: [UInt32]] { try scannedHeads { $0.sent?.epochs }.readable }

    func saveHeadClaim(_ row: SyncHeadRow, of member: SyncDigest) throws {
        try updateHead(member) { ($0.claim, $0.unopened) = (row.claim, row.unopened) }
    }

    /// Reads the rows one at a time, since one holds a head of up to 32 MiB.
    fileprivate func scannedHeads<T>(_ read: (SyncHeadPayload) throws -> T?) throws -> (readable: [SyncDigest: T], refused: [SyncDigest]) {
        var readable: [SyncDigest: T] = [:], refused: [SyncDigest] = []
        for raw in try Data.fetchAll(db, sql: #"SELECT "member" FROM "sync_heads" ORDER BY "member""#) {
            guard let member = SyncDigest(rawValue: raw) else { continue }
            try autoreleasepool {
                guard let value = try ifReadable({ try headPayload(member).flatMap(read) }) else { return refused.append(member) }
                readable[member] = value
            }
        }
        return (readable, refused)
    }

    fileprivate func headPayload(_ member: SyncDigest) throws -> SyncHeadPayload? {
        try row(.heads, where: ["member": member.rawValue]).map { try SyncHeadPayload(encoded: $0.payload) }
    }

    /// Changes one pass's part of a member's row. A row that does not open is replaced.
    fileprivate func updateHead(_ member: SyncDigest, _ change: (inout SyncHeadPayload) throws -> Void) throws {
        var payload = try ifReadable { try headPayload(member) ?? SyncHeadPayload() } ?? SyncHeadPayload()
        try change(&payload)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.heads, [member.rawValue], payload: encoder.encode(payload))
    }

    /// Whether this Mac's own `head` is later than every one that this database knows of, sent ones included. A row that does
    /// not open says nothing.
    fileprivate func isUnknown(_ head: SyncHead, of member: SyncDigest) throws -> Bool {
        try ifReadable {
            let row = try headPayload(member)
            // One that was set aside counts one less.
            let read = row?.counter.map { row?.head == nil ? $0 + 1 : $0 } ?? 0
            return head.counter > max(read, row?.sent?.counter ?? 0)
        } ?? false
    }

    /// Whether the head names another original for a branch than the item here has.
    fileprivate func misnamesOriginal(_ head: SyncHead) throws -> Bool {
        try head.branches.contains { pair in
            let origin: SyncID?? = try ifReadable {
                guard let record = try itemRecord(pair.branchID) else { return pair.originID }
                return record.kind == .branch ? try branchOrigin(record) ?? pair.originID : nil
            }
            return origin.map { $0 != pair.originID } ?? false
        }
    }

    /// The newest version of the item that CloudKit has saved, as far as this Mac may list it. That is the applied one: a
    /// version built here takes its place only once it is confirmed. One held from an ended admission gives way to the
    /// eligible one it replaced. The other side of an open conflict was fetched, or is this Mac's confirmed Hide over it,
    /// so it counts instead if it dominates that one. Repair saves this very version again (`Repair.swift`).
    func savedVersion(of record: SyncItemRecord, in libraryID: SyncID) throws -> (version: SyncItemVersion, wrapEpoch: UInt32)? {
        // One that this Mac cannot tell to be free of a hold counts as held.
        func eligible(_ stored: SyncStoredVersion) throws -> (version: SyncItemVersion, wrapEpoch: UInt32)? {
            try ifReadable { () -> (version: SyncItemVersion, wrapEpoch: UInt32)? in
                let version = try stored.version()
                return try version.libraryID != libraryID || isHeldFromEndedAdmission(version) ? nil : (version, stored.wrapEpoch)
            } ?? nil
        }
        var newest = try record.payload.applied.flatMap(eligible) ?? record.payload.fallback.flatMap(eligible)
        for side in try (record.payload.conflicts ?? []).compactMap(eligible)
        where newest.map({ side.version.vector.compare($0.version.vector) == .dominates }) ?? true { newest = side }
        return newest
    }
}
