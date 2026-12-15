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
}

/// What one departed admission could read, and the lost-or-not answer.
package struct SyncDepartureExposure: Equatable, Sendable {
    package let admission: SyncDigest
    /// The Remove or Leave that ended it.
    package let statement: SyncDigest
    /// `L`, the end of its epoch range.
    package let lastEpoch: UInt32
    /// The Remove's answer, or after a Leave the one given here; nil until then. With "replaced or reset",
    /// the entries show as one row that expands.
    package let answer: SyncStatement.Exposure?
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
    }

    let statement: Data
    let lastEpoch: UInt32
    var answer: UInt8?
    var entries: [Entry]
}

/// Credentials to Change (credential-sync spec → Removal; Exposure, Correction C2). For each departed admission
/// whose range ended at `L`: every component of each credential whose current or held version has `firstEpoch`
/// ≤ `L`, plus the departed Mac's own versions. This Mac counts every version it holds of the credential, its
/// fallback, conflict sides and branches included, so a value a later version kept stays listed. An entry shows
/// "Replacement saved" once the credential's current version was first written above `L` and changed that
/// value, clears only when marked revoked, and forces nothing: no permission, restriction or send follows.
extension Vault {
    /// Records the entries for each departure, additively: the receiver passes `SyncChainState.exposures` after
    /// each fetch it applies. An entry is added once and keeps its Mark as Revoked; a value newly found readable
    /// joins it; an answer given here after a Leave is kept.
    package func recordSyncExposures(_ exposures: [SyncExposure]) throws {
        try store.writeSyncTables { tables in
            for exposure in exposures { try tables.recordExposure(exposure) }
        }
    }

    package func syncCredentialsToChange() throws -> [SyncDepartureExposure] {
        try store.readSyncTables { try $0.departureExposures() }
    }

    /// Mark as Revoked, in the management session without fresh authentication.
    package func markSyncExposureRevoked(admission: SyncDigest, itemID: SyncID, component: String) throws {
        try requireManagementSession()
        try store.writeSyncTables { tables in
            guard var payload = try tables.exposure(admission) else { throw SyncResolutionError.notOpen }
            guard let index = payload.entries.firstIndex(where: { $0.itemID == itemID.rawValue && $0.component == component })
            else { throw SyncResolutionError.notOpen }
            payload.entries[index].revoked = true
            try tables.saveExposure(payload, admission: admission)
        }
    }

    /// The lost-or-not answer asked here after a Leave, in the management session.
    package func answerSyncDeparture(admission: SyncDigest, exposure: SyncStatement.Exposure) throws {
        try requireManagementSession()
        try store.writeSyncTables { tables in
            guard var payload = try tables.exposure(admission) else { throw SyncResolutionError.notOpen }
            payload.answer = exposure.rawValue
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

    func recordExposure(_ exposure: SyncExposure) throws {
        var payload = try self.exposure(exposure.admission)
            ?? SyncExposurePayload(statement: exposure.statement.rawValue, lastEpoch: exposure.lastEpoch,
                                   answer: exposure.answer?.rawValue, entries: [])
        if payload.answer == nil { payload.answer = exposure.answer?.rawValue }
        for (itemID, versions) in try heldVersionsByCredential() {
            let record = try itemRecord(itemID)
            for version in versions where exposure.covers(version) {
                guard let credential = try Self.credential(of: version) else { continue }
                for component in credential.components {
                    let value = Self.fingerprint(component.value)
                    if let index = payload.entries.firstIndex(where: {
                        $0.itemID == itemID.rawValue && $0.component == component.name
                    }) {
                        if !payload.entries[index].values.contains(value) { payload.entries[index].values.append(value) }
                        payload.entries[index].credentialID = record?.credentialID
                    } else {
                        payload.entries.append(.init(itemID: itemID.rawValue, credentialID: record?.credentialID,
                                                     name: credential.name, component: component.name, values: [value],
                                                     revoked: false))
                    }
                }
            }
        }
        try saveExposure(payload, admission: exposure.admission)
    }

    func departureExposures() throws -> [SyncDepartureExposure] {
        try rows(.exposures).map { row in
            guard case .blob(let raw) = row.columns[0].storage, let admission = SyncDigest(rawValue: raw),
                  let statement = SyncDigest(rawValue: try Self.exposurePayload(row.payload).statement) else {
                throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
            }
            let payload = try Self.exposurePayload(row.payload)
            let entries = try payload.entries.filter { !$0.revoked }.map { entry -> SyncExposureEntry in
                guard let itemID = SyncID(rawValue: entry.itemID) else {
                    throw SyncStorageError.rowRefused(table: SyncTable.exposures.rawValue)
                }
                return SyncExposureEntry(itemID: itemID, credentialID: entry.credentialID, name: entry.name,
                                         component: entry.component,
                                         replacementSaved: try replacementSaved(entry, item: itemID, after: payload.lastEpoch))
            }
            return SyncDepartureExposure(admission: admission, statement: statement, lastEpoch: payload.lastEpoch,
                                         answer: payload.answer.flatMap(SyncStatement.Exposure.init(rawValue:)),
                                         entries: entries)
        }
    }

    /// Whether the item's current version was first written above `L` and holds another value for the component.
    private func replacementSaved(_ entry: SyncExposurePayload.Entry, item: SyncID, after lastEpoch: UInt32) throws -> Bool {
        guard let current = try itemRecord(item)?.payload.applied?.version(), current.firstEpoch > lastEpoch,
              let credential = try Self.credential(of: current),
              let component = credential.components.first(where: { $0.name == entry.component }) else { return false }
        return !entry.values.contains(Self.fingerprint(component.value))
    }

    /// Every version this Mac holds of each credential item, by item: the applied version, the fallback, open
    /// conflict sides, open branches under their original, and held versions other than a newer format's.
    private func heldVersionsByCredential() throws -> [(SyncID, [SyncItemVersion])] {
        var versions: [SyncID: [SyncItemVersion]] = [:]
        func add(_ version: SyncItemVersion) {
            let target = version.kind == .branch ? version.originID : version.itemID
            guard version.kind != .group, let target else { return }
            versions[target, default: []].append(version)
        }
        for record in try itemRecords(kind: .credential) {
            let stored = [record.payload.applied, record.payload.fallback].compactMap { $0 } + (record.payload.conflicts ?? [])
            for version in stored { add(try version.version()) }
        }
        for branch in try itemRecords(kind: .branch) where branch.payload.closed != true {
            if let applied = try branch.payload.applied?.version() { add(applied) }
        }
        for row in try heldRows() where row.reason != .newerFormat { add(try row.version) }
        return versions.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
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
