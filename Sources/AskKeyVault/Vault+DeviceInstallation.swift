import AskKeyDevices
import CryptoKit
import Foundation

extension Vault {
    func revokeDeviceIdentity() {
        deviceState.endEpoch()
    }

    /// Also the resumed reset's path: the device items, both sync Keychain
    /// values among them, then this Mac's sync envelopes and engine state.
    func finishDeviceReset(keys: AppKeyStore, pendingInbox: DeviceID?) throws {
        try deleteDeviceItems(from: keys)
        try deleteSyncIdentityState()
        try removeDeviceInboxStateFile()
        if pendingInbox == nil { try keys.deleteDeviceItem(.resetIntent) }
    }

    func resetID(in intent: Data, key: SymmetricKey) throws -> DeviceID? {
        let bytes = try DeviceKeyBlobAuthentication.open(intent, account: .resetIntent, using: key)
        if bytes == Data([2]) { return nil }
        guard bytes.first == 2, let id = DeviceID(rawValue: Data(bytes.dropFirst())) else {
            throw DeviceStorageError.identityRefused
        }
        return id
    }

    /// Called by the device coordinator before opening services after a restart.
    package func resumeDeviceReset() throws -> DeviceID? {
        try withResetStorage {
            let keys = try policyKeyStore()
            guard let intent = try keys.loadDeviceItem(.resetIntent) else { return nil }
            let id = try resetID(in: intent, key: requireKey())
            revokeDeviceIdentity()
            try finishDeviceReset(keys: keys, pendingInbox: id)
            return id
        }
    }

    package func deviceItemsWereErased() throws -> Bool {
        try withResetStorage {
            let keys = try appKeyStore()
            return try DeviceKeychainAccount.allCases.filter { $0 != .resetIntent }
                .allSatisfy { try keys.loadDeviceItem($0) == nil }
        }
    }

    package func finishInboxRemoval(for id: DeviceID) throws {
        try withResetStorage {
            let keys = try policyKeyStore()
            if let intent = try keys.loadDeviceItem(.resetIntent), try resetID(in: intent, key: requireKey()) == id {
                try keys.deleteDeviceItem(.resetIntent)
            }
        }
    }

    private func withResetStorage<T>(_ body: () throws -> T) throws -> T {
        try deviceState.withLock {
            do { return try body() }
            catch { revokeDeviceIdentity(); throw error }
        }
    }

    func identityItem(keys: AppKeyStore, key: SymmetricKey) throws -> DeviceIdentityItem? {
        guard let raw = try keys.loadDeviceItem(.identityV2) else { return nil }
        let bytes = try DeviceKeyBlobAuthentication.open(raw, account: .identityV2, using: key)
        guard let item = try? DeviceIdentityItem(bytes: bytes), item.blobs.hybrid?.card.platform == .macOS else {
            throw DeviceStorageError.identityRefused
        }
        return item
    }

    public func storedDeviceIdentityKeyBlobs(
        upgrade: ((DeviceIdentityKeyBlobs) throws -> DeviceIdentityKeyBlobs)? = nil,
        verify: ((DeviceIdentityKeyBlobs) throws -> Void)? = nil
    ) throws -> DeviceIdentityKeyBlobs? {
        try withDeviceStorage { keys in
            let key = try requireKey()
            if let item = try identityItem(keys: keys, key: key) {
                try verify?(item.blobs)
                return try finishInstallation(item, keys: keys, key: key)
            }
            let old = try Self.deviceKeyAccounts.map { try keys.loadDeviceItem($0) }
            if old.allSatisfy({ $0 == nil }) {
                guard try keys.loadDeviceItem(.pairedDevices) == nil else { throw DeviceStorageError.incompleteIdentity }
                return nil
            }
            let handles = try zip(old, Self.deviceKeyAccounts).map { item, account -> Data in
                guard let item else { throw DeviceStorageError.incompleteIdentity }
                return try DeviceKeyBlobAuthentication.open(item, account: account, using: key)
            }
            guard let upgrade else { throw DeviceStorageError.incompleteIdentity }
            let legacy = DeviceIdentityKeyBlobs(message: handles[0], agreement: handles[1], approval: handles[2])
            let source = try keys.loadDeviceItem(.pairedDevices)
            if let source { _ = try PairedDeviceListAuthentication.open(source, using: key) }
            let blobs = try upgrade(legacy)
            guard blobs.message == legacy.message, blobs.agreement == legacy.agreement, blobs.approval == legacy.approval
            else { throw DeviceStorageError.identityRefused }
            return try install(blobs, source: source, migrating: true, keys: keys, key: key, verify: verify)
        }
    }

    @discardableResult
    public func saveDeviceIdentityKeyBlobs(_ blobs: DeviceIdentityKeyBlobs,
                                         verify: ((DeviceIdentityKeyBlobs) throws -> Void)? = nil) throws -> DeviceIdentityKeyBlobs {
        try requireManagementSession()
        return try withDeviceStorage { keys in
            for account in DeviceKeychainAccount.allCases where try keys.loadDeviceItem(account) != nil {
                throw DeviceStorageError.identityExists
            }
            return try install(blobs, source: nil, keys: keys, key: requireKey(), verify: verify)
        }
    }

    private func install(_ blobs: DeviceIdentityKeyBlobs, source: Data?, migrating: Bool = false, keys: AppKeyStore, key: SymmetricKey,
                         verify: ((DeviceIdentityKeyBlobs) throws -> Void)?) throws -> DeviceIdentityKeyBlobs {
        let item = try DeviceIdentityItem(blobs: blobs, installed: false,
                                          importSource: source.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32))
        do {
            try keys.addDeviceItem(DeviceKeyBlobAuthentication.seal(item.bytes, account: .identityV2, using: key), account: .identityV2)
        } catch {
            guard let winner = try identityItem(keys: keys, key: key) else { throw error }
            if migrating {
                guard winner.blobs.message == blobs.message, winner.blobs.agreement == blobs.agreement,
                      winner.blobs.approval == blobs.approval else { throw DeviceStorageError.identityRefused }
            }
            guard let verify else { throw error }
            try verify(winner.blobs)
            return try finishInstallation(winner, keys: keys, key: key)
        }
        guard let saved = try identityItem(keys: keys, key: key), saved.bytes == item.bytes else {
            throw DeviceStorageError.identityRefused
        }
        try verify?(saved.blobs)
        return try finishInstallation(saved, keys: keys, key: key)
    }

    private func finishInstallation(_ item: DeviceIdentityItem, keys: AppKeyStore, key: SymmetricKey) throws -> DeviceIdentityKeyBlobs {
        guard let owner = item.blobs.hybrid?.card else { throw DeviceStorageError.identityRefused }
        let cache = item.installed ? (try? readDeviceInboxState()) ?? DeviceInboxState() : try readDeviceInboxState()
        try installDeviceList(for: item, owner: owner, legacyAccount: cache.listAccount, keys: keys, key: key)
        try discardLegacyInboxMetadata(cache, installing: !item.installed)
        if !item.installed {
            let active = try DeviceIdentityItem(blobs: item.blobs, installed: true, importSource: Data(count: 32))
            try replaceDeviceItem(DeviceKeyBlobAuthentication.seal(active.bytes, account: .identityV2, using: key),
                                  account: .identityV2, keys: keys, key: key)
        }
        _ = try storedPairedDevices(keys: keys, vaultKey: key)
        for account in Self.deviceKeyAccounts where try keys.loadDeviceItem(account) != nil { try keys.deleteDeviceItem(account) }
        return item.blobs
    }

    private func installDeviceList(for item: DeviceIdentityItem, owner: DeviceCard, legacyAccount: String?,
                                   keys: AppKeyStore, key: SymmetricKey) throws {
        let raw = try keys.loadDeviceItem(.pairedDevices)
        if let raw, (try? PairedDeviceListAuthentication.open(raw, owner: owner, using: key)) != nil { return }
        guard !item.installed, (raw.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32)) == item.importSource
        else { throw DeviceStorageError.listRefused }
        var list = try raw.map { try PairedDeviceListAuthentication.open($0, using: key) } ?? PairedDeviceList()
        if raw != nil, let legacyAccount, PairedDeviceList.validAccount(legacyAccount) { list.listAccount = legacyAccount }
        try replaceDeviceList(list, keys: keys, key: key)
    }

    func replaceDeviceList(_ list: PairedDeviceList, keys: AppKeyStore, key: SymmetricKey, pairing: Bool = false,
                           beforeWrite: () -> Void = {}, onPairingPublication: () -> Void = {}) throws {
        guard let owner = try identityItem(keys: keys, key: key)?.blobs.hybrid?.card else { throw DeviceStorageError.identityRefused }
        let raw = try PairedDeviceListAuthentication.seal(list, owner: owner, using: key)
        _ = try PairedDeviceListAuthentication.open(raw, owner: owner, using: key)
        beforeWrite()
        if pairing {
            guard let old = try keys.loadDeviceItem(.pairedDevices) else { throw DeviceStorageError.listRefused }
            _ = try PairedDeviceListAuthentication.open(old, owner: owner, using: key)
            let intent = writeIntent(header: Data([2, 3, 1]) + SHA256.hash(data: raw), item: old, key: key)
            try keys.addDeviceItem(intent, account: .writeIntent)
            guard try keys.loadDeviceItem(.writeIntent) == intent else { throw DeviceStorageError.listRefused }
            do { try keys.saveDeviceItem(raw, account: .pairedDevices, onPublication: onPairingPublication) }
            catch {
                // The add may have succeeded before its verification failed.
                guard try keys.loadDeviceItem(.pairedDevices) == raw else { throw error }
            }
            // Publication succeeded. A later read can finish journal cleanup.
            try? keys.deleteDeviceItem(.writeIntent)
        } else {
            try replaceDeviceItem(raw, account: .pairedDevices, keys: keys, key: key)
        }
    }

    private func writeIntent(header: Data, item: Data, key: SymmetricKey) -> Data {
        var bytes = header
        withUnsafeBytes(of: UInt32(item.count).bigEndian) { bytes.append(contentsOf: $0) }
        bytes += item
        return DeviceKeyBlobAuthentication.seal(bytes, account: .writeIntent, using: key)
    }

    /// Journals the replacement first, so a crash between the Keychain's delete
    /// and add is finished by `recoverDeviceIntent` on the next access.
    func replaceDeviceItem(_ raw: Data, account: DeviceKeychainAccount, keys: AppKeyStore, key: SymmetricKey) throws {
        let old = try keys.loadDeviceItem(account)
        guard raw.count <= account.maximumItemSize else { throw DeviceStorageError.identityRefused }
        var intent = Data([2, account == .identityV2 ? 1 : account == .syncWriterMark ? 4 : 2, old == nil ? 0 : 1])
        intent += old.map { Data(SHA256.hash(data: $0)) } ?? Data(count: 32)
        let sealed = writeIntent(header: intent, item: raw, key: key)
        try keys.addDeviceItem(sealed, account: .writeIntent)
        guard try keys.loadDeviceItem(.writeIntent) == sealed else { throw DeviceStorageError.identityRefused }
        try recoverDeviceIntent(sealed, keys: keys, key: key)
    }

    func recoverDeviceIntent(_ intent: Data, keys: AppKeyStore, key: SymmetricKey) throws {
        let body = try DeviceKeyBlobAuthentication.open(intent, account: .writeIntent, using: key)
        guard body.count >= 39, body[0] == 2, (1...4).contains(body[1]), body[2] <= 1 else {
            throw DeviceStorageError.identityRefused
        }
        let target: DeviceKeychainAccount = body[1] == 1 ? .identityV2 : body[1] == 4 ? .syncWriterMark : .pairedDevices
        let hash = Data(body[3..<35])
        let count = body[35..<39].reduce(0) { $0 << 8 | Int($1) }
        guard count <= target.maximumItemSize, count == body.count - 39, body[2] != 0 || hash == Data(count: 32)
        else { throw DeviceStorageError.identityRefused }
        let raw = Data(body.dropFirst(39))
        let current = try keys.loadDeviceItem(target)
        if body[1] == 3 {
            guard body[2] == 1, let owner = try identityItem(keys: keys, key: key)?.blobs.hybrid?.card
            else { throw DeviceStorageError.identityRefused }
            _ = try PairedDeviceListAuthentication.open(raw, owner: owner, using: key)
            if let current {
                guard current == raw || Data(SHA256.hash(data: current)) == hash else { throw DeviceStorageError.listRefused }
                _ = try PairedDeviceListAuthentication.open(current, owner: owner, using: key)
            } else {
                try keys.addDeviceItem(raw, account: target)
                guard try keys.loadDeviceItem(target) == raw else { throw DeviceStorageError.listRefused }
            }
            try? keys.deleteDeviceItem(.writeIntent)
            return
        }
        if target == .identityV2 {
            let item = try DeviceIdentityItem(bytes: DeviceKeyBlobAuthentication.open(raw, account: target, using: key))
            guard item.installed, let owner = item.blobs.hybrid?.card, owner.platform == .macOS,
                  let list = try keys.loadDeviceItem(.pairedDevices) else { throw DeviceStorageError.identityRefused }
            _ = try PairedDeviceListAuthentication.open(list, owner: owner, using: key)
            if current != raw, let before = try identityItem(keys: keys, key: key) {
                guard !before.installed, before.blobs == item.blobs else { throw DeviceStorageError.identityRefused }
            }
        } else if target == .syncWriterMark {
            _ = try SyncWriterMark(item: raw, key: key)
        } else {
            guard let owner = try identityItem(keys: keys, key: key)?.blobs.hybrid?.card else { throw DeviceStorageError.identityRefused }
            _ = try PairedDeviceListAuthentication.open(raw, owner: owner, using: key)
        }
        if current != raw {
            if let current {
                guard body[2] == 1, Data(SHA256.hash(data: current)) == hash else { throw DeviceStorageError.identityRefused }
            }
            try keys.saveDeviceItem(raw, account: target)
        }
        guard try keys.loadDeviceItem(target) == raw else { throw DeviceStorageError.identityRefused }
        try keys.deleteDeviceItem(.writeIntent)
    }
}
