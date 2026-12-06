import AskKeyDevices
import CryptoKit
import Foundation
import Security

/// Items in one keychain service, by account.
public protocol SecureItemStore: Sendable {
    func data(for account: String) throws -> Data?
    func addData(_ data: Data, for account: String) throws
    func setData(_ data: Data, for account: String) throws
    /// Deleting an item that does not exist succeeds.
    func deleteData(for account: String) throws
}

public extension SecureItemStore {
    func addData(_ data: Data, for account: String) throws {
        guard try self.data(for: account) == nil else { throw KeychainError(status: errSecDuplicateItem) }
        try setData(data, for: account)
    }
}

public struct KeychainError: Error, Equatable, Sendable {
    public let status: OSStatus
}

/// The iPhone's data protection keychain (ADR 0013 → Device identity and
/// Paired-device list): every item is accessible after first unlock, on
/// this device only, never synchronized, in the shared access group the
/// stage 4 notification extension will also read.
public final class DataProtectionKeychain: SecureItemStore, @unchecked Sendable {
    public static let service = "com.sudohg.askkey.ios.devices"
    private let accessGroup: String?

    /// `accessGroup` is `$(AppIdentifierPrefix)com.sudohg.askkey.ios.shared`,
    /// read from the Info.plist key `KeychainAccessGroup`.
    public init(accessGroup: String?) {
        self.accessGroup = accessGroup
    }

    public convenience init(bundle: Bundle = .main) {
        let group = (bundle.object(forInfoDictionaryKey: "KeychainAccessGroup") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        self.init(accessGroup: group)
    }

    private func query(_ account: String) -> [CFString: Any] {
        var query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: Self.service,
            kSecAttrAccount: account,
            kSecUseDataProtectionKeychain: true,
            kSecAttrSynchronizable: kCFBooleanFalse as Any,
        ]
        if let accessGroup { query[kSecAttrAccessGroup] = accessGroup }
        return query
    }

    public func data(for account: String) throws -> Data? {
        var request = query(account)
        request[kSecReturnData] = true
        request[kSecMatchLimit] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError(status: status) }
        try DeviceKeychainAccount.checkSize(data, account)
        return data
    }

    public func addData(_ data: Data, for account: String) throws {
        try DeviceKeychainAccount.checkSize(data, account)
        var attributes = query(account)
        attributes[kSecValueData] = data
        attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let result = SecItemAdd(attributes as CFDictionary, nil)
        guard result == errSecSuccess else { throw KeychainError(status: result) }
    }

    public func setData(_ data: Data, for account: String) throws {
        try DeviceKeychainAccount.checkSize(data, account)
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query(account) as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw KeychainError(status: status) }
        let added = SecItemAdd(query(account).merging(attributes) { $1 } as CFDictionary, nil)
        guard added == errSecSuccess else { throw KeychainError(status: added) }
    }

    public func deleteData(for account: String) throws {
        let status = SecItemDelete(query(account) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError(status: status) }
    }
}

/// The keychain accounts of the iPhone's identity and list, the same names
/// the Mac uses (ADR 0013 → Identifiers), and the notification extension's
/// own state (ADR 0014 → Time-sensitive budget).
enum DeviceKeychainAccount {
    static let identity = "device-identity-v2"
    static let deletion = "device-reset-pending"
    static func checkSize(_ data: Data, _ account: String) throws {
        let maximum: Int
        switch account {
        case messageKey, agreementKey, approvalKey: maximum = 32768
        case identity: maximum = 262144
        case pairedDevices: maximum = 1048576
        case revokedPairings: maximum = 16 + PairingID.byteCount * PairedDeviceList.maximumCount
        case pairingUndos: maximum = 64 * 1024
        default: return
        }
        guard data.count <= maximum else { throw StoredIdentityError.incomplete }
    }
    static let messageKey = "device-message-key"
    static let agreementKey = "device-agreement-key"
    static let approvalKey = "device-approval-key"
    static let pairedDevices = "paired-devices"
    static let revokedPairings = "revoked-pairings"
    static let pairingUndos = "verified-pairing-undos"
    /// Written only by the notification extension; deleted by an identity reset.
    static let notificationServiceState = "notification-service-state"
    /// Everything an identity reset deletes.
    static let all = [identity, messageKey, agreementKey, approvalKey, pairedDevices, revokedPairings, pairingUndos, notificationServiceState]
}

enum StoredIdentityError: Error, Equatable {
    /// Some but not all of the three key blobs are stored.
    case incomplete
}

/// The installation item and its three predecessor accounts.
struct IdentityKeychain {
    let store: any SecureItemStore

    /// Nil when no key is stored; throws `StoredIdentityError.incomplete`
    /// when only some are, and the keychain's error when it cannot be read.
    func installedItem() throws -> DeviceIdentityItem? {
        guard try store.data(for: DeviceKeychainAccount.deletion) == nil else { throw StoredIdentityError.incomplete }
        guard let data = try store.data(for: DeviceKeychainAccount.identity) else { return nil }
        guard let item = try? DeviceIdentityItem(bytes: data), item.blobs.hybrid?.card.platform == .iOS else { throw StoredIdentityError.incomplete }
        return item
    }

    func loadBlobs() throws -> DeviceIdentityKeyBlobs? {
        if let item = try installedItem() { return item.blobs }
        return try legacyBlobs()
    }

    private func legacyBlobs() throws -> DeviceIdentityKeyBlobs? {
        let message = try store.data(for: DeviceKeychainAccount.messageKey)
        let agreement = try store.data(for: DeviceKeychainAccount.agreementKey)
        let approval = try store.data(for: DeviceKeychainAccount.approvalKey)
        if message == nil, agreement == nil, approval == nil {
            guard try store.data(for: DeviceKeychainAccount.pairedDevices) == nil else { throw StoredIdentityError.incomplete }
            return nil
        }
        guard let message, let agreement, let approval else { throw StoredIdentityError.incomplete }
        return DeviceIdentityKeyBlobs(message: message, agreement: agreement, approval: approval)
    }

    func install(_ blobs: DeviceIdentityKeyBlobs, legacyAccount: String? = nil, verify: (DeviceIdentityKeyBlobs) throws -> Void,
                 discardOldMessages: () throws -> Void) throws -> DeviceIdentityKeyBlobs {
        let account = DeviceKeychainAccount.identity
        let listItem = DeviceKeychainAccount.pairedDevices
        var saved = try installedItem()
        if saved == nil {
            let source = try store.data(for: listItem)
            if let source { _ = try PairedDeviceList(serialized: source) }
            let old = try legacyBlobs()
            guard source == nil || old != nil else { throw StoredIdentityError.incomplete }
            if let old {
                guard blobs.message == old.message, blobs.agreement == old.agreement, blobs.approval == old.approval
                else { throw StoredIdentityError.incomplete }
            }
            let item = try DeviceIdentityItem(blobs: blobs, installed: false,
                                              importSource: source.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32))
            do { try store.addData(item.bytes, for: account) }
            catch let error as KeychainError where error.status == errSecDuplicateItem {}
            saved = try installedItem()
            if let old {
                guard saved?.blobs.message == old.message, saved?.blobs.agreement == old.agreement,
                      saved?.blobs.approval == old.approval else { throw StoredIdentityError.incomplete }
            }
        }
        guard let saved, let owner = saved.blobs.hybrid?.card else { throw StoredIdentityError.incomplete }
        try verify(saved.blobs)
        try installList(for: saved, owner: owner, legacyAccount: legacyAccount)
        if !saved.installed {
            try discardOldMessages()
            let active = try DeviceIdentityItem(blobs: saved.blobs, installed: true, importSource: Data(count: 32))
            try store.setData(active.bytes, for: account)
        }
        guard let active = try installedItem(), active.installed, active.blobs == saved.blobs,
              let list = try store.data(for: listItem) else { throw StoredIdentityError.incomplete }
        _ = try PairedDeviceList(serialized: list, owner: owner)
        for name in [DeviceKeychainAccount.messageKey, DeviceKeychainAccount.agreementKey, DeviceKeychainAccount.approvalKey]
        where try store.data(for: name) != nil { try store.deleteData(for: name) }
        return saved.blobs
    }

    private func installList(for item: DeviceIdentityItem, owner: DeviceCard, legacyAccount: String?) throws {
        let raw = try store.data(for: DeviceKeychainAccount.pairedDevices)
        if let raw, (try? PairedDeviceList(serialized: raw, owner: owner)) != nil { return }
        guard !item.installed, (raw.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32)) == item.importSource
        else { throw StoredIdentityError.incomplete }
        var list = try raw.map { try PairedDeviceList(serialized: $0) } ?? PairedDeviceList()
        if raw != nil, let legacyAccount, PairedDeviceList.validAccount(legacyAccount) { list.listAccount = legacyAccount }
        let bytes = try list.serialized(owner: owner)
        _ = try PairedDeviceList(serialized: bytes, owner: owner)
        try store.setData(bytes, for: DeviceKeychainAccount.pairedDevices)
    }

    /// Keep the public ID with the deletion intent, including across reinstall.
    func latchReset(fallback: DeviceID?) throws -> DeviceID? {
        let latch = try store.data(for: DeviceKeychainAccount.deletion)
        if let latch, latch.first == 1, let saved = DeviceID(rawValue: Data(latch.dropFirst())) { return saved }
        let raw: Data?
        do { raw = try store.data(for: DeviceKeychainAccount.identity) }
        catch StoredIdentityError.incomplete { raw = nil }
        let card = raw.flatMap { try? DeviceIdentityItem(bytes: $0).blobs.hybrid?.card }
        let id = card?.platform == .iOS ? card?.deviceID : fallback
        try store.setData(Data([1]) + (id?.rawValue ?? Data()), for: DeviceKeychainAccount.deletion)
        return id
    }

    /// Try every deletion even if one item is temporarily unavailable.
    func deleteEverything() throws {
        var firstError: Error?
        for account in DeviceKeychainAccount.all {
            do {
                try store.deleteData(for: account)
            } catch {
                firstError = firstError ?? error
            }
        }
        if let firstError { throw firstError }
    }
}

/// The paired-device list as one keychain item. Only the app process writes
/// it (ADR 0013 → Paired-device list); a stored list that does not decode
/// is refused, not repaired.
final class PairedDeviceListKeychainStore: PairedDeviceListStore, @unchecked Sendable {
    private let store: any SecureItemStore
    let access: DeviceUpgradeAccess
    private var stopped = false
    private var checkedUndoEpoch: UInt64?

    private struct VerifiedUndo: Codable {
        let record: String
        let account: String
        let ownerHash: Data
        let peerID: Data
        let peerHash: Data
        let pairingID: Data
    }

    func invalidate() { access.serialized { stopped = true; access.invalidateStorage() } }

    init(store: any SecureItemStore, access: DeviceUpgradeAccess = DeviceUpgradeAccess()) {
        self.store = store
        self.access = access
    }

    /// The first 16 bytes change on every latch write, including pruning to empty.
    /// A reader can therefore detect a whole remove-and-prune during its list read.
    private func revocationSnapshot() throws -> (revision: Data?, ids: Set<PairingID>) {
        guard let bytes = try store.data(for: DeviceKeychainAccount.revokedPairings) else { return (nil, []) }
        try DeviceKeychainAccount.checkSize(bytes, DeviceKeychainAccount.revokedPairings)
        guard bytes.count >= 16 else { throw StoredIdentityError.incomplete }
        var ids = Set<PairingID>()
        for start in stride(from: 16, to: bytes.count, by: PairingID.byteCount) {
            guard let id = PairingID(rawValue: bytes.dropFirst(start).prefix(PairingID.byteCount)), ids.insert(id).inserted
            else { throw StoredIdentityError.incomplete }
        }
        return (Data(bytes.prefix(16)), ids)
    }

    func revokedPairings() throws -> Set<PairingID> { try revocationSnapshot().ids }

    func stillPaired(_ sender: PairedDevice, account: String) throws -> Bool {
        let before = try revocationSnapshot()
        guard !before.ids.contains(sender.pairingID) else { return false }
        guard try readInstalledList().device(sender.deviceID) == sender else { return false }
        let after = try revocationSnapshot()
        guard before == after else { return false }
        // Replacement changes the pin. Explicit removal can change the latch during this read.
        let list = try readInstalledList()
        guard list.listAccount == account, list.device(sender.deviceID) == sender else { return false }
        return try revocationSnapshot() == after
    }

    private func writeRevocations(_ ids: Set<PairingID>) throws {
        var bytes = withUnsafeBytes(of: UUID().uuid) { Data($0) }
        for id in ids.sorted(by: { $0.rawValue.lexicographicallyPrecedes($1.rawValue) }) { bytes.append(id.rawValue) }
        try DeviceKeychainAccount.checkSize(bytes, DeviceKeychainAccount.revokedPairings)
        try store.setData(bytes, for: DeviceKeychainAccount.revokedPairings)
    }

    func latchRemoval(_ id: PairingID) throws {
        try access.serialized {
            guard !stopped else { throw StoredIdentityError.incomplete }
            do {
                var ids = try revokedPairings()
                if !ids.contains(id) {
                    if ids.count == PairedDeviceList.maximumCount {
                        let current = try readInstalledList()
                        ids.formIntersection(current.devices.map(\.pairingID))
                    }
                    ids.insert(id)
                    try writeRevocations(ids)
                }
                access.revoke(id)
            } catch { access.invalidateStorage(); throw error }
        }
    }

    private func pendingUndos() throws -> [VerifiedUndo] {
        guard let bytes = try store.data(for: DeviceKeychainAccount.pairingUndos) else { return [] }
        try DeviceKeychainAccount.checkSize(bytes, DeviceKeychainAccount.pairingUndos)
        let intents = try JSONDecoder().decode([VerifiedUndo].self, from: bytes)
        guard intents.count <= PairedDeviceList.maximumCount else { throw StoredIdentityError.incomplete }
        return intents
    }

    private func saveUndos(_ intents: [VerifiedUndo]) throws {
        if intents.isEmpty { try store.deleteData(for: DeviceKeychainAccount.pairingUndos) }
        else { try store.setData(JSONEncoder().encode(intents), for: DeviceKeychainAccount.pairingUndos) }
    }

    func latchPairingUndo(_ peer: PairedDevice, owner: DeviceCard, account: String, record: String) throws {
        try access.serialized {
            do {
                guard !stopped else { throw StoredIdentityError.incomplete }
                let list = try readInstalledList(owner: owner)
                guard list.listAccount == account, list.device(peer.deviceID) == peer else { throw StoredIdentityError.incomplete }
                let ownerHash = Data(SHA256.hash(data: owner.bytes))
                var intents = try pendingUndos().filter { intent in
                    intent.account == account && intent.ownerHash == ownerHash && intent.peerID != peer.deviceID.rawValue
                        && list.devices.contains { $0.deviceID.rawValue == intent.peerID && $0.pairingID.rawValue == intent.pairingID }
                }
                intents.append(VerifiedUndo(record: record, account: account, ownerHash: ownerHash,
                                            peerID: peer.deviceID.rawValue, peerHash: Data(SHA256.hash(data: peer.card.bytes)),
                                            pairingID: peer.pairingID.rawValue))
                try saveUndos(intents)
                try latchRemoval(peer.pairingID)
                checkedUndoEpoch = access.generation
            } catch { access.invalidateStorage(); throw error }
        }
    }

    func resumePairingUndos(owner: DeviceCard, account: String) throws -> [String: PairedDevice] {
        try access.serialized {
            do {
                guard !stopped else { throw StoredIdentityError.incomplete }
                guard checkedUndoEpoch != access.generation else { return [:] }
                let intents = try pendingUndos()
                guard !intents.isEmpty else { checkedUndoEpoch = access.generation; return [:] }
                var list = try readInstalledList(owner: owner)
                guard list.listAccount == account else { throw StoredIdentityError.incomplete }
                let ownerHash = Data(SHA256.hash(data: owner.bytes))
                var completed: [String: PairedDevice] = [:]
                for intent in intents {
                    guard intent.account == account, intent.ownerHash == ownerHash,
                          let id = DeviceID(rawValue: intent.peerID), let peer = list.device(id),
                          peer.pairingID.rawValue == intent.pairingID, Data(SHA256.hash(data: peer.card.bytes)) == intent.peerHash
                    else { continue }
                    try latchRemoval(peer.pairingID)
                    try list.apply(.remove(peer.deviceID, pairingID: peer.pairingID))
                    completed[intent.record] = peer
                }
                if !completed.isEmpty { try write(list) }
                try? saveUndos([])
                checkedUndoEpoch = access.generation
                return completed
            } catch { access.invalidateStorage(); throw error }
        }
    }

    func loadPairedDeviceList() throws -> PairedDeviceList {
        try access.serialized { try read() }
    }

    private func read() throws -> PairedDeviceList {
        guard !stopped else { throw StoredIdentityError.incomplete }
        do {
            let list = try readInstalledList()
            for id in try revokedPairings() { access.revoke(id) }
            return list
        } catch { access.invalidateStorage(); throw error }
    }

    private func readInstalledList(owner expected: DeviceCard? = nil) throws -> PairedDeviceList {
        guard let item = try IdentityKeychain(store: store).installedItem(), item.installed, let owner = item.blobs.hybrid?.card,
              expected == nil || expected == owner,
              let data = try store.data(for: DeviceKeychainAccount.pairedDevices) else { throw StoredIdentityError.incomplete }
        let list = try PairedDeviceList(serialized: data, owner: owner)
        access.observed(list, owner: owner)
        return list
    }

    func savePairedDeviceList(_ list: PairedDeviceList) throws {
        try access.serialized { try save(list) }
    }

    private func save(_ list: PairedDeviceList) throws {
        let current = try read()
        guard list.listAccount == current.listAccount else { throw PairedDeviceListError.malformed }
        for next in list.devices {
            let samePair = current.devices.filter { $0.pairingID == next.pairingID }
            if samePair.isEmpty {
                guard next.phase == .active else { throw PairedDeviceListError.malformed }
            } else {
                guard let previous = samePair.first(where: { $0.deviceID == next.deviceID }),
                      previous.isApprover == next.isApprover, previous.sameProtocolState(as: next)
                else { throw PairedDeviceListError.malformed }
            }
        }
        try write(list, removing: current.devices.filter { list.device($0.deviceID) == nil })
        let removed = current.devices.filter { list.device($0.deviceID)?.pairingID != $0.pairingID }
        for old in removed { access.revoke(old.pairingID) }
        if !removed.isEmpty, let intents = try? pendingUndos() {
            let retained = intents.filter { intent in
                !removed.contains { $0.deviceID.rawValue == intent.peerID && $0.pairingID.rawValue == intent.pairingID }
            }
            if retained.count < intents.count { try? saveUndos(retained) }
        }
    }

    func applyVerifiedUpgrade(_ change: VerifiedUpgradeChange) throws {
        try access.serialized { try change.commit(to: read(), save: { try write($0) }) }
    }

    func adoptAccount(_ name: String) throws -> Bool {
        try access.serialized {
            var list = try read()
            if list.listAccount == name { return true }
            guard list.devices.isEmpty else { return false }
            list.adopt(account: name)
            try write(list)
            return true
        }
    }

    private func write(_ list: PairedDeviceList, removing: [PairedDevice] = []) throws {
        do { try writeInstalledList(list, removing: removing) }
        catch { access.invalidateStorage(); throw error }
    }

    private func writeInstalledList(_ list: PairedDeviceList, removing: [PairedDevice]) throws {
        guard let item = try IdentityKeychain(store: store).installedItem(), item.installed, let owner = item.blobs.hybrid?.card
        else { throw StoredIdentityError.incomplete }
        let bytes = try list.serialized(owner: owner)
        _ = try PairedDeviceList(serialized: bytes, owner: owner)
        for entry in removing { try latchRemoval(entry.pairingID) }
        let revoked = try revokedPairings()
        try store.setData(bytes, for: DeviceKeychainAccount.pairedDevices)
        access.observed(list)
        let retained = revoked.intersection(list.devices.map(\.pairingID))
        // An extra latch for an absent pairing is safe. Retry on the next list write.
        if retained != revoked { try? writeRevocations(retained) }
    }
}
