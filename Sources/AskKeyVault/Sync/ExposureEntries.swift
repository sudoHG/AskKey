import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// One credential component a departed Mac could read (credential-sync spec → Removal → Credentials to Change).
package struct SyncExposureEntry: Equatable, Sendable {
    package let itemID: SyncID
    /// This Mac's credential of the item, if it has one.
    package let credentialID: String?
    /// The credential's name as this Mac last saw it.
    package let name: String
    package let component: String
    /// A version first written above the departure's last epoch changed the value it could read.
    package let replacementSaved: Bool
    /// Changes with the values of the component that it could read.
    let revision: Data
}

/// What one departed admission could read, and the lost-or-not answer.
package struct SyncDepartureExposure: Equatable, Sendable {
    package let admission: SyncDigest
    /// What the Mac that departed was called; nil if this Mac never read it.
    package let macName: String?
    /// The Remove or Leave that ended it.
    package let statement: SyncDigest
    /// `L`, the end of its epoch range.
    package let lastEpoch: UInt32
    /// The Remove's answer, or after a Leave the one given here, or else that of the next departure of the same Mac that has
    /// one; nil until then. With "replaced or reset", the entries show as one row that expands.
    package let answer: SyncStatement.Exposure?
    /// Whether the Mac was lost has still to be answered. Only the newest departure of a Mac asks.
    package let asks: Bool
    /// The entries not marked revoked.
    package let entries: [SyncExposureEntry]
}

/// The sealed payload of a `sync_exposures` row, one per departed admission (`entry_id` is its digest).
struct SyncExposurePayload: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let itemID: Data
        var credentialID: String?
        var name: String
        let component: String
        /// Fingerprints of the values the departed Mac could read, inside the row's seal.
        var values: [Data]
        var revoked: Bool
        /// What *Replacement saved* showed when a later membership cleared the item's record; nil until then.
        var replaced: Bool?

        var revision: Data { Data(SHA256.hash(data: Data(values.joined()))) }
    }

    var statement: Data
    var lastEpoch: UInt32
    /// The library of the departure, since epochs compare only within one. Nil in a row from before there was a stamp,
    /// which counts as every library's.
    var library: Data?
    /// The Remove's signed answer; nil after a Leave.
    var answer: UInt8?
    /// The answer given here after a Leave; never set where the Remove signed one.
    var localAnswer: UInt8?
    /// It is this Mac's own earlier departure. Nil until the member list has said so.
    var isOwn: Bool?
    var entries: [Entry]

    /// Whether versions of `other` compare with this departure.
    func covers(_ other: SyncID) -> Bool { library.map { $0 == other.rawValue } ?? true }
}

/// What a version says of one component's value.
struct SyncComponentFingerprint: Codable, Equatable, Sendable {
    let component: String
    let value: Data
}

/// Credentials to Change (credential-sync spec → Removal; Exposure, Correction C2). For each departed admission
/// whose range ended at `L`: every component of each credential whose current or held version has `firstEpoch`
/// ≤ `L`, plus the departed Mac's own versions. This Mac counts every version it holds of the credential, its
/// fallback, conflict sides and branches included, so a value a later version kept stays listed. An entry shows
/// "Replacement saved" once the credential's current version was first written above `L` and changed that
/// value, clears only when marked revoked, and forces nothing: no permission, restriction or send follows.
///
/// The departure of a Mac that is a member again is listed only if that Mac was lost, and so is an earlier one of this Mac.
extension Vault {
    /// Records the entries for each departure, additively. The receiver passes `SyncChainState.exposures` at the
    /// chain step, once the statements are verified and before the fetch's items apply, so the versions current at
    /// the departure are counted before a later version replaces them; `withdrawSyncVersions` records them there
    /// too (Fable R1-5). An entry is added once and keeps its Mark as Revoked until a value newly found readable
    /// joins it, which reopens it; its name follows the credential's current one; an answer given here after a
    /// Leave is kept.
    package func recordSyncExposures(_ exposures: [SyncExposure]) throws {
        try store.writeSyncTables { tables in
            for exposure in exposures { try tables.recordExposure(exposure) }
        }
    }

    package func syncCredentialsToChange() throws -> SyncDecisionList<SyncDepartureExposure> {
        try store.readSyncTables { try $0.departureExposures() }
    }

    /// Mark as Revoked for `entries` of one departure, as the list gave them, in the management session without fresh
    /// authentication. One that is gone meanwhile needs no mark, and one with another value since stays, because the person
    /// has not seen that one.
    package func markSyncExposuresRevoked(admission: SyncDigest, _ entries: [SyncExposureEntry]) throws {
        try requireManagementSession()
        try store.writeSyncTables { tables in
            guard var payload = try tables.exposure(admission) else { return }
            for index in payload.entries.indices where entries.contains(where: {
                $0.itemID.rawValue == payload.entries[index].itemID && $0.component == payload.entries[index].component
                    && $0.revision == payload.entries[index].revision
            }) { payload.entries[index].revoked = true }
            try tables.saveExposure(payload, admission: admission)
        }
    }

    /// The lost-or-not answer asked here after a Leave, in the management session. A Remove's signed answer is
    /// never overwritten: there the question is not asked.
    package func answerSyncDeparture(admission: SyncDigest, exposure: SyncStatement.Exposure) throws {
        try requireManagementSession()
        try store.writeSyncTables { tables in
            guard var payload = try tables.exposure(admission) else { throw SyncResolutionError.notOpen }
            guard payload.answer == nil else { throw SyncResolutionError.choiceNotOffered }
            payload.localAnswer = exposure.rawValue
            try tables.saveExposure(payload, admission: admission)
        }
    }
}

extension SyncTables {
    func exposure(_ admission: SyncDigest) throws -> SyncExposurePayload? {
        try row(.exposures, where: ["entry_id": admission.rawValue]).map { try Self.exposurePayload($0.payload) }
    }

    func saveExposure(_ payload: SyncExposurePayload, admission: SyncDigest) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try save(.exposures, [admission.rawValue], payload: try encoder.encode(payload))
    }

    /// The departure's row to record into; nil when it is there but does not open. One unreadable row never stops a
    /// withdrawal, an apply or a confirmation (#467 Astra R1-3 = Fable R1-4): recording passes it over and leaves it
    /// as it is, and the list still refuses it.
    private func recordable(_ admission: SyncDigest, new: () -> SyncExposurePayload?) throws -> SyncExposurePayload? {
        do {
            return try exposure(admission) ?? new()
        } catch SyncStorageError.rowRefused(let table) where table == SyncTable.exposures.rawValue {
            return nil
        }
    }

    /// The binding's library is the departure's. What an earlier one left here never counts for it.
    ///
    /// A row that names another statement than the chain does has it from the branch that a choice at a fork left: it takes
    /// this one's statement, `L` and answer, and keeps its entries and the answer given here. With `leaving`, the state at
    /// that fork, a new row of a Mac that was a member there lists everything: on the branch left that Mac may have
    /// read it, whatever its epoch.
    func recordExposure(_ exposure: SyncExposure, leaving: SyncChainState? = nil) throws {
        let library = try binding()?.libraryID
        func isOfThisLibrary(_ version: SyncItemVersion) -> Bool { library.map { $0 == version.libraryID.rawValue } ?? true }
        var isNew = false
        guard var payload = try recordable(exposure.admission, new: {
            isNew = true
            return SyncExposurePayload(statement: exposure.statement.rawValue, lastEpoch: exposure.lastEpoch, library: library,
                                       answer: exposure.answer?.rawValue, entries: [])
        }) else { return }
        if payload.statement != exposure.statement.rawValue {
            (payload.statement, payload.lastEpoch) = (exposure.statement.rawValue, exposure.lastEpoch)
            payload.answer = exposure.answer?.rawValue
        }
        if payload.isOwn == nil, let own = try binding()?.admission.flatMap(SyncDigest.init(rawValue:)) {
            payload.isOwn = SyncDepartedMacs(try memberList(), library: nil).areOfOneMac(own, exposure.admission)
        }
        let coversAll = isNew && leaving?.isMember(exposure.admission) == true
        for (itemID, versions) in try heldVersionsByCredential(where: isOfThisLibrary) {
            // Nil when the item's row does not open: what this Mac holds of it elsewhere is recorded all the same, and an
            // entry keeps the credential it names.
            let found: SyncItemRecord?? = try ifReadable { try itemRecord(itemID) }
            let record = found ?? nil
            let current = try readableName(record) ?? versions.compactMap { try? Self.credential(of: $0)?.name }.last
            for index in payload.entries.indices where payload.entries[index].itemID == itemID.rawValue {
                if let current { payload.entries[index].name = current }
                if found != nil { payload.entries[index].credentialID = record?.credentialID }
            }
            for version in versions where coversAll || exposure.covers(version) {
                Self.add(version, item: itemID, credentialID: record?.credentialID, name: current, to: &payload)
            }
        }
        // CloudKit may still have a version that a later one, unconfirmed as well, has replaced here.
        for built in try builtVersions() {
            let version = try built.value.version(), itemID = version.originID ?? version.itemID
            guard isOfThisLibrary(version) else { continue }
            for replaced in built.value.replaced ?? [] where coversAll || replaced.firstEpoch <= exposure.lastEpoch {
                let credential = try ifReadable { try itemRecord(itemID)?.credentialID } ?? nil
                Self.add(replaced.values, item: itemID, credentialID: credential, name: replaced.name, to: &payload)
            }
        }
        try saveExposure(payload, admission: exposure.admission)
    }

    /// Adds a version this Mac just accepted or held to every departure already recorded that could read it, in
    /// the transaction that stores it, so a value first seen in the fetch that carries the departure is listed
    /// at once (Astra R1-11).
    func recordExposureValues(of version: SyncItemVersion, exposures: [SyncExposure]) throws {
        guard version.kind != .group, let itemID = version.kind == .branch ? version.originID : version.itemID else { return }
        let record = try itemRecord(itemID)
        let name = try currentName(record)
        for exposure in exposures where exposure.covers(version) {
            guard var payload = try recordable(exposure.admission, new: { nil }) else { continue }
            let before = payload
            Self.add(version, item: itemID, credentialID: record?.credentialID, name: name, to: &payload)
            if payload != before { try saveExposure(payload, admission: exposure.admission) }
        }
    }

    /// Adds a version this Mac built, confirmed now, to every departure recorded here that could read it: one first
    /// written at or below the departure's `L`, which CloudKit then held. It runs in the confirmation's
    /// transaction, whether a send or a fetched copy confirmed it (#464 Astra R1-7).
    func recordConfirmedExposureValues(of version: SyncItemVersion) throws {
        guard version.kind != .group, let itemID = version.kind == .branch ? version.originID : version.itemID else { return }
        let record = try itemRecord(itemID)
        let name = try currentName(record)
        try updateReadableExposures { admission, payload in
            guard payload.covers(version.libraryID),
                  version.firstEpoch <= payload.lastEpoch || version.writerAdmission == admission else { return }
            Self.add(version, item: itemID, credentialID: record?.credentialID, name: name, to: &payload)
        }
    }

    /// Stores in every entry the name and *Replacement saved* that it shows now, before the records that both come from go,
    /// and while the changes of their library that were not sent still read.
    func keepShownExposures() throws {
        try updateReadableExposures { _, payload in
            for index in payload.entries.indices {
                let shown = try shown(payload.entries[index], in: payload)
                (payload.entries[index].name, payload.entries[index].replaced) = (shown.name, shown.isReplaced)
            }
        }
    }

    /// Changes the rows that open, and passes over the others.
    private func updateReadableExposures(_ change: (SyncDigest, inout SyncExposurePayload) throws -> Void) throws {
        for scanned in try scannedRows(.exposures) {
            guard case .blob(let raw) = scanned.columns[0].storage, let admission = SyncDigest(rawValue: raw),
                  let row = scanned.opened, var payload = try? Self.exposurePayload(row.payload) else { continue }
            let before = payload
            try change(admission, &payload)
            if payload != before { try saveExposure(payload, admission: admission) }
        }
    }

    /// Adds every component value of `version` to the item's entries; a new entry takes the credential's current name when
    /// there is one.
    private static func add(_ version: SyncItemVersion, item itemID: SyncID, credentialID: String?, name: String?,
                            to payload: inout SyncExposurePayload) {
        guard let credential = try? credential(of: version) else { return }
        add(fingerprints(credential.components), item: itemID, credentialID: credentialID, name: name ?? credential.name, to: &payload)
    }

    /// A value newly found readable reopens a revoked entry (Astra R1-10, Fable R1-9).
    private static func add(_ values: [SyncComponentFingerprint], item itemID: SyncID, credentialID: String?, name: String?,
                            to payload: inout SyncExposurePayload) {
        for (component, value) in values.map({ ($0.component, $0.value) }) {
            if let index = payload.entries.firstIndex(where: { $0.itemID == itemID.rawValue && $0.component == component }) {
                if !payload.entries[index].values.contains(value) {
                    payload.entries[index].values.append(value)
                    payload.entries[index].revoked = false
                }
            } else {
                payload.entries.append(.init(itemID: itemID.rawValue, credentialID: credentialID, name: name ?? "",
                                             component: component, values: [value], revoked: false))
            }
        }
    }

    func departureExposures() throws -> SyncDecisionList<SyncDepartureExposure> {
        let rows = try scannedRows(.exposures).map { row in try ifReadable { try departure(row.columns, row.opened) } }
        let payloads = Dictionary(rows.compactMap { $0.map { ($0.admission, $0.payload) } }) { first, _ in first }
        // It says who is a member, whatever became of this Mac's own binding.
        let library = try (ifReadable { try binding() } ?? nil).flatMap { SyncID(rawValue: $0.libraryID) }
        let list = try memberList(), macs = SyncDepartedMacs(list, library: library)
        var departures: SyncDecisionList<SyncDepartureExposure> = []
        for row in rows {
            guard let (admission, statement, payload) = row else {
                departures.addMissing()
                continue
            }
            let later = macs.after(admission).compactMap { payloads[$0] }
            let answer = ([payload] + later).lazy.compactMap { $0.answer ?? $0.localAnswer }.first
                .flatMap(SyncStatement.Exposure.init(rawValue:))
            let isBack = payload.isOwn == true || macs.isBack(admission)
            if isBack, answer != .lostOrOutOfControl { continue }
            try departures.add(self) {
                let entries = try entries(of: payload)
                if isBack, entries.isEmpty { return nil }
                return SyncDepartureExposure(admission: admission, macName: list.name(of: admission), statement: statement,
                                             lastEpoch: payload.lastEpoch, answer: answer, asks: answer == nil && later.isEmpty,
                                             entries: entries)
            }
        }
        return departures
    }

    /// How many of them are missing from that list.
    func unreadableDepartureCount() throws -> Int {
        try scannedRows(.exposures).count { row in row.opened.flatMap { try? Self.exposurePayload($0.payload) } == nil }
    }

    private func departure(_ columns: [DatabaseValue], _ row: SyncStoredRow?) throws
        -> (admission: SyncDigest, statement: SyncDigest, payload: SyncExposurePayload) {
        guard let row, case .blob(let raw) = columns[0].storage, let admission = SyncDigest(rawValue: raw) else {
            throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
        }
        let payload = try Self.exposurePayload(row.payload)
        guard let statement = SyncDigest(rawValue: payload.statement) else {
            throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
        }
        return (admission, statement, payload)
    }

    private func entries(of payload: SyncExposurePayload) throws -> [SyncExposureEntry] {
        try payload.entries.filter { !$0.revoked }.map { entry in
            guard let itemID = SyncID(rawValue: entry.itemID) else {
                throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
            }
            let shown = try shown(entry, in: payload)
            return SyncExposureEntry(itemID: itemID, credentialID: entry.credentialID, name: shown.name,
                                     component: entry.component, replacementSaved: shown.isReplaced, revision: entry.revision)
        }
    }

    /// What an entry shows now. The name is the credential's current one, resolved when listed, so a rename that applied
    /// outside the departure's epochs shows too (#464 Astra R1-10); the stored name when it has none here, or when its row
    /// does not open. A record says nothing of an entry of another library, whose item may have the same ID.
    private func shown(_ entry: SyncExposurePayload.Entry, in payload: SyncExposurePayload) throws
        -> (name: String, isReplaced: Bool) {
        let record = try ifReadable { () throws -> SyncItemRecord? in
            guard let item = SyncID(rawValue: entry.itemID), let record = try itemRecord(item),
                  let version = try record.payload.applied?.version() ?? builtVersion(item)?.value.version() else { return nil }
            return payload.covers(version.libraryID) ? record : nil
        } ?? nil
        return (try readableName(record) ?? entry.name, try replacementSaved(entry, record, after: payload.lastEpoch))
    }

    /// Whether the item's current version was first written above `L` and holds another value for the component. Without a
    /// version of the departure's library here, what a later membership stored before it cleared the record.
    private func replacementSaved(_ entry: SyncExposurePayload.Entry, _ record: SyncItemRecord?,
                                  after lastEpoch: UInt32) throws -> Bool {
        guard let current = try record?.payload.applied?.version() else { return entry.replaced ?? false }
        guard current.firstEpoch > lastEpoch, let credential = try Self.credential(of: current),
              let component = credential.components.first(where: { $0.name == entry.component }) else { return false }
        return !entry.values.contains(Self.fingerprint(component.value))
    }

    /// The name of the credential's current version here: its newest eligible content's; nil when it has none.
    private func currentName(_ record: SyncItemRecord?) throws -> String? {
        guard let record else { return nil }
        if let own = try ownCredentialObject(record) { return own.name }
        return nil
    }

    /// `currentName`, or nil when a row it comes from does not open.
    private func readableName(_ record: SyncItemRecord?) throws -> String? { try ifReadable { try currentName(record) } ?? nil }

    /// Every version that `counts` this Mac holds of each credential item, by item: the applied version, the fallback, open
    /// conflict sides, open branches under their original, held versions other than a newer format's, and the versions
    /// built here that a send has carried.
    private func heldVersionsByCredential(where counts: (SyncItemVersion) -> Bool) throws -> [(SyncID, [SyncItemVersion])] {
        var versions: [SyncID: [SyncItemVersion]] = [:]
        func add(_ version: SyncItemVersion) {
            let target = version.kind == .branch ? version.originID : version.itemID
            guard version.kind != .group, let target, counts(version) else { return }
            versions[target, default: []].append(version)
        }
        for record in try readableRecords(kind: .credential) {
            let stored = [record.payload.applied, record.payload.fallback].compactMap { $0 } + (record.payload.conflicts ?? [])
            for version in stored { add(try version.version()) }
        }
        for branch in try readableRecords(kind: .branch) where branch.payload.closed != true && branch.payload.withdrawn != true {
            if let applied = try branch.payload.applied?.version() { add(applied) }
        }
        for row in try heldRows() where row.reason != .newerFormat { add(try row.version) }
        // CloudKit may have every version that was handed to the transport, whatever became of the send.
        for built in try builtVersions() where built.value.handedOver == true { add(try built.value.version()) }
        return versions.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
    }

    static func fingerprints(_ components: [CredentialComponentInput]) -> [SyncComponentFingerprint] {
        components.map { SyncComponentFingerprint(component: $0.name, value: fingerprint($0.value)) }
    }

    /// A component value's fingerprint, kept only inside the sealed row.
    static func fingerprint(_ value: CredentialComponentValue) -> Data {
        var data = SyncLabel.v1("exposure value")
        switch value {
        case .text(let text): data += Data([1]) + Data(text.utf8)
        case .file(_, let bytes): data += Data([2]) + bytes
        }
        return Data(SHA256.hash(data: data))
    }

    private static func exposurePayload(_ data: Data) throws -> SyncExposurePayload {
        guard let payload = try? PropertyListDecoder().decode(SyncExposurePayload.self, from: data) else {
            throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
        }
        return payload
    }
}
