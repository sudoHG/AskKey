import AskKeyDevices
import Foundation

/// What the rows say about the recovery key and its envelopes, while the followed path names one of them, or none, as the
/// current one.
package struct SyncRecoveryRows: Equatable, Sendable {
    /// As far as this Mac knows, CloudKit has the current envelope: this Mac keeps its bytes, and its record is neither set
    /// aside nor noted as missing or damaged.
    package let isInCloud: Bool
    /// The envelopes that are gone from CloudKit, of those that the path has replaced.
    package let gone: Set<SyncDigest>
    /// `SyncTables.unsavedRecoveryKeys`.
    package let unsaved: Set<SyncDigest>?
}

/// What one pass over the staged recovery envelopes changes, committed in one transaction.
package struct SyncRecoverySettlement: Sendable {
    /// The one that the followed path names now, or none. Nothing is kept or noted of any other.
    package let current: SyncDigest?
    /// The staged rows it is done with.
    package var processed: [Int64] = []
    /// The bytes of the current one, once they have arrived.
    package var envelope: SyncEnvelope?
    /// What the last staged row of the current one says of its record.
    package var state: SyncMemberRecordState?
    package var setAside: SyncSetAsideRecord?
    package var gone: Set<SyncDigest>
    /// The followed path has a key, or had one, so nobody is offered the library's first one any more.
    package let endsOffer: Bool

    package init(current: SyncDigest?, gone: Set<SyncDigest>, endsOffer: Bool) {
        (self.current, self.gone, self.endsOffer) = (current, gone, endsOffer)
    }
}

/// The recovery envelopes that the members keep (credential-sync spec → Recovery key, rotation and restore). As in
/// `ChainStorage.swift`, each write is one short transaction that first checks its binding.
extension Vault {
    package func syncRecoveryRows(current: SyncDigest?) throws -> SyncRecoveryRows {
        try store.readSyncTables { tables in
            let name = current.map { SyncRecordName.recoveryEnvelope($0).text }
            let isInCloud = try name.map { name in
                // A marker that does not open is one all the same.
                try tables.keptRecoveryEnvelope()?.digest == current && tables.ifReadable { try tables.setAsideRecord(name) } == .some(nil)
                    && !tables.needsRepair(name)
            }
            return SyncRecoveryRows(isInCloud: isInCloud ?? false, gone: try tables.goneRecoveryEnvelopes(),
                                    unsaved: try tables.unsavedRecoveryKeys())
        }
    }

    /// Writes only when there is something to change.
    package func settleSyncRecoveryEnvelopes(_ settlement: SyncRecoverySettlement, binding: Data) throws {
        guard try store.readSyncTables({ try $0.isChanged(by: settlement) }) else { return }
        try writeSync(binding) { tables, _ in
            for sequence in settlement.processed { try tables.delete(.inbound, where: ["sequence": sequence]) }
            if let envelope = settlement.envelope {
                try tables.setState(.recoveryEnvelope, envelope.bytes)
            } else if try tables.keptRecoveryEnvelope()?.digest != settlement.current {
                try tables.deleteState(.recoveryEnvelope)
            }
            for name in try tables.staleRecoveryMarkers(besides: settlement.current) { try tables.deleteSetAside(name) }
            // The chain step has read the last rows of an envelope that this Mac kept until now.
            let missing = try tables.forgetMemberRepairs { isStale($0, besides: settlement.current) }.compactMap(recoveryEnvelope)
            if let record = settlement.setAside { try tables.mergeSetAside(record) }
            if let current = settlement.current, let state = settlement.state {
                try tables.noteMemberRecords([SyncRecordName.recoveryEnvelope(current).text: state])
            }
            try tables.setDigests(.goneRecoveryEnvelopes, settlement.gone.union(missing))
            if settlement.endsOffer { try tables.endRecoveryKeyOffer() }
        }
    }

    /// CloudKit has deleted the record, or had none.
    package func noteSyncRecoveryEnvelopeGone(_ digest: SyncDigest, binding: Data) throws {
        try writeSync(binding) { tables, _ in
            try tables.setDigests(.goneRecoveryEnvelopes, tables.goneRecoveryEnvelopes().union([digest]))
        }
    }
}

extension SyncTables {
    /// Nil also for one that does not read.
    func keptRecoveryEnvelope() throws -> SyncEnvelope? {
        try (ifReadable { try state(.recoveryEnvelope) } ?? nil).flatMap { try? SyncEnvelope(bytes: $0) }
    }

    /// A row that does not open says nothing: what is gone is only deleted once more.
    fileprivate func goneRecoveryEnvelopes() throws -> Set<SyncDigest> { try ifReadable { try digests(.goneRecoveryEnvelopes) } ?? [] }

    fileprivate func staleRecoveryMarkers(besides current: SyncDigest?) throws -> [String] {
        try scannedRows(.setAside).compactMap { String.fromDatabaseValue($0.columns[0]) }.filter { isStale($0, besides: current) }
    }

    fileprivate func isChanged(by settlement: SyncRecoverySettlement) throws -> Bool {
        try !settlement.processed.isEmpty || goneRecoveryEnvelopes() != settlement.gone
            || keptRecoveryEnvelope().map { $0.digest != settlement.current } == true
            || !staleRecoveryMarkers(besides: settlement.current).isEmpty
            || hasMemberRepair { isStale($0, besides: settlement.current) }
            || settlement.endsOffer && binding()?.offersRecoveryKey == true
    }
}

private func recoveryEnvelope(_ name: String) -> SyncDigest? {
    if case .recoveryEnvelope(let digest)? = SyncRecordName(text: name) { digest } else { nil }
}

/// The name of a recovery envelope that is not the current one.
private func isStale(_ name: String, besides current: SyncDigest?) -> Bool {
    recoveryEnvelope(name).map { $0 != current } ?? false
}
