import Foundation

/// Why device traffic stopped. Logged without any account, device or record.
public enum DeviceGateReason: String, Hashable, Sendable {
    /// An account check or the system's account notification started.
    case accountCheck
    /// Another account is signed in, or the list belongs to none of the signed-in one.
    case accountChanged
    /// Signed out, restricted or temporarily unavailable.
    case accountUnavailable
    case authenticationFailure
    /// Device storage failed, or a reset or erase began.
    case storage
    case servicesStopped
}

public enum DeviceGateChange: Hashable, Sendable {
    case closed(DeviceGateReason)
    case reopened
}

/// The shared authority for one platform's storage, account and paired devices.
/// A traffic epoch changes on either kind of invalidation. The storage epoch
/// also identifies registries, which survive an account change but never a reset.
public final class DeviceUpgradeAccess: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var enabled = false
    private var accountName: String?
    private var epoch: UInt64 = 0
    private var storage: UInt64 = 0
    private var check: UInt64 = 0
    private var pairings: [DeviceID: PairingID] = [:]
    private var removed = Set<PairingID>()
    private var pairingRevision: UInt64 = 0
    let pairingUndoWindows = PairingUndoWindows()
    private let revokeApprovers: @Sendable (PairingID?) -> Void
    private var authenticationFailureHandler: (@Sendable (UInt64) -> Void)?
    private var gateObserver: (@Sendable (DeviceGateChange) -> Void)?
    private var syncTrafficStop: (owner: ObjectIdentifier, stop: @Sendable () -> Void)?

    public init(revokeApprovers: @escaping @Sendable (PairingID?) -> Void = { _ in }) {
        self.revokeApprovers = revokeApprovers
    }

    public func serialized<T>(_ body: () throws -> T) rethrows -> T { try lock.withLock(body) }
    public var generation: UInt64 { serialized { epoch } }
    var verifiedAccount: String? { serialized { enabled ? accountName : nil } }
    /// Whether `account` is the one signed in; nil while traffic is closed, so that nobody knows.
    public func isVerified(account: String) -> Bool? { verifiedAccount.map { $0 == account } }
    public var storageGeneration: UInt64 { serialized { storage } }
    public var revokedPairings: Set<PairingID> { serialized { removed } }
    public func isRevoked(_ id: PairingID) -> Bool { serialized { removed.contains(id) } }

    /// Called under the storage writer's lock after verifying the stored list.
    public func observed(_ list: PairedDeviceList, owner: DeviceCard? = nil) {
        serialized {
            if let owner { pairingUndoWindows.observed(list, owner: owner) }
            pairings.removeAll(keepingCapacity: true)
            for entry in list.devices { pairings[entry.deviceID] = entry.pairingID }
        }
    }

    func revokePeer(_ device: DeviceID, latch: (PairingID) throws -> Void) rethrows {
        try serialized {
            if let id = pairings[device] {
                try latch(id)
                revoke(id)
            }
        }
    }

    /// A pairing no entry holds any more (a list refuses a kept unpair notice under a listed pairing ID),
    /// whose notice a new process sends. Marking it removed takes no current trust away, so it neither
    /// changes the pairing revision that inbox batches check nor touches approvers.
    func markRemoved(_ id: PairingID) {
        serialized { _ = removed.insert(id) }
    }

    public func revoke(_ id: PairingID) {
        serialized {
            if removed.insert(id).inserted {
                pairingRevision &+= 1
                revokeApprovers(id)
            }
        }
    }

    public func invalidateAccount(_ reason: DeviceGateReason = .accountCheck) {
        serialized {
            suspendTraffic(reason)
            check &+= 1
        }
    }

    private func suspendTraffic(_ reason: DeviceGateReason) {
        revokeApprovers(nil)
        if enabled { report(closed: reason) }
        enabled = false
        accountName = nil
        epoch &+= 1
    }

    /// Reports each time traffic closes or reopens, under the gate's lock; keep it brief.
    public func onGateChange(_ observer: @escaping @Sendable (DeviceGateChange) -> Void) {
        serialized { gateObserver = observer }
    }

    /// What cancels the sync transport's calls when traffic closes, called under the gate's lock. There is one transport at a
    /// time, so it takes the place of any other.
    public func onSyncTrafficStop(for owner: AnyObject, _ stop: @escaping @Sendable () -> Void) {
        serialized { syncTrafficStop = (ObjectIdentifier(owner), stop) }
    }

    /// `owner` has stopped. If another one has the place by now, it keeps it.
    public func endSyncTrafficStop(for owner: AnyObject) {
        serialized { if syncTrafficStop?.owner == ObjectIdentifier(owner) { syncTrafficStop = nil } }
    }

    private func report(closed reason: DeviceGateReason) {
        gateObserver?(.closed(reason))
        syncTrafficStop?.stop()
    }

    /// The account probe itself will report the answer. Keep its ticket valid
    /// while closing the traffic it was checking at the first authentication error.
    public func accountProbeFailure(for ticket: UInt64) -> @Sendable () -> Void {
        let originalEpoch = generation
        return { self.serialized {
            guard self.check == ticket, self.epoch == originalEpoch, self.enabled else { return }
            self.suspendTraffic(.authenticationFailure)
        } }
    }

    public func onAuthenticationFailure(_ handler: @escaping @Sendable (UInt64) -> Void) {
        serialized { authenticationFailureHandler = handler }
    }

    func reportAuthenticationFailure(in failedEpoch: UInt64) {
        serialized {
            guard epoch == failedEpoch else { return }
            invalidateAccount(.authenticationFailure)
            authenticationFailureHandler?(epoch)
        }
    }

    public func invalidateStorage(discardPairingSessions: Bool = false) {
        serialized {
            if discardPairingSessions { pairingUndoWindows.remove { _ in true } }
            storage &+= 1
            invalidateAccount(.storage)
        }
    }

    public func beginRecheck() -> UInt64 {
        serialized {
            check &+= 1
            return check
        }
    }

    public func isCurrentCheck(_ ticket: UInt64) -> Bool { serialized { ticket == check } }

    /// Commit the account answer and verify the current identity and list
    /// under the same lock as invalidation and submission.
    @discardableResult
    public func finishRecheck(_ ticket: UInt64, account: String, verify: () throws -> Bool) rethrows -> Bool {
        try serialized {
            guard ticket == check else { return false }
            do {
                if enabled, accountName != account {
                    revokeApprovers(nil)
                    report(closed: .accountChanged)
                    epoch &+= 1
                    enabled = false
                }
                let verified = try verify()
                guard ticket == check else { return false }
                if verified {
                    if !enabled {
                        epoch &+= 1
                        gateObserver?(.reopened)
                    }
                    enabled = true
                    accountName = account
                } else {
                    invalidateAccount(.accountChanged)
                }
                return verified
            } catch {
                if ticket == check { invalidateStorage() }
                throw error
            }
        }
    }

    public func token() throws -> UInt64 {
        try serialized {
            guard enabled else { throw DeviceMessageRefusal.bindingMismatch }
            return epoch
        }
    }

    public func permit(for pairing: PairingID? = nil, verifyStorage: @escaping @Sendable () throws -> Bool = { true }) throws -> DeviceSendPermit {
        try serialized {
            let permit = DeviceSendPermit(access: self, epoch: try token(), pairing: pairing, verifyStorage: verifyStorage)
            try permit.checked {}
            return permit
        }
    }

    /// A permit for work that was persisted with `account`, for example before a relaunch. Refused while another account, or
    /// none, is verified. A later change of the account ends it like any other.
    public func permit(boundTo account: String) throws -> DeviceSendPermit {
        try serialized {
            guard enabled, accountName == account else { throw DeviceMessageRefusal.bindingMismatch }
            return try permit()
        }
    }

    /// Inbox deletions can cover several peers and malformed records without a sender.
    func inboxPermit(for caller: DeviceSendPermit?) throws -> DeviceSendPermit {
        try serialized {
            let epoch = try token()
            if let caller {
                guard caller.belongs(to: self) else { throw DeviceMessageRefusal.bindingMismatch }
                try caller.checked {}
            }
            let revision = pairingRevision
            return DeviceSendPermit(access: self, epoch: epoch) { self.pairingRevision == revision }
        }
    }

    /// A reset may clean up only its retired device's inbox after verifying
    /// the account and the completed local deletion. It never opens traffic.
    public func removalPermit(for device: DeviceID, check ticket: UInt64, erased: @escaping @Sendable () throws -> Bool) throws -> DeviceSendPermit {
        try serialized {
            guard check == ticket, try erased() else { throw DeviceMessageRefusal.bindingMismatch }
            return DeviceSendPermit(access: self, epoch: epoch, retiredDevice: device) {
                guard self.isCurrentCheck(ticket) else { return false }
                return try erased()
            }
        }
    }

    func checked<T>(_ token: UInt64, _ body: () throws -> T) throws -> T {
        try serialized {
            guard enabled, token == epoch else { throw DeviceMessageRefusal.bindingMismatch }
            return try body()
        }
    }
}
