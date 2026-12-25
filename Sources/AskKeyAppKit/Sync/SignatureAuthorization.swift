import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// One approval signature a sync flow asks for, as the person chose it. A statement's derived fields
/// (its place on the chain, epochs, envelopes, departed entries, head counter) are not part of it.
enum SyncApprovedOperation: Hashable, Sendable {
    case found(SyncStatement.Member)
    case add(SyncStatement.Member, enrollmentTag: SyncDigest)
    case leave(SyncStatement.LeaveReason)
    case setRecoveryKey(SyncRecoveryPublicKeys)
    case replaceRecoveryKey(SyncRecoveryPublicKeys)
    case removeRecoveryKey
    /// A Remove that also replaces the recovery key; any other needs no approval signature.
    case remove(SyncDigest, SyncStatement.Exposure, replacingRecoveryKeyWith: SyncRecoveryPublicKeys)
    /// The joining Mac's kind 3, over the grant's library, its own ID and the enrollment's `T`.
    case enrollmentConfirmation(DeviceID, transcript: SyncDigest)

    init?(_ body: SyncStatement.Body) {
        switch body {
        case .found(let member): self = .found(member)
        case .add(let member, let tag, _): self = .add(member, enrollmentTag: tag)
        case .leave(let reason, _): self = .leave(reason)
        case .recovery(.set(let keys)): self = .setRecoveryKey(keys)
        case .recovery(.replace(let keys, _)): self = .replaceRecoveryKey(keys)
        case .recovery(.remove): self = .removeRecoveryKey
        case .remove(let target, let exposure, _, _, .replace(let keys)):
            self = .remove(target, exposure, replacingRecoveryKeyWith: keys)
        case .remove, .rotate: return nil
        }
    }
}

/// The approval signatures one consent covers (credential-sync spec → Where the gates apply): each
/// operation once, in one library, until the flow ends. A statement that the moved tip kept off the
/// chain is signed again only at a later position, and only if nothing the person chose changed.
///
/// `SyncSignatureAuthorization` alone creates one, from a fresh system authentication. It is not
/// phone pairing's authorization, and nothing on the Broker's side can reach it.
final class SyncSignatureGrant: @unchecked Sendable {
    private let libraryID: SyncID
    private let isAllowed: @Sendable () -> Bool
    private let lock = NSLock()
    /// Each operation still covered, with the position it was last signed at.
    private var operations: [SyncApprovedOperation: UInt32?]
    private var hasEnded = false

    fileprivate init(_ operations: Set<SyncApprovedOperation>, in libraryID: SyncID, while isAllowed: @escaping @Sendable () -> Bool) {
        self.operations = Dictionary(uniqueKeysWithValues: operations.map { ($0, nil) })
        self.libraryID = libraryID
        self.isAllowed = isAllowed
    }

    /// The flow ended: its sheet closed or it was cancelled.
    func end() { lock.withLock { hasEnded = true } }

    var isLive: Bool { lock.withLock { !hasEnded && isAllowed() } }

    /// The grant is live and allows this statement, signed under it or an earlier one, to be sent.
    func covers(_ statement: SyncStatement) -> Bool {
        lock.withLock {
            !hasEnded && isAllowed() && statement.libraryID == libraryID
                && SyncApprovedOperation(statement.body).map(operations.keys.contains) == true
        }
    }

    /// The operation's statement is on the chain, so nothing replaces it.
    func complete(_ body: SyncStatement.Body) {
        if let operation = SyncApprovedOperation(body) { lock.withLock { _ = operations.removeValue(forKey: operation) } }
    }

    /// Takes the signature of the Mac `signer` over exactly these bytes, or throws and nothing is signed.
    fileprivate func take(_ data: Data, by signer: DeviceID?) throws {
        try lock.withLock {
            guard !hasEnded, isAllowed() else { throw DeviceIdentityError.authenticationCancelled }
            for case .enrollmentConfirmation(let joinerID, let transcript) in operations.keys
            where joinerID == signer
                && data == SyncEnrollmentDerivation.confirmationBytes(libraryID: libraryID, joinerID: joinerID, transcript: transcript) {
                operations.removeValue(forKey: .enrollmentConfirmation(joinerID, transcript: transcript))
                return
            }
            guard let statement = SyncStatement.approved(by: data), statement.libraryID == libraryID,
                  let operation = SyncApprovedOperation(statement.body), let last = operations[operation],
                  last.map({ $0 < statement.position }) ?? true else { throw DeviceIdentityError.authenticationCancelled }
            operations[operation] = .some(statement.position)
        }
    }

    fileprivate func requireLive() throws {
        guard isLive else { throw DeviceIdentityError.authenticationCancelled }
    }
}

/// Asks for the fresh system authentication behind a grant.
@MainActor
struct SyncSignatureAuthorization {
    let vault: Vault
    let authenticate: @MainActor (String, [String]) async -> ManagementAuthenticationResult

    /// The grant ends with the management session it was given in, with `end()`, or with the App.
    func grant(_ operations: Set<SyncApprovedOperation>, in libraryID: SyncID, reason: String,
               arguments: [String] = []) async throws -> SyncSignatureGrant {
        let session = try await authenticatedSession(reason, arguments)
        return SyncSignatureGrant(operations, in: libraryID) { [vault] in vault.managementSessionID == session }
    }

    /// The same for the Add of an enrollment, which also ends at `end`.
    func grant(_ operations: Set<SyncApprovedOperation>, in libraryID: SyncID, until end: Date, clock: any DeviceClock,
               reason: String) async throws -> SyncSignatureGrant {
        let session = try await authenticatedSession(reason, [])
        return SyncSignatureGrant(operations, in: libraryID) { [vault] in vault.managementSessionID == session && clock.now() < end }
    }

    /// The consent to cancel a join. Its enrollment keeps it (`SyncEnrollment.State.cancelled`), because the one Leave that it
    /// is good for may have to wait for the Add, for a connection and for a relaunch. What needs no signature, and has to wait
    /// for its turn, asks then whether the management session is still the returned one.
    @discardableResult
    func consent(reason: String, arguments: [String] = []) async throws -> UInt64 { try await authenticatedSession(reason, arguments) }

    /// The grant of that Leave, made again each time from what is stored. It outlives the management session, and ends with
    /// the consent. Nil unless the join is cancelled.
    static func cancellationGrant(for join: SyncUnfinishedJoin, clock: any DeviceClock) -> SyncSignatureGrant? {
        guard let consentEnds = join.consentEnds else { return nil }
        return SyncSignatureGrant([.leave(.joinCancelled)], in: join.enrollment.libraryID) { clock.now() < consentEnds }
    }

    /// The grant of the one Leave that a local erase tries. The erase's own authentication covers it, so it outlives the
    /// management session, and ends at `end`.
    static func eraseGrant(_: LocalVaultEraseConfirmation, in libraryID: SyncID, until end: Date, clock: any DeviceClock) -> SyncSignatureGrant {
        SyncSignatureGrant([.leave(.localErase)], in: libraryID) { clock.now() < end }
    }

    /// The consent to a merge, which the Vault asks for itself (`authorizeSyncMerge`). Returns the session that its commit
    /// needs.
    func mergeSession() async throws -> UInt64 {
        try await authenticatedSession(ManagementAuthenticationAction.mergeCredentials.reasonKey, []) {
            _ = try vault.authorizeSyncMerge(using: $0)
            return true
        }
    }

    private func authenticatedSession(_ reason: String, _ arguments: [String]) async throws -> UInt64 {
        try await authenticatedSession(reason, arguments) { $0.confirm(reason: reason) }
    }

    /// The management session that was open before the prompt and still is after it.
    private func authenticatedSession(_ reason: String, _ arguments: [String],
                                      confirmedBy confirm: (ManagementAuthenticator) throws -> Bool) async throws -> UInt64 {
        guard let session = vault.managementSessionID else { throw VaultError.managementAuthenticationRequired }
        switch await authenticate(reason, arguments) {
        case .authenticated(let authenticator):
            guard try confirm(authenticator), !Task.isCancelled else { throw DeviceIdentityError.authenticationFailed }
            guard vault.managementSessionID == session else { throw VaultError.managementAuthenticationRequired }
            return session
        case .cancelled: throw DeviceIdentityError.authenticationCancelled
        case .failed: throw DeviceIdentityError.authenticationFailed
        }
    }
}

/// This Mac's identity as credential sync uses it: its approval key signs only what the grant covers,
/// and nothing without one.
struct SyncSigningIdentity: DeviceIdentity {
    // Private, because the base would sign without asking the grant.
    private let base: any DeviceIdentity
    private let grant: SyncSignatureGrant?

    init(base: any DeviceIdentity, grant: SyncSignatureGrant?) { (self.base, self.grant) = (base, grant) }

    var messagePublicKey: P256.Signing.PublicKey { base.messagePublicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { base.agreementPublicKey }
    var approvalPublicKey: P256.Signing.PublicKey { base.approvalPublicKey }
    var latticeKeys: DeviceLatticeKeys? { base.latticeKeys }
    var frozenCard: DeviceCard? { base.frozenCard }

    func decapsulate(_ encapsulation: Data) throws -> SymmetricKey { try base.decapsulate(encapsulation) }
    func publicationKey(peer: P256.KeyAgreement.PublicKey, salt: Data, info: Data) throws -> SymmetricKey {
        try base.publicationKey(peer: peer, salt: salt, info: info)
    }
    func signWithMessageKey(_ data: Data) throws -> Data { try base.signWithMessageKey(data) }
    func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data, preSharedKey: HPKEPreSharedKey?) throws -> Data {
        try base.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: preSharedKey)
    }

    func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        guard let grant else { throw DeviceIdentityError.authenticationCancelled }
        try grant.take(data, by: base.frozenCard?.deviceID)
        let signature = try await base.signWithApprovalKey(data, reason: reason)
        // The flow may have ended while the key was signing.
        try grant.requireLive()
        return signature
    }
}
