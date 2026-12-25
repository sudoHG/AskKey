import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// What a fetched item record holds, for whoever reads a library: a member's pass, the merge of a joining Mac and a restore.
/// What follows from it is the caller's to decide.
enum SyncItemReading {
    case version(SyncItemVersion, wrapEpoch: UInt32)
    /// Only an update reads it.
    case newer
    /// It has no valid name, or no body.
    case malformed
    /// None of the keys opens it.
    case unopened
}

/// The same for the head of one admission.
enum SyncHeadReading {
    case head(SyncHead)
    case newer
    case malformed
    /// The key of its epoch is not here.
    case keyMissing
    case unopened
    /// It opens, but is another admission's, or this one did not sign it.
    case foreign
}

extension SyncFetchedRecord {
    /// Reads an item of the library that `chain` is of. Neither its writer nor its signature is checked here: that is for
    /// `SyncEligibility`, which knows who was a member when.
    func item(on chain: SyncChain, epochKeys: [UInt32: SymmetricKey]) -> SyncItemReading {
        // First, because a newer format may lay out a name or a body that only an update reads.
        guard formatVersion <= Int64(SyncLabel.formatVersion) else { return .newer }
        guard let name = recordName, let body else { return .malformed }
        guard let (wrapEpoch, contentKey) = contentKey(in: chain.libraryID, epochKeys),
              let opened = try? SyncItemVersion.open(record: body, name: name, libraryID: chain.libraryID, formatVersion: formatVersion,
                                                     epoch: epoch, contentKey: contentKey) else { return .unopened }
        guard case .current(let version) = opened else { return .newer }
        return .version(version, wrapEpoch: wrapEpoch)
    }

    /// Reads the head of `member`, whose card has to have signed it, from the record that is its. Whether it still counts is
    /// not asked.
    func head(of member: SyncAdmission, on chain: SyncChain, epochKeys: [UInt32: SymmetricKey]) -> SyncHeadReading {
        guard formatVersion <= Int64(SyncLabel.formatVersion) else { return .newer }
        guard let name = recordName, let body else { return .malformed }
        guard name == .head(member.member.headID) else { return .foreign }
        guard let (_, contentKey) = contentKey(in: chain.libraryID, epochKeys) else { return .keyMissing }
        guard let opened = try? SyncHead.open(record: body, name: name, libraryID: chain.libraryID, formatVersion: formatVersion,
                                              epoch: epoch, contentKey: contentKey) else { return .unopened }
        guard case .current(let head) = opened else { return .newer }
        return head.memberAdmission == member.digest && head.hasValidSignature(from: member.card) ? .head(head) : .foreign
    }

    private func contentKey(in libraryID: SyncID, _ epochKeys: [UInt32: SymmetricKey]) -> (epoch: UInt32, key: SymmetricKey)? {
        UInt32(exactly: epoch).flatMap { epoch in
            epochKeys[epoch].map { (epoch, SyncKeys.contentKey(epochKey: $0, libraryID: libraryID, epoch: epoch)) }
        }
    }
}
