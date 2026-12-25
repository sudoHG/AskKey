import AskKeyDevices
import AskKeyVault
import Foundation

/// What a complete scan says about the Add that a joining Mac waits for.
enum SyncJoinAnswer: Equatable, Sendable {
    /// It is on the chain, which this Mac follows from there on.
    case joined
    /// No record carries the enrollment's tag, or only ones that do not open, or that another Mac signed.
    case noAdd
    /// A record with the tag, or one that the chain needs to reach the Add, has a format that only an update reads.
    case needsNewerVersion
}

/// What a joining Mac asks of the library before it is a member (credential-sync spec → Add a Mac and Join).
extension SyncCoordinator {
    /// The tip record's sealed bytes as CloudKit has them now, which every new statement changes; nil while there is none.
    func tip() async throws -> Data? {
        try await serialized { (turn: borrowing Turn) in
            try await self.fetchRecords(named: [.tip], turn)[.tip].map { $0.body ?? Data() }
        }
    }

    /// Looks for this Mac's Add with a complete scan, and follows the library from it. `transcript` is the enrollment's `T`,
    /// and `memberCard` the card of the Mac that adds this one. Without a complete scan it throws, because nothing is known.
    func join(transcript: SyncDigest, addedBy memberCard: DeviceCard) async throws -> SyncJoinAnswer {
        try await serialized { (turn: borrowing Turn) in
            try await self.read(turn)
            if self.pass != nil { return .joined }
            let rows = try self.vault.syncChainRows(binding: self.bindingID), identity = self.signer()
            let tag = SyncEnrollmentDerivation.enrollmentTag(transcript: transcript)
            var isNewer = false, isDamaged = false
            for row in rows.staged where row.name.hasPrefix("s_") {
                guard let staged = try SyncChainPass.readable(row, self.load) else {
                    isDamaged = true
                    continue
                }
                guard let record = staged.record, record.enrollmentTag == tag.rawValue else { continue }
                guard !record.isNewer else {
                    isNewer = true
                    continue
                }
                // `u8(count) ‖ var(envelope) * count`, and an Add issues exactly one.
                guard let field = record.envelopes, field.first == 1, let envelope = try? SyncEnvelope(bytes: field.dropFirst(5)),
                      let opened = try? envelope.open(identity: identity, purpose: .member, transcript: transcript, libraryID: self.libraryID),
                      let name = record.recordName, let body = record.body,
                      case .current(let add)? = try? SyncStatement.open(
                          record: body, name: name, libraryID: self.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                          enrollmentTag: record.enrollmentTag, membershipRecordKey: opened.membershipRecordKey),
                      (try? add.envelopes(fromField: field)) != nil, add.body.admitted?.card == identity.frozenCard,
                      (try? opened.accept(add, signerCard: memberCard)) != nil else { continue }
                do {
                    try self.follow(turn, admission: add.digest, opening: SyncOwnEnvelope(envelope, transcript: transcript)) {
                        $0.chain.state(after: add.digest)?.admission(add.signer)?.card == memberCard
                    }
                } catch SyncChainViolation.unknownStatement {
                    // One is missing below the Add. If any is newer, only an update can tell whether it is that one.
                    guard try self.hasNewerStatement(rows) else { throw SyncChainViolation.unknownStatement }
                    isNewer = true
                }
                if self.pass != nil { return .joined }
            }
            if isNewer { return .needsNewerVersion }
            // The damaged row may be the Add. The next scan stages it anew.
            if isDamaged { throw SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue) }
            return .noAdd
        }
    }

    private func hasNewerStatement(_ rows: SyncChainRows) throws -> Bool {
        try rows.staged.contains { try $0.name.hasPrefix("s_") && SyncChainPass.readable($0, load)?.record?.isNewer == true }
    }
}

private extension SyncFetchedRecord {
    var isNewer: Bool { formatVersion > Int64(SyncLabel.formatVersion) }
}
