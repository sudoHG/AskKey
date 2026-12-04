import Foundation

/// Shared with the registry while the messenger yields for a list write.
/// Cancellation and the write decide their order under the same account lock.
final class PairingCommit: @unchecked Sendable {
    private let access: DeviceUpgradeAccess
    private let account: String
    private let storage: UInt64
    private var cancelled = false
    private var written = false

    init(permit: DeviceSendPermit) throws {
        access = permit.access
        (account, storage) = try permit.checked {
            guard let account = permit.access.verifiedAccount else { throw DeviceMessengerError.sessionEnded }
            return (account, permit.access.storageGeneration)
        }
    }

    var isWritten: Bool { access.serialized { written } }

    func cancelBeforeWrite() -> Bool {
        access.serialized {
            guard !written else { return false }
            cancelled = true
            return true
        }
    }

    func write(_ body: () throws -> Void) throws {
        try access.serialized {
            guard !cancelled, !written else { throw DeviceMessengerError.sessionEnded }
            try body()
            written = true
        }
    }

    func allowsUndo(with permit: DeviceSendPermit) -> Bool {
        access.serialized {
            written && permit.belongs(to: access) && permit.isValid
                && access.verifiedAccount == account && access.storageGeneration == storage
        }
    }
}

/// Replacement messengers for the same local identity share only undo
/// records. Each record is still bound to its original account and storage.
final class PairingUndoWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [PairingSession] = []

    func remember(_ session: PairingSession) { lock.withLock { sessions.append(session) } }

    func remove(where predicate: (PairingSession) -> Bool) {
        lock.withLock { sessions.removeAll(where: predicate) }
    }

    func live(at now: Date, permit: DeviceSendPermit) -> [PairingSession] {
        let snapshot = lock.withLock { sessions }
        return snapshot.filter { $0.isOpen(at: now) && $0.commit?.allowsUndo(with: permit) == true }
    }
}
