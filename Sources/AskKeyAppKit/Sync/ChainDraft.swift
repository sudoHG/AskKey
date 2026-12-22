import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// A change to the membership, as its caller derives it from the chain the statement will follow. The
/// caller decides the body and which epochs are in use; the rest is derived here.
struct SyncChainDraft: Sendable {
    let body: SyncStatement.Body
    /// What the envelopes hold: every epoch in use, and the new one if the body rotates. Empty when the
    /// body issues none.
    var epochKeys: [UInt32: SymmetricKey] = [:]
    /// `T`, for an Add alone.
    var transcript: SyncDigest?
    /// The key whose public half the body sets.
    var recoveryKey: SyncRecoveryKey?

    /// Seals the envelopes and signs the statement in its place after `state`, or as a Found without
    /// one. Throws, storing nothing, if the chain rule would refuse it, or before it signs if a reader would
    /// refuse its envelopes: without the newest epoch, with one beyond it, or under another transcript than
    /// an Add's tag names.
    func signed(in libraryID: SyncID, after state: SyncChainState?, as admission: SyncDigest, membershipKey: SymmetricKey, at date: Date,
                identity: SyncSigningIdentity) async throws -> SyncPendingAppend {
        let position = state.map { $0.position + 1 } ?? 0, predecessor = state?.digest ?? .zero
        func seal(to recipient: SyncEnvelope.Recipient) throws -> SyncEnvelope {
            try .seal(SyncLibraryKeys(membershipKey: membershipKey, epochKeys: epochKeys), position: position,
                      predecessor: predecessor, libraryID: libraryID, to: recipient)
        }
        var tag: SyncDigest?
        if case .add(_, let added, _) = body { tag = added }
        guard transcript.map(SyncEnrollmentDerivation.enrollmentTag) == tag else { throw SyncCoordinatorError.invalidDraft }
        let members = recipients(after: state), recoveryKeys = recoveryKeys(after: state)
        if !members.isEmpty || recoveryKeys != nil {
            let newest = body.newEpoch ?? state?.newestEpoch ?? 1
            guard epochKeys[newest] != nil else { throw SyncCoordinatorError.epochKeyMissing }
            guard epochKeys.keys.allSatisfy({ $0 >= 1 && $0 <= newest }) else { throw SyncCoordinatorError.invalidDraft }
        }
        let envelopes = try members.map { ($0.admission, try seal(to: .member($0.card, transcript: transcript))) }
        let recovery = try recoveryKeys.map { try seal(to: .recovery($0)) }
        // A Mac's approval key asks for no authentication of its own, so there is no reason to show.
        let statement = try await SyncStatement.make(
            libraryID: libraryID, position: position, predecessor: predecessor, signer: admission, createdAt: date, body: body,
            envelopes: envelopes.map { .init(recipient: $0.0, digest: $0.1.digest) }, recoveryEnvelope: recovery?.digest,
            recoveryKey: recoveryKey, foundDigest: state?.found, identity: identity, approvalReason: "")
        _ = try state?.appending(statement) ?? SyncChainState(found: statement)
        return SyncPendingAppend(statement: statement.bytes,
                                 envelopes: envelopes.isEmpty ? nil : try statement.envelopesField(envelopes.map(\.1)),
                                 enrollmentTag: tag?.rawValue, recoveryEnvelope: recovery?.bytes)
    }

    /// The new member of a Found or Add, or the member set after a statement that rotates.
    private func recipients(after state: SyncChainState?) -> [(admission: SyncDigest, card: DeviceCard)] {
        if let member = body.admitted { return [(.zero, member.card)] }
        guard body.newEpoch != nil else { return [] }
        var target: SyncDigest?
        if case .remove(let removed, _, _, _, _) = body { target = removed }
        return (state?.members ?? []).filter { $0.digest != target }.map { ($0.digest, $0.card) }
    }

    /// The recovery key set after the statement, if it issues an envelope to it.
    private func recoveryKeys(after state: SyncChainState?) -> SyncRecoveryPublicKeys? {
        if let keys = body.recoveryKeysSet { return keys }
        return body.newEpoch == nil || body.clearsRecoveryKey ? nil : state?.recoveryKey?.publicKeys
    }
}
