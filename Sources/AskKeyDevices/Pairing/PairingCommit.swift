import Foundation

/// Shared with the registry while the messenger yields for a list write.
/// Cancellation and the write decide their order under the same account lock.
final class PairingCommit: @unchecked Sendable {
    private enum State {
        case pending, cancelled, uncertain, published
        /// A read resolved the write. Reopening can still fail before the account check finishes.
        case recovered
    }

    private let access: DeviceUpgradeAccess
    let account: String
    private var storage: UInt64
    private var state = State.pending

    init(permit: DeviceSendPermit) throws {
        access = permit.access
        (account, storage) = try permit.checked {
            guard let account = permit.access.verifiedAccount else { throw DeviceMessengerError.sessionEnded }
            return (account, permit.access.storageGeneration)
        }
    }

    var isWritten: Bool { access.serialized { state == .published || state == .recovered } }
    var needsUndoSnapshot: Bool { access.serialized { state != .pending && state != .cancelled } }

    func cancelBeforeWrite() -> Bool {
        access.serialized {
            guard state == .pending || state == .cancelled else { return false }
            state = .cancelled
            return true
        }
    }

    func write(_ body: () throws -> Void, published: () throws -> Bool) throws {
        try access.serialized {
            guard state == .pending else { throw DeviceMessengerError.sessionEnded }
            do { try body() }
            catch {
                guard storage == access.storageGeneration, let installed = try? published() else {
                    state = .uncertain
                    if storage == access.storageGeneration { access.invalidateStorage() }
                    throw error
                }
                guard installed else { throw error }
            }
            state = .published
        }
    }

    func resolvePublication(installed: Bool) {
        access.serialized {
            guard state == .uncertain || state == .recovered else { return }
            state = installed ? .recovered : .cancelled
            storage = access.storageGeneration
        }
    }

    func allowsUndo(with permit: DeviceSendPermit) -> Bool {
        access.serialized {
            guard state == .published || state == .recovered, permit.belongs(to: access), permit.isValid,
                  access.verifiedAccount == account, access.storageGeneration == storage else { return false }
            state = .published
            return true
        }
    }
}

/// Replacement messengers for the same local identity share only undo
/// records. Each record is still bound to its original account and storage.
final class PairingUndoWindows: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [PairingSession] = []

    /// Called only with a list authenticated for this installed owner.
    func observed(_ list: PairedDeviceList, owner: DeviceCard) {
        let snapshot = lock.withLock { sessions }
        for session in snapshot where session.ownCard == owner {
            guard let commit = session.commit, let peer = session.peer, list.listAccount == commit.account else { continue }
            let stored = list.device(peer.card.deviceID)
            commit.resolvePublication(installed: stored?.card == peer.card && stored?.pairingID == session.pairingID)
        }
    }

    func remember(_ session: PairingSession) { lock.withLock { sessions.append(session) } }

    func remove(where predicate: (PairingSession) -> Bool) {
        lock.withLock { sessions.removeAll(where: predicate) }
    }

    func live(at now: Date, permit: DeviceSendPermit, owner: DeviceCard?) -> [PairingSession] {
        let snapshot = lock.withLock { sessions }
        return snapshot.filter { $0.ownCard == owner && $0.isOpen(at: now) && $0.commit?.allowsUndo(with: permit) == true }
    }
}
