import AskKeyDevices
import CryptoKit
import Foundation

/// Use Allow from other Macs as read from `sync-allow-remote`. Only `.on` is on;
/// every other value reads as off, and Devices says which.
package enum SyncAllowRemoteValue: Equatable, Sendable {
    case on, off
    case missing
    /// The value failed its authentication or format check.
    case refused
    case otherLibrary

    package var isOn: Bool { self == .on }
}

/// The writer counter's high-water mark from `sync-writer-mark`.
package struct SyncWriterMark: Equatable, Sendable {
    package let deviceID: DeviceID
    package let mark: UInt64

    package init(deviceID: DeviceID, mark: UInt64) {
        self.deviceID = deviceID
        self.mark = mark
    }

    /// Opens the item `01 ‖ deviceID[16] ‖ mark[8]` under its account's authentication.
    init(item: Data, key: SymmetricKey) throws {
        guard let bytes = try? DeviceKeyBlobAuthentication.open(item, account: .syncWriterMark, using: key),
              bytes.count == 25, bytes.first == 1, let deviceID = DeviceID(rawValue: Data(bytes[1..<17])) else {
            throw SyncStorageError.keychainValueRefused
        }
        self.init(deviceID: deviceID, mark: bytes[17...].reduce(0) { $0 << 8 | UInt64($1) })
    }

    func item(key: SymmetricKey) -> Data {
        var bytes = Data([1]) + deviceID.rawValue
        withUnsafeBytes(of: mark.bigEndian) { bytes.append(contentsOf: $0) }
        return DeviceKeyBlobAuthentication.seal(bytes, account: .syncWriterMark, using: key)
    }
}

/// The two sync Keychain values (credential-sync spec → Local storage): device
/// items under the App service with the pinned App-only access, each sealed with
/// the account-bound `DeviceKeyBlobAuthentication`. A value is written before the
/// SQLite commit that relies on it, so a failure leaves the stricter state: call
/// these before opening that transaction, never inside it, because they take the
/// device lock, which an identity reset holds while it writes the sync tables.
/// Identity reset and local erase delete both with every device item.
extension Vault {
    package func syncAllowRemote(libraryID: SyncID) throws -> SyncAllowRemoteValue {
        try withSyncKeychain { keys, key in
            guard let item = try keys.loadDeviceItem(.syncAllowRemote) else { return .missing }
            guard let bytes = try? DeviceKeyBlobAuthentication.open(item, account: .syncAllowRemote, using: key),
                  bytes.count == 18, bytes.first == 1, bytes.last.map({ $0 <= 1 }) == true else { return .refused }
            guard bytes[1..<17] == libraryID.rawValue else { return .otherLibrary }
            return bytes.last == 1 ? .on : .off
        }
    }

    /// Every new binding writes this, on unless the person turned it off in that flow.
    package func saveSyncAllowRemote(_ isOn: Bool, libraryID: SyncID) throws {
        try withSyncKeychain { keys, key in
            let bytes = Data([1]) + libraryID.rawValue + Data([isOn ? 1 : 0])
            try keys.saveDeviceItem(DeviceKeyBlobAuthentication.seal(bytes, account: .syncAllowRemote, using: key),
                                    account: .syncAllowRemote)
        }
    }

    /// Nil when missing; a value that fails its checks is refused, never read as zero.
    package func syncWriterMark() throws -> SyncWriterMark? {
        try withSyncKeychain { keys, key in
            try keys.loadDeviceItem(.syncWriterMark).map { try SyncWriterMark(item: $0, key: key) }
        }
    }

    /// Raises the mark. The replacement goes through the device write journal,
    /// so an interruption leaves the old mark or, once recovered, the new one.
    /// A lower mark for the same device, or a stored value that is refused, is
    /// never overwritten.
    package func saveSyncWriterMark(_ value: SyncWriterMark) throws {
        try withSyncKeychain { keys, key in
            if let current = try keys.loadDeviceItem(.syncWriterMark).map({ try SyncWriterMark(item: $0, key: key) }),
               current.deviceID == value.deviceID {
                guard value.mark >= current.mark else { throw SyncStorageError.writerMarkRegression }
                if value.mark == current.mark { return }
            }
            try replaceDeviceItem(value.item(key: key), account: .syncWriterMark, keys: keys, key: key)
        }
    }

    /// Deletes a mark that does not open, which nothing else ever replaces, and leaves any other.
    func deleteRefusedSyncWriterMark() throws {
        try withSyncKeychain { keys, key in
            guard let item = try keys.loadDeviceItem(.syncWriterMark), (try? SyncWriterMark(item: item, key: key)) == nil else { return }
            try keys.deleteDeviceItem(.syncWriterMark)
        }
    }

    /// Under the device lock, refused while an erase or an identity reset is
    /// pending: both delete these values, and nothing may write them back.
    /// A journaled device write left by an interruption is finished first.
    private func withSyncKeychain<T>(_ body: (AppKeyStore, SymmetricKey) throws -> T) throws -> T {
        try deviceState.withLock {
            guard !FileManager.default.fileExists(atPath: localEraseJournalURL.path) else {
                throw DeviceStorageError.eraseInProgress
            }
            let keys = try policyKeyStore(), key = try requireKey()
            guard try keys.loadDeviceItem(.resetIntent) == nil else { throw DeviceStorageError.servicesStopped }
            if let intent = try keys.loadDeviceItem(.writeIntent) { try recoverDeviceIntent(intent, keys: keys, key: key) }
            return try body(keys, key)
        }
    }
}
