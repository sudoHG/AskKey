import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Darwin
import Foundation

/// Why the Mac's device storage refused an operation (ADR 0013).
public enum DeviceStorageError: Error, Equatable, Sendable {
    /// Some but not all of the three key items exist. The identity is
    /// unusable; resetting it deletes the keys and the list.
    case incompleteIdentity
    /// A key item failed authentication: this library did not store it, for
    /// example because another App planted it. The identity is refused, not
    /// used; resetting it deletes the keys and the list.
    case identityRefused
    /// A device identity is already stored. It is never replaced, only reset.
    case identityExists
    /// The stored paired-device list failed authentication or does not
    /// decode. It is refused, not repaired; resetting the identity deletes it.
    case listRefused
    /// A list change would add a device the person did not authorize, with
    /// system authentication, in the current pairing session, or store
    /// another card under a pairing ID the list already stores, which no
    /// pairing does: pairing again derives a new pairing ID.
    case pairingNotAuthorized
    /// A list change would set a device's approval flag outside the add that
    /// pairing authorized for an iOS card, or change the flag of an entry
    /// already stored, whatever card the change carries (same device ID and
    /// pairing ID; ADR 0014 → Approvers).
    case approverNotAuthorized
    /// A local erase is running or was interrupted; device storage stays
    /// closed until it finishes.
    case eraseInProgress
    /// The device services this storage was opened for were stopped by a
    /// local erase or an identity reset; nothing they started can write.
    case servicesStopped
}

/// The device services' inbox position (ADR 0013 → Push is a hint), kept in
/// the library directory, so it belongs to this storage namespace and goes
/// with a local erase. Losing it only causes a full fetch.
public struct DeviceInboxState: Codable, Equatable, Sendable {
    /// Read once during migration from a build that kept the binding here.
    var listAccount: String?
    /// The inbox change token after the last fully processed poll.
    public var inboxToken: Data?
    /// The account `inboxToken` belongs to; a token of another account is dropped.
    public var tokenAccount: String?
    /// An unfinished QR publication forces a fresh zone fetch on restart.
    public var pendingPublications: Set<String>?

    public init(inboxToken: Data? = nil, tokenAccount: String? = nil) {
        self.inboxToken = inboxToken
        self.tokenAccount = tokenAccount
    }
}

public typealias LocalVaultEraseFarewell = @MainActor @Sendable (LocalVaultEraseConfirmation) async -> Void

/// What the Vault keeps in memory for the device services: the storage
/// epoch, the epoch's only list registry, the pairing authorization, and the
/// handlers that say goodbye to a synced library and stop the services before
/// a local erase.
final class VaultDeviceState: @unchecked Sendable {
    let access: DeviceUpgradeAccess

    init(approvals: BrokerApprovalStateMachine) {
        access = DeviceUpgradeAccess { id in
            if let id { approvals.removeActiveApprover(pairingID: id.rawValue) }
            else { approvals.removeAllActiveApprovers() }
        }
    }
    private var registry: (epoch: UInt64, value: PairedDeviceRegistry)?
    private var authorizedPeer: DeviceID?
    private var stopHandler: (@Sendable () -> Void)?
    private var farewell: LocalVaultEraseFarewell?
    private var purgeHandler: (@Sendable () -> Void)?
    let syncChanges = SyncChangeNotice()

    func withLock<T>(_ body: () throws -> T) rethrows -> T {
        try access.serialized(body)
    }

    var currentEpoch: UInt64 { access.storageGeneration }

    func setStopHandler(_ handler: (@Sendable () -> Void)?) { withLock { stopHandler = handler } }
    var eraseFarewell: LocalVaultEraseFarewell? {
        get { withLock { farewell } }
        set { withLock { farewell = newValue } }
    }
    func setPurgeHandler(_ handler: @escaping @Sendable () -> Void) { withLock { purgeHandler = handler } }
    func askForPurge() { withLock { purgeHandler }?() }

    func registry(_ make: (UInt64) -> PairedDeviceRegistry) -> PairedDeviceRegistry {
        withLock {
            if let registry, registry.epoch == currentEpoch { return registry.value }
            let made = make(currentEpoch)
            registry = (currentEpoch, made)
            return made
        }
    }

    func authorize(_ peer: DeviceID?) { withLock { authorizedPeer = peer } }

    func isAuthorized(_ peer: DeviceID) -> Bool { withLock { authorizedPeer == peer } }

    /// Drops the pairing authorization, when the management session has ended.
    func dropAuthorizations() {
        withLock { authorizedPeer = nil }
    }

    /// Closes the current epoch: its store refuses every later operation and
    /// the authorization is dropped. Returns the stop handler to call.
    @discardableResult
    func endEpoch(discardPairingSessions: Bool = false) -> (@Sendable () -> Void)? {
        withLock {
            access.invalidateStorage(discardPairingSessions: discardPairingSessions)
            registry = nil
            dropAuthorizations()
            return stopHandler
        }
    }

    func finishLocalErase() { endEpoch(discardPairingSessions: true) }
}

/// The keychain-backed list store of one storage epoch. Every load and save
/// goes through the Vault, which authenticates the item with a key derived
/// from the vault key and refuses an add the person did not authorize.
final class VaultPairedDeviceListStore: PairedDeviceListStore, @unchecked Sendable {
    private weak var vault: Vault?
    private let epoch: UInt64

    init(vault: Vault, epoch: UInt64) {
        self.vault = vault
        self.epoch = epoch
    }

    func loadPairedDeviceList() throws -> PairedDeviceList {
        guard let vault else { throw DeviceStorageError.servicesStopped }
        return try vault.loadPairedDevices(epoch: epoch)
    }

    func applyVerifiedUpgrade(_ change: VerifiedUpgradeChange) throws {
        guard let vault else { throw DeviceStorageError.servicesStopped }
        try vault.applyVerifiedUpgrade(change, epoch: epoch)
    }

    func savePairedDeviceList(_ list: PairedDeviceList) throws {
        guard let vault else { throw DeviceStorageError.servicesStopped }
        try vault.savePairedDevices(list, epoch: epoch)
    }
}

/// The paired-device list item: the list's versioned serialization followed
/// by an HMAC-SHA256 tag over `AskKey paired devices v1` (with its NUL) and
/// those exact bytes, under a key derived from the vault key with
/// HKDF-SHA256, an empty salt and the info `AskKey paired devices key v1`
/// (with its NUL). The tag is checked before the bytes are decoded, and the
/// bytes are never re-encoded for the check (ADR 0013 → Paired-device list).
enum PairedDeviceListAuthentication {
    static let tagLength = 32
    static let tagLabel = Data("AskKey paired devices v1\0".utf8)
    static let keyInfo = Data("AskKey paired devices key v1\0".utf8)

    static func seal(_ list: PairedDeviceList, owner: DeviceCard? = nil, using vaultKey: SymmetricKey) throws -> Data {
        let bytes = try list.serialized(owner: owner)
        return bytes + Data(HMAC<SHA256>.authenticationCode(for: tagLabel + bytes, using: key(vaultKey)))
    }

    static func open(_ item: Data, owner: DeviceCard? = nil, using vaultKey: SymmetricKey) throws -> PairedDeviceList {
        guard item.count > tagLength, item.count <= DeviceKeychainAccount.pairedDevices.maximumItemSize else {
            throw DeviceStorageError.listRefused
        }
        let bytes = Data(item.prefix(item.count - tagLength))
        let tag = Data(item.suffix(tagLength))
        guard HMAC<SHA256>.isValidAuthenticationCode(tag, authenticating: tagLabel + bytes, using: key(vaultKey)) else {
            throw DeviceStorageError.listRefused
        }
        do {
            return try PairedDeviceList(serialized: bytes, owner: owner)
        } catch {
            throw DeviceStorageError.listRefused
        }
    }

    private static func key(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, salt: Data(), info: keyInfo, outputByteCount: 32)
    }
}

/// A key item: the Secure Enclave blob followed by an HMAC-SHA256 tag over
/// `AskKey device key blob v1` (with its NUL), the account name (with a NUL)
/// and the blob, under a key derived from the vault key with HKDF-SHA256,
/// an empty salt and the info `AskKey device key blob key v1` (with its NUL).
/// Any process on this Mac can use a blob it holds, so an identity whose
/// items this library did not write, such as blobs another App planted
/// before the first pairing while keeping copies, is refused.
enum DeviceKeyBlobAuthentication {
    static let tagLength = 32
    static let tagLabel = Data("AskKey device key blob v1\0".utf8)
    static let keyInfo = Data("AskKey device key blob key v1\0".utf8)

    static func seal(_ blob: Data, account: DeviceKeychainAccount, using vaultKey: SymmetricKey) -> Data {
        blob + Data(HMAC<SHA256>.authenticationCode(for: authenticated(blob, account), using: key(vaultKey)))
    }

    static func open(_ item: Data, account: DeviceKeychainAccount, using vaultKey: SymmetricKey) throws -> Data {
        guard item.count > tagLength else { throw DeviceStorageError.identityRefused }
        let blob = Data(item.prefix(item.count - tagLength))
        guard HMAC<SHA256>.isValidAuthenticationCode(Data(item.suffix(tagLength)),
                                                     authenticating: authenticated(blob, account),
                                                     using: key(vaultKey)) else {
            throw DeviceStorageError.identityRefused
        }
        return blob
    }

    private static func authenticated(_ blob: Data, _ account: DeviceKeychainAccount) -> Data {
        tagLabel + Data(account.rawValue.utf8) + Data([0]) + blob
    }

    private static func key(_ vaultKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: vaultKey, salt: Data(), info: keyInfo, outputByteCount: 32)
    }
}

extension Vault {
    package var deviceAccess: DeviceUpgradeAccess { deviceState.access }

    /// Refuses a database that changes while it is verified. Credential sync writes while management is locked, always under
    /// the gate's lock; every other writer waits for the exclusive change, which the caller holds. The lock comes after that
    /// one, as everywhere.
    func openCurrentLibrary(_ paths: VaultBootstrapPaths, _ keyStore: AppKeyStore,
                            allowsCreation: Bool) throws -> (store: VaultStore, key: SymmetricKey, created: Bool) {
        try deviceAccess.serialized { try VaultBootstrap.openCurrent(paths: paths, keyStore: keyStore, allowsCreation: allowsCreation) }
    }

    /// The reason shown with the system authentication that adds a device.
    /// The App's authentication prompt accepts only the reasons of its action
    /// catalog, so pairing uses the management reason until the Devices
    /// section adds its own reason and translation (#288).
    public static let devicePairingReason = CredentialManagementCopy.manageReason

    static let deviceKeyAccounts: [DeviceKeychainAccount] = [.messageKey, .agreementKey, .approvalKey]

    // MARK: Lifecycle

    /// The App's device services install the handler that stops them; a
    /// local erase calls it before it deletes anything.
    public func setDeviceServicesStopHandler(_ handler: (@Sendable () -> Void)?) {
        deviceState.setStopHandler(handler)
    }

    /// What an erase waits for between its confirmation and its first step. It
    /// has to end by itself.
    public func setLocalEraseFarewell(_ farewell: LocalVaultEraseFarewell?) {
        deviceState.eraseFarewell = farewell
    }

    /// The first step of a local erase: no store of the current epoch writes
    /// again, the pairing authorization is dropped, and the App stops its
    /// sessions, polling, delivery checks and pending callbacks.
    func stopDeviceServicesForLocalErase() {
        deviceState.endEpoch(discardPairingSessions: true)?()
    }

    /// Discard the write journal and list before their identity. The reset
    /// latch outlives local cleanup while the old inbox is pending.
    func deleteDeviceItems(from keys: AppKeyStore) throws {
        try keys.deleteDeviceItem(.writeIntent)
        try keys.deleteDeviceItem(.pairedDevices)
        for account in DeviceKeychainAccount.allCases where account != .writeIntent && account != .pairedDevices && account != .resetIntent {
            try keys.deleteDeviceItem(account)
        }
    }

    // MARK: Identity

    /// Latches deletion of both identity generations and inbox state in the
    /// management session. The caller stops its device services first.
    /// Returns the authenticated public ID for remote cleanup, even if the list was refused.
    @discardableResult
    public func resetDeviceIdentity() throws -> DeviceID? {
        try deviceState.withLock {
            try requireManagementSession()
            deviceState.endEpoch(discardPairingSessions: true)
            let keys = try policyKeyStore()
            let key = try requireKey()
            let existing = try keys.loadDeviceItem(.resetIntent)
            let journalID = existing.flatMap { try? resetID(in: $0, key: key) }
            let oldID = journalID ?? (try? identityItem(keys: keys, key: key)?.blobs.hybrid?.card.deviceID)
            let intent = DeviceKeyBlobAuthentication.seal(Data([2]) + (oldID?.rawValue ?? Data()), account: .resetIntent, using: key)
            if existing != intent {
                try keys.saveDeviceItem(intent, account: .resetIntent)
            }
            try finishDeviceReset(keys: keys, pendingInbox: oldID)
            return oldID
        }
    }

    // MARK: Paired-device list

    /// The current epoch's only registry, which commits every list change as
    /// one serialized read, modify and write. Reading needs no management
    /// session; adding a device needs `authorizeDevicePairing`.
    public func pairedDeviceRegistry() throws -> PairedDeviceRegistry {
        try withDeviceStorage { _ in
            deviceState.registry { PairedDeviceRegistry(store: VaultPairedDeviceListStore(vault: self, epoch: $0)) }
        }
    }

    /// Records the system authentication for the current pairing session,
    /// which lets one list change add `peer`. Requires the management
    /// session; an authenticator that does not confirm stores nothing.
    public func authorizeDevicePairing(with peer: DeviceID, using authenticator: ManagementAuthenticator) throws {
        try requireManagementSession()
        try authorizeManagement(authenticator, reason: Self.devicePairingReason)
        deviceState.authorize(peer)
    }

    /// The pairing session ended, was cancelled, or management closed.
    public func endDevicePairingAuthorization() {
        deviceState.authorize(nil)
    }

    /// Renaming and removing a device need the management session; an open
    /// pairing sheet also uses this to keep it from expiring for idleness.
    public func requireDeviceManagementSession() throws {
        try requireDeviceManagementSessionDroppingAuthorization()
    }

    /// A management session that has ended also ends the pairing authorization.
    private func requireDeviceManagementSessionDroppingAuthorization() throws {
        do {
            try requireManagementSession()
        } catch {
            deviceState.dropAuthorizations()
            throw error
        }
    }

    /// The automatic upgrade needs no management session: the old pins and new message keys authorize it.
    func applyVerifiedUpgrade(_ change: VerifiedUpgradeChange, epoch: UInt64) throws {
        try withDeviceStorage(epoch: epoch) { keys in
            let key = try requireKey()
            let current = try storedPairedDevices(keys: keys, vaultKey: key)
            try change.commit(to: current) { try replaceDeviceList($0, keys: keys, key: key) }
        }
    }

    func loadPairedDevices(epoch: UInt64) throws -> PairedDeviceList {
        try withDeviceStorage(epoch: epoch) { keys in
            try storedPairedDevices(keys: keys, vaultKey: requireKey())
        }
    }

    /// Writes a list the registry prepared. An entry whose pairing ID is not
    /// on the stored list is an add: it needs the management session and
    /// this pairing session's authorization for that device, which the write
    /// then uses up. The approval flag (ADR 0014 → Approvers) may be on only
    /// in that add, and only when the added entry's card says iOS. A pairing
    /// ID names one pairing, so an entry under a stored pairing ID is that
    /// stored entry (in a list an earlier build stored with a pairing ID
    /// shared by two devices, the one with its device ID): the write may
    /// change anything but its card and flag.
    /// Changing its flag (same device ID and pairing ID, whatever the card)
    /// is refused as `approverNotAuthorized`, and storing another card under
    /// its pairing ID as `pairingNotAuthorized`, because pairing again
    /// derives a new pairing ID; when one write breaks the rule twice, the
    /// first such entry decides the error. Removal revokes the old approver
    /// first. Replacement revokes it at publication under the same lock.
    func savePairedDevices(_ list: PairedDeviceList, epoch: UInt64) throws {
        try withDeviceStorage(epoch: epoch) { keys in
            let vaultKey = try requireKey()
            let stored = try storedPairedDevices(keys: keys, vaultKey: vaultKey)
            guard list.listAccount == stored.listAccount else { throw DeviceStorageError.pairingNotAuthorized }
            // The stored entry is the one with the same pairing ID, and it
            // keeps its card, so no write swaps the approval key that checks
            // every Allow, or the flag, while the Broker's set, keyed by
            // pairing ID, keeps that pairing's generation. The entry with the
            // same device ID too comes first, so a list that an earlier
            // build stored with a pairing ID shared by two devices can still
            // be renamed and have either entry removed.
            func storedEntry(_ device: PairedDevice) -> PairedDevice? {
                stored.devices.first { $0.pairingID == device.pairingID && $0.deviceID == device.deviceID }
                    ?? stored.devices.first { $0.pairingID == device.pairingID }
            }
            for device in list.devices {
                guard let entry = storedEntry(device) else { continue }
                if entry.deviceID == device.deviceID, entry.isApprover != device.isApprover {
                    throw DeviceStorageError.approverNotAuthorized
                }
                if !entry.sameProtocolState(as: device) { throw DeviceStorageError.pairingNotAuthorized }
            }
            let added = list.devices.filter { storedEntry($0) == nil }
            if !added.isEmpty {
                try requireDeviceManagementSessionDroppingAuthorization()
                guard added.count == 1, deviceState.isAuthorized(added[0].deviceID) else {
                    throw DeviceStorageError.pairingNotAuthorized
                }
                guard !added[0].isApprover || added[0].platform == .iOS else {
                    throw DeviceStorageError.approverNotAuthorized
                }
            }
            // An approver stays in the set only if the write keeps its entry
            // with the same pairing ID, card and flag. The checks above
            // already refuse another card under a kept pairing ID; comparing
            // the card here too keeps the set right if they ever change.
            try replaceDeviceList(list, keys: keys, key: vaultKey, pairing: !added.isEmpty, beforeWrite: {
                for device in stored.devices where list.device(device.deviceID) == nil {
                    deviceAccess.revoke(device.pairingID)
                }
            }, onPairingPublication: {
                for addedPeer in added {
                    if let old = stored.device(addedPeer.deviceID) { deviceAccess.revoke(old.pairingID) }
                }
            })
            deviceAccess.observed(list)
            if !added.isEmpty { deviceState.authorize(nil) }
        }
    }

    /// The stored list, read under the device lock. Needs no management session.
    package func storedPairedDeviceList() throws -> PairedDeviceList {
        try withDeviceStorage { keys in try storedPairedDevices(keys: keys, vaultKey: requireKey()) }
    }

    package func adoptDeviceListAccount(_ name: String) throws -> Bool {
        try withDeviceStorage { keys in
            let key = try requireKey()
            var list = try storedPairedDevices(keys: keys, vaultKey: key)
            if list.listAccount == name { return true }
            guard list.devices.isEmpty else { return false }
            list.adopt(account: name)
            try replaceDeviceList(list, keys: keys, key: key)
            return true
        }
    }

    func storedPairedDevices(keys: AppKeyStore, vaultKey: SymmetricKey) throws -> PairedDeviceList {
        guard let identity = try identityItem(keys: keys, key: vaultKey), identity.installed,
              let owner = identity.blobs.hybrid?.card, let item = try keys.loadDeviceItem(.pairedDevices)
        else { throw DeviceStorageError.listRefused }
        let list = try PairedDeviceListAuthentication.open(item, owner: owner, using: vaultKey)
        deviceAccess.observed(list, owner: owner)
        return list
    }

    // MARK: Inbox state

    public func loadDeviceInboxState() throws -> DeviceInboxState {
        try withDeviceStorage { _ in (try? readDeviceInboxState()) ?? DeviceInboxState() }
    }

    func readDeviceInboxState() throws -> DeviceInboxState {
        let fd = Darwin.open(deviceInboxStateURL.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return DeviceInboxState() }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        let limit = 64 * 1024
        guard let data = try file.read(upToCount: limit + 1), data.count <= limit,
              let cache = try? JSONDecoder().decode(DeviceInboxState.self, from: data),
              cache.listAccount.map(PairedDeviceList.validAccount) != false else { return DeviceInboxState() }
        return cache
    }

    public func saveDeviceInboxState(_ state: DeviceInboxState) throws {
        try withDeviceStorage { _ in try writeDeviceInboxState(state) }
    }

    /// A legacy binding is retired only after its authenticated replacement is durable.
    func discardLegacyInboxMetadata(_ cache: DeviceInboxState, installing: Bool) throws {
        guard cache.listAccount != nil || (installing && (cache.inboxToken != nil || cache.tokenAccount != nil)) else { return }
        var state = cache
        state.listAccount = nil
        state.inboxToken = nil
        state.tokenAccount = nil
        try writeDeviceInboxState(state)
    }

    private func writeDeviceInboxState(_ state: DeviceInboxState) throws {
        let data = try JSONEncoder().encode(state)
        let target = deviceInboxStateURL
        let temporary = libraryDirectory.appendingPathComponent(".device-inbox-\(UUID().uuidString).creating")
        guard FileManager.default.createFile(atPath: temporary.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard temporary.path.withCString({ source in target.path.withCString { Darwin.rename(source, $0) } }) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    private var deviceInboxStateURL: URL { libraryDirectory.appendingPathComponent("device-inbox.json") }

    func removeDeviceInboxStateFile() throws {
        let url = deviceInboxStateURL
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    // MARK: Storage

    /// Runs one device storage operation under the device lock, after
    /// checking that no local erase is pending and, for a list store, that
    /// its epoch is still the current one. Uses only the device items; the
    /// vault key comes from memory, never from its keychain item.
    func withDeviceStorage<T>(epoch: UInt64? = nil, _ body: (AppKeyStore) throws -> T) throws -> T {
        try deviceState.withLock {
            if let epoch, epoch != deviceState.currentEpoch { throw DeviceStorageError.servicesStopped }
            guard !FileManager.default.fileExists(atPath: localEraseJournalURL.path) else {
                revokeDeviceIdentity()
                throw DeviceStorageError.eraseInProgress
            }
            let keys: AppKeyStore
            do {
                keys = try policyKeyStore()
                if let intent = try keys.loadDeviceItem(.resetIntent) {
                    let id = try resetID(in: intent, key: requireKey())
                    revokeDeviceIdentity()
                    try finishDeviceReset(keys: keys, pendingInbox: id)
                    if id != nil || epoch != nil { throw DeviceStorageError.servicesStopped }
                }
                if let intent = try keys.loadDeviceItem(.writeIntent) {
                    try recoverDeviceIntent(intent, keys: keys, key: requireKey())
                }
                return try body(keys)
            } catch let error as DeviceStorageError where [.servicesStopped, .pairingNotAuthorized, .approverNotAuthorized, .identityExists].contains(error) {
                throw error
            } catch let error as DeviceMessageRefusal {
                throw error
            } catch VaultError.managementAuthenticationRequired {
                throw VaultError.managementAuthenticationRequired
            } catch {
                revokeDeviceIdentity()
                throw error
            }
        }
    }
}
