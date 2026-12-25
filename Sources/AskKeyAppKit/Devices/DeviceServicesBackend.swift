import AskKeyDevices
import AskKeyVault
import CloudKit
import CryptoKit
import Foundation
import os

/// What differs between the real device services and the ones the E2E App
/// and tests use: key creation, the inbox transport, the iCloud account and
/// the clock. The coordinator's logic is the same for all of them. The
/// production App creates `CloudKitDeviceServicesBackend` only behind
/// `CloudKitGate`; `AppRuntimeConfiguration.makeDeviceServices` replaces it.
package protocol DeviceServicesBackend: AnyObject, Sendable {
    var clock: any DeviceClock { get }
    var isSecureEnclaveAvailable: Bool { get }
    /// Whether the App registers for remote notifications, which carry the
    /// push hints of this backend's transport.
    var registersForRemoteNotifications: Bool { get }
    /// New keys with the Mac's protections; nothing is stored yet.
    func createIdentity() throws -> (identity: any DeviceIdentity, blobs: DeviceIdentityKeyBlobs)
    func upgradeIdentity(from legacy: DeviceIdentityKeyBlobs) throws -> DeviceIdentityKeyBlobs
    /// Throws `DeviceIdentityError.unusable` when a blob no longer restores.
    func restoreIdentity(from blobs: DeviceIdentityKeyBlobs) throws -> any DeviceIdentity
    func makeInbox(for device: DeviceID) -> any DeviceInbox
    /// Yields whenever the iCloud account may have changed.
    func accountChanges(invalidate: @escaping @Sendable () -> Void) -> AsyncStream<Void>
    /// Whether a remote notification is a hint for `device`'s own inbox. A
    /// hint only means "fetch now"; nothing in it is trusted or shown.
    func isPushHint(_ userInfo: [AnyHashable: Any], for device: DeviceID) -> Bool
    /// Whether a remote notification is a hint to fetch the sync library. No inbox push is one.
    func isSyncPushHint(_ userInfo: [AnyHashable: Any]) -> Bool
    /// The transport for credential sync, or nil if this backend has none. `state` is what `sink`
    /// last committed for that library, and `sink` is held weakly.
    func makeSyncTransport(state: (library: SyncID, data: Data)?, sink: any SyncInboundSink) -> (any SyncTransport)?
}

package extension DeviceServicesBackend {
    func isSyncPushHint(_ userInfo: [AnyHashable: Any]) -> Bool { false }
    func makeSyncTransport(state: (library: SyncID, data: Data)?, sink: any SyncInboundSink) -> (any SyncTransport)? { nil }
}

/// One device's inbox: the message transport plus the account and inbox
/// calls `CloudKitDeviceTransport` makes.
package protocol DeviceInbox: DeviceTransport, DeviceInboxRemoval {
    func prepareInbox(permit: DeviceSendPermit) async throws -> InboxPreparation
    func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState
}

extension CloudKitDeviceTransport: DeviceInbox {}

/// The real backend: Secure Enclave keys and the CloudKit transport on the
/// container the gate allowed.
package final class CloudKitDeviceServicesBackend: DeviceServicesBackend {
    /// ADR 0013 → Key access control, for the Mac: every key is usable after
    /// the first unlock, on this device only, with no per-use authentication.
    /// Each human step is gated in the App by the management session and
    /// system authentication.
    package static let macKeyProtections = DeviceKeyProtections(
        message: DeviceKeyProtection(accessibility: .afterFirstUnlockThisDeviceOnly, authentication: .none),
        agreement: DeviceKeyProtection(accessibility: .afterFirstUnlockThisDeviceOnly, authentication: .none),
        approval: DeviceKeyProtection(accessibility: .afterFirstUnlockThisDeviceOnly, authentication: .none)
    )

    private let containerIdentifier: String
    package let clock: any DeviceClock = SystemDeviceClock()

    package init(containerIdentifier: String) {
        self.containerIdentifier = containerIdentifier
    }

    package var isSecureEnclaveAvailable: Bool { SecureEnclaveDeviceIdentity.isAvailable }
    package var registersForRemoteNotifications: Bool { true }

    package func createIdentity() throws -> (identity: any DeviceIdentity, blobs: DeviceIdentityKeyBlobs) {
        let identity = try SecureEnclaveDeviceIdentity.create(protections: Self.macKeyProtections)
        return (identity, identity.keyBlobs)
    }

    package func upgradeIdentity(from legacy: DeviceIdentityKeyBlobs) throws -> DeviceIdentityKeyBlobs {
        try SecureEnclaveDeviceIdentity.upgrade(from: legacy, protections: Self.macKeyProtections, platform: .macOS).keyBlobs
    }

    package func restoreIdentity(from blobs: DeviceIdentityKeyBlobs) throws -> any DeviceIdentity {
        try SecureEnclaveDeviceIdentity.restore(from: blobs)
    }

    package func makeInbox(for device: DeviceID) -> any DeviceInbox {
        CloudKitDeviceTransport(containerIdentifier: containerIdentifier, deviceID: device, platform: .macOS)
    }

    package func accountChanges(invalidate: @escaping @Sendable () -> Void) -> AsyncStream<Void> {
        CloudKitDeviceTransport.accountChanges(invalidate: invalidate)
    }

    package func isPushHint(_ userInfo: [AnyHashable: Any], for device: DeviceID) -> Bool {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return false }
        return CloudKitInboxLayout.isPush(notification, for: device)
    }

    package func isSyncPushHint(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo).map(SyncSubscription.isPush) ?? false
    }

    package func makeSyncTransport(state: (library: SyncID, data: Data)?, sink: any SyncInboundSink) -> (any SyncTransport)? {
        CKSyncEngineSyncTransport(containerIdentifier: containerIdentifier, state: state, sink: sink, uploads: Self.syncUploads)
    }

    private static let syncUploads = FileManager.default.temporaryDirectory
        .appendingPathComponent(VaultConfiguration.isDevelopmentBuild ? "AskKey/dev" : "AskKey", isDirectory: true)
        .appendingPathComponent("sync-uploads", isDirectory: true)

    /// Deletes what sends that a crash or quit interrupted left behind. For launch, before a
    /// transport exists.
    package static func removeInterruptedSyncUploads() {
        try? FileManager.default.removeItem(at: syncUploads)
    }
}

/// Where the coordinator keeps the inbox token and the account it belongs to.
package protocol DeviceInboxStateStore: AnyObject {
    func load() throws -> DeviceInboxState
    func save(_ state: DeviceInboxState) throws
}

/// The production store: a file in the library directory, through the Vault.
package final class VaultDeviceInboxStateStore: DeviceInboxStateStore {
    private let vault: Vault

    package init(vault: Vault) {
        self.vault = vault
    }

    package func load() throws -> DeviceInboxState { try vault.loadDeviceInboxState() }
    package func save(_ state: DeviceInboxState) throws { try vault.saveDeviceInboxState(state) }
}

/// The Mac's identity as its messenger sees it. The Mac's approval key has
/// no per-use authentication (ADR 0013), so every approval signature first
/// asks for system authentication through `authorize`, which also records
/// it with the Vault for the pairing session. Only `confirmPairing` reaches
/// an approval signature, and only after an accepted code; a cancelled or
/// failed prompt throws and signs nothing.
final class PairingAuthorizingIdentity: DeviceIdentity, @unchecked Sendable {
    private let base: any DeviceIdentity
    private let authorize: @Sendable (Data, String) async throws -> Void

    init(base: any DeviceIdentity, authorize: @escaping @Sendable (Data, String) async throws -> Void) {
        self.base = base
        self.authorize = authorize
    }

    var latticeKeys: DeviceLatticeKeys? { base.latticeKeys }
    var frozenCard: DeviceCard? { base.frozenCard }
    func decapsulate(_ encapsulation: Data) throws -> SymmetricKey { try base.decapsulate(encapsulation) }
    func publicationKey(peer: P256.KeyAgreement.PublicKey, salt: Data, info: Data) throws -> SymmetricKey {
        try base.publicationKey(peer: peer, salt: salt, info: info)
    }
    var messagePublicKey: P256.Signing.PublicKey { base.messagePublicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { base.agreementPublicKey }
    var approvalPublicKey: P256.Signing.PublicKey { base.approvalPublicKey }
    var deviceID: DeviceID { DeviceID(messagePublicKey: base.messagePublicKey) }

    func signWithMessageKey(_ data: Data) throws -> Data {
        try base.signWithMessageKey(data)
    }

    func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        try await authorize(data, reason)
        return try await base.signWithApprovalKey(data, reason: reason)
    }

    func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data,
                  preSharedKey: HPKEPreSharedKey?) throws -> Data {
        try base.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: preSharedKey)
    }
}

/// What the device services log. No event carries message content, codes,
/// names, keys, device IDs or account identifiers.
package enum DeviceServicesEvent: Hashable, Sendable {
    /// The responder's reveal was verified; the Mac now asks for the code.
    case revealVerified
    case pairingEnded(PairingEndReason)
    case devicePaired
    case messageRefused(DeviceMessageRefusal)
    case identityUnusable
    case accountChanged
    case inboxPreparationFailed
    case pollFailed
    /// The Broker's active-approver set could not be loaded from the list,
    /// or a newly paired or missing approver could not be added to it.
    case approverActivationFailed
    /// A newly paired or missing approver joined the active-approver set.
    case approverActivated
    case remoteRequestNotSealed
    case closedMessageNotSealed
    case knownRecordFetchFailed
    /// Renaming or removing a device failed with an unexpected error, which
    /// the Devices section shows only as "That didn't work". The payload is
    /// `AppKeyStoreLog.summary(of:)`: the error's type and case, with the
    /// OSStatus of a keychain failure, never a value or name.
    case renameFailed(String)
    case removalFailed(String)
    /// Device traffic stopped or resumed (ADR 0015 → Device-state gate).
    case gateClosed(DeviceGateReason)
    case gateReopened
    /// A scheduled or requested poll found the gate closed and asked for an account check instead.
    case pollSkippedGateClosed
    /// An existing pairing's automatic upgrade moved on.
    case upgradePhaseChanged(from: UpgradePhase, to: UpgradePhase)
    /// A removal's unpair notice was not sent, or a kept one was sent or given up (ADR 0014 → Revocation).
    case unpairNotice(UnpairNoticeEvent)
    /// What a member has stored for credential sync did not open, so it does not sync.
    case syncStartFailed

    package static let systemLog: @Sendable (DeviceServicesEvent) -> Void = { event in
        let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AskKeyAppKit", category: "Devices")
        logger.notice("\(String(describing: event), privacy: .public)")
    }
}
