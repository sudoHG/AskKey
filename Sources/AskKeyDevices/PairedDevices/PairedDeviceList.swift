import Foundation

/// The outcome of the last delivery check this device sent to a peer.
public enum DeliveryCheckResult: Hashable, Sendable {
    case pending(sentAt: Date)
    case replied(at: Date)
    /// The check's 10-minute lifetime passed without a reply.
    case noReply(sentAt: Date)

    /// The same result with its time in whole seconds, as the list stores it.
    var wholeSeconds: DeliveryCheckResult {
        switch self {
        case .pending(let date): return .pending(sentAt: UnixTime.date(UnixTime.seconds(date)))
        case .replied(let date): return .replied(at: UnixTime.date(UnixTime.seconds(date)))
        case .noReply(let date): return .noReply(sentAt: UnixTime.date(UnixTime.seconds(date)))
        }
    }
}

/// One entry of the paired-device list (ADR 0013 → Paired-device list).
public struct PairedDevice: Hashable, Sendable {
    public internal(set) var card: DeviceCard
    public let pairingID: PairingID
    /// The local display name, cleaned like every display name.
    public internal(set) var displayName: String
    public let pairedAt: Date
    /// Nil until the first delivery check between the two devices succeeds.
    public internal(set) var lastReachedAt: Date?
    public internal(set) var lastDeliveryCheck: DeliveryCheckResult?
    /// Older stored pending checks have only their send time.
    var pendingCheckID: MessageID?
    /// The approval flag (ADR 0014 → Approvers). On a Mac: this iPhone may
    /// decide its requests. On an iPhone: it accepts requests from this Mac.
    /// The initializer leaves it off. A pairing session sets it in the entry
    /// it adds when the initiator's card says macOS and the responder's says
    /// iOS, and it never changes for the life of the entry: the Mac's Vault
    /// refuses any change to a stored entry's flag.
    public internal(set) var isApprover = false
    public internal(set) var phase: UpgradePhase
    public var activeApprover: Bool { phase == .active && card.isHybrid && isApprover }
    var transaction: UpgradeTransaction?
    var receipt: Data?
    var acknowledgement: DeviceEnvelope?
    var acknowledgementPending = false

    func owesAcknowledgement(on local: DevicePlatform) -> Bool {
        // An older active iPhone entry can have a receipt and no saved envelope.
        local == .iOS && phase == .active && receipt != nil && (acknowledgementPending || acknowledgement == nil)
    }

    var pinnedKeys: Set<Data> {
        if let transaction, let candidate = try? DeviceCard(bytes: transaction.candidate) {
            return card.compressedPublicKeys.union(candidate.compressedPublicKeys)
        }
        return card.compressedPublicKeys
    }

    var usesCandidateForUnpair: Bool { phase == .ready || phase == .committing }

    func unpairCard() throws -> DeviceCard {
        if usesCandidateForUnpair, let transaction { return try DeviceCard(bytes: transaction.candidate) }
        return card
    }

    /// The card a removal seals its unpair notice to, or nil when the peer cannot open one because its
    /// pairing never finished the upgrade (only a committing Mac already holds the phone's new card).
    var unpairNoticeCard: DeviceCard? {
        guard card.isHybrid || phase == .committing else { return nil }
        return try? unpairCard()
    }
    var legacyPublication: DeviceEnvelope?

    public func sameProtocolState(as other: PairedDevice) -> Bool {
        card == other.card && phase == other.phase && transaction == other.transaction && receipt == other.receipt
            && legacyPublication == other.legacyPublication && acknowledgement == other.acknowledgement
            && acknowledgementPending == other.acknowledgementPending
    }

    public init(card: DeviceCard, pairingID: PairingID, displayName: String, pairedAt: Date,
                lastReachedAt: Date? = nil, lastDeliveryCheck: DeliveryCheckResult? = nil) {
        self.card = card
        phase = card.isHybrid ? .active : .legacy
        self.pairingID = pairingID
        self.displayName = DeviceDisplayName.clean(displayName)
        self.pairedAt = UnixTime.date(UnixTime.seconds(pairedAt))
        self.lastReachedAt = lastReachedAt.map { UnixTime.date(UnixTime.seconds($0)) }
        self.lastDeliveryCheck = lastDeliveryCheck?.wholeSeconds
    }

    public var deviceID: DeviceID { card.deviceID }
    /// Self-declared by the peer's card; never presented as verified.
    public var platform: DevicePlatform { card.platform }
    /// False ("not reached yet") until a delivery check between the two
    /// devices succeeds, so a pairing that only one side completed shows.
    public var isReached: Bool { lastReachedAt != nil }
}

/// An unpair notice a removal could not send yet (ADR 0014 → Revocation). It keeps only the card the
/// notice is sealed to, the removed pairing's ID and the end of the notice's lifetime. It is not an
/// entry: nothing reads it as trust, no key conflict counts it, and its pairing stays revoked.
public struct PendingUnpairNotice: Hashable, Sendable {
    public let card: DeviceCard
    public let pairingID: PairingID
    public let expiresAt: Date

    public var deviceID: DeviceID { card.deviceID }
}

/// A list change. Every change but `add` names the pairing ID it was
/// prepared against and is dropped at commit if that entry is gone or has
/// another pairing ID, so a change prepared before a removal or a new
/// pairing cannot bring back or alter the wrong entry.
public enum PairedDeviceChange: Hashable, Sendable {
    /// Adds a device; pairing again with a device already on the list
    /// replaces its entry and pairing ID. The entry is stored as given,
    /// approval flag included: the pairing session that adds it decides the
    /// flag (ADR 0014 → Approvers).
    case add(PairedDevice)
    case rename(DeviceID, pairingID: PairingID, displayName: String)
    case remove(DeviceID, pairingID: PairingID)
    /// `remove` at `at`, keeping an unpair notice for the entry until `forgetUnpairNotice` when its peer
    /// can open one. The notice's lifetime ends 30 days later. Notices expired by then go first; of eight
    /// unexpired ones the oldest gives way.
    case removeNotifying(DeviceID, pairingID: PairingID, at: Date)
    /// The unpair notice for this removed pairing went out, or its lifetime ended.
    case forgetUnpairNotice(PairingID)
    /// The peer was reached: this device received its delivery check.
    case recordReached(DeviceID, pairingID: PairingID, at: Date)
    /// Only the matching pending check can finish. A verified reply to an older
    /// check still records reachability. Only a legacy timeout has no message ID.
    case recordDeliveryCheck(DeviceID, pairingID: PairingID, messageID: MessageID?, result: DeliveryCheckResult)
}

public enum PairedDeviceChangeOutcome: Hashable, Sendable {
    case applied
    /// The entry the change was prepared against is gone or was replaced.
    case dropped
}

public enum PairedDeviceListError: Error, Equatable, Sendable {
    /// The list already holds 8 devices.
    case limitReached
    /// The card reuses a public key of another entry.
    case keyConflict
    /// A serialized list does not decode to a valid list.
    case malformed
}

/// A device's own list of paired devices, its only source of trust. The
/// model stores nothing; `PairedDeviceRegistry` commits changes to a store.
public struct PairedDeviceList: Hashable, Sendable {
    public static let maximumCount = 8

    public private(set) var devices: [PairedDevice]
    /// Unpair notices still owed to removed peers, oldest first, at most `maximumCount`.
    public internal(set) var unpairNotices: [PendingUnpairNotice] = []
    /// The CloudKit user record name that owns these pairings.
    public var listAccount: String?

    public init() {
        devices = []
    }

    /// Binds an empty list to another account. Notices owed under the previous one go: the new
    /// account's database cannot reach those peers.
    public mutating func adopt(account: String) {
        listAccount = account
        unpairNotices = []
    }

    /// The list of these entries, flags included.
    public init(devices: [PairedDevice]) throws {
        self.init()
        for device in devices {
            guard self.device(device.deviceID) == nil else { throw PairedDeviceListError.malformed }
            try insert(device)
        }
    }

    public func device(_ id: DeviceID) -> PairedDevice? {
        devices.first { $0.deviceID == id }
    }

    public func needsUpgradePoll(on platform: DevicePlatform) -> Bool {
        Self.needsUpgradePoll(devices, on: platform)
    }

    public static func needsUpgradePoll(_ devices: [PairedDevice], on platform: DevicePlatform) -> Bool {
        devices.contains { entry in
            entry.platform != platform && (entry.phase != .active || entry.owesAcknowledgement(on: platform))
                && devices.filter { $0.pairingID == entry.pairingID }.count == 1
        }
    }

    /// Applies one change to this value.
    @discardableResult
    public mutating func apply(_ change: PairedDeviceChange) throws -> PairedDeviceChangeOutcome {
        switch change {
        case .add(let device):
            try insert(device)
            return .applied
        case .rename(let id, let pairingID, let name):
            return update(id, pairingID) { $0.displayName = DeviceDisplayName.clean(name) }
        case .remove(let id, let pairingID):
            return remove(id, pairingID, noticeAt: nil)
        case .removeNotifying(let id, let pairingID, let date):
            return remove(id, pairingID, noticeAt: date)
        case .forgetUnpairNotice(let pairingID):
            guard let index = unpairNotices.firstIndex(where: { $0.pairingID == pairingID }) else { return .dropped }
            unpairNotices.remove(at: index)
            return .applied
        case .recordReached(let id, let pairingID, let date):
            return update(id, pairingID) { $0.markReached(date) }
        case .recordDeliveryCheck(let id, let pairingID, let messageID, let unrounded):
            let result = unrounded.wholeSeconds
            guard let current = device(id), current.pairingID == pairingID else { return .dropped }
            if case .noReply(let sentAt) = result {
                guard current.pendingCheckID == messageID, current.lastDeliveryCheck == .pending(sentAt: sentAt) else { return .dropped }
            } else if messageID == nil {
                return .dropped
            }
            return update(id, pairingID) { device in
                switch result {
                case .pending:
                    device.pendingCheckID = messageID
                case .replied(let date):
                    device.markReached(date)
                    guard case .pending = current.lastDeliveryCheck, current.pendingCheckID == messageID else { return }
                    device.pendingCheckID = nil
                case .noReply:
                    device.pendingCheckID = nil
                }
                device.lastDeliveryCheck = result
            }
        }
    }

    /// Adds the entry or replaces the one with its device ID, as it is.
    private mutating func insert(_ device: PairedDevice) throws {
        let others = devices.filter { $0.deviceID != device.deviceID }
        guard others.count < Self.maximumCount else { throw PairedDeviceListError.limitReached }
        let keys = device.pinnedKeys
        guard others.allSatisfy({ $0.pinnedKeys.isDisjoint(with: keys) }) else {
            throw PairedDeviceListError.keyConflict
        }
        if let index = devices.firstIndex(where: { $0.deviceID == device.deviceID }) {
            devices[index] = device
        } else {
            devices.append(device)
        }
        // A new pairing with the same device supersedes a notice for its earlier pairing.
        unpairNotices.removeAll { $0.deviceID == device.deviceID }
    }

    private mutating func remove(_ id: DeviceID, _ pairingID: PairingID, noticeAt date: Date?) -> PairedDeviceChangeOutcome {
        guard let index = devices.firstIndex(where: { $0.deviceID == id && $0.pairingID == pairingID }) else {
            return .dropped
        }
        let entry = devices.remove(at: index)
        if let date, let card = entry.unpairNoticeCard {
            let seconds = UnixTime.seconds(date)
            unpairNotices.removeAll {
                $0.deviceID == card.deviceID || $0.pairingID == pairingID || UnixTime.seconds($0.expiresAt) <= seconds
            }
            unpairNotices.append(PendingUnpairNotice(card: card, pairingID: pairingID,
                                                     expiresAt: UnixTime.date(seconds + Int64(MessageKind.unpairNoticeLifetime))))
            if unpairNotices.count > Self.maximumCount { unpairNotices.removeFirst(unpairNotices.count - Self.maximumCount) }
        }
        return .applied
    }

    /// The entries of this list that `other` no longer holds with the same
    /// pairing ID: removed or replaced by pairing again.
    func entriesRemoved(in other: PairedDeviceList) -> [PairedDevice] {
        devices.filter { entry in
            !other.devices.contains { $0.deviceID == entry.deviceID && $0.pairingID == entry.pairingID }
        }
    }

    private mutating func update(_ id: DeviceID, _ pairingID: PairingID,
                                 _ body: (inout PairedDevice) -> Void) -> PairedDeviceChangeOutcome {
        guard let index = devices.firstIndex(where: { $0.deviceID == id && $0.pairingID == pairingID }) else {
            return .dropped
        }
        body(&devices[index])
        return .applied
    }
}

extension PairedDevice {
    mutating func markReached(_ date: Date) {
        let seconds = UnixTime.date(UnixTime.seconds(date))
        if lastReachedAt.map({ $0 < seconds }) ?? true {
            lastReachedAt = seconds
        }
    }
}

/// Where a device keeps its list. The Mac stores it in an authenticated
/// keychain item (#287), the iPhone in its data protection keychain (#289).
public protocol PairedDeviceListStore: Sendable {
    /// The stored list, or an empty list when none is stored. Throws when a
    /// stored list cannot be read or fails authentication.
    func loadPairedDeviceList() throws -> PairedDeviceList
    func savePairedDeviceList(_ list: PairedDeviceList) throws
    /// Publish removal to a separate notification process before an asynchronous list change.
    func latchRemoval(_ id: PairingID) throws
    func latchPairingUndo(_ peer: PairedDevice, owner: DeviceCard, account: String, record: String) throws
    func resumePairingUndos(owner: DeviceCard, account: String) throws -> [String: PairedDevice]
    func applyVerifiedUpgrade(_ change: VerifiedUpgradeChange) throws
}

public extension PairedDeviceListStore {
    func latchRemoval(_ id: PairingID) throws {}
    func latchPairingUndo(_ peer: PairedDevice, owner: DeviceCard, account: String, record: String) throws {
        try latchRemoval(peer.pairingID)
    }
    func resumePairingUndos(owner: DeviceCard, account: String) throws -> [String: PairedDevice] { [:] }
    func applyVerifiedUpgrade(_ change: VerifiedUpgradeChange) throws {
        try change.commit(to: loadPairedDeviceList(), save: savePairedDeviceList)
    }
}

/// Commits list changes as serialized read-modify-write steps: each change
/// re-reads the stored list, applies itself, and writes the result, with no
/// suspension in between. Use one registry per store.
public actor PairedDeviceRegistry {
    private let store: any PairedDeviceListStore

    public init(store: any PairedDeviceListStore) {
        self.store = store
    }

    nonisolated func latchRemoval(_ id: PairingID) throws { try store.latchRemoval(id) }

    /// The stored list, read without the actor, for checks under the gate lock at submission.
    nonisolated func storedList() throws -> PairedDeviceList { try store.loadPairedDeviceList() }

    /// A delayed peer notice may revoke only the entry it still identifies.
    func revokeStored(_ id: DeviceID, pairingID: PairingID, permit: DeviceSendPermit,
                      undo: (owner: DeviceCard, record: String)? = nil) throws -> Bool {
        try permit.checked {
            guard let peer = try store.loadPairedDeviceList().device(id), peer.pairingID == pairingID else { return false }
            if let undo {
                guard let account = permit.access.verifiedAccount else { throw DeviceMessageRefusal.bindingMismatch }
                try store.latchPairingUndo(peer, owner: undo.owner, account: account, record: undo.record)
            } else { try latchRemoval(pairingID) }
            permit.access.revoke(pairingID)
            return true
        }
    }

    func resumePairingUndos(owner: DeviceCard, permit: DeviceSendPermit) throws -> [String: PairedDevice] {
        try permit.checked {
            guard let account = permit.access.verifiedAccount else { throw DeviceMessageRefusal.bindingMismatch }
            return try store.resumePairingUndos(owner: owner, account: account)
        }
    }

    public func list() throws -> PairedDeviceList {
        try store.loadPairedDeviceList()
    }

    func apply(_ upgrade: VerifiedUpgradeChange) throws {
        try store.applyVerifiedUpgrade(upgrade)
    }

    /// Keep confirmation, the store's own validation and revocation, and the
    /// replacement write in one gate acquisition. An async cleanup hook must
    /// never split revocation from this write.
    func add(_ entry: PairedDevice, permit: DeviceSendPermit, commit: PairingCommit? = nil,
             validateSession: @Sendable () throws -> Void = {}) throws -> PairedDevice? {
        try permit.checked {
            var list = try store.loadPairedDeviceList()
            let previous = list.device(entry.deviceID)
            try list.apply(.add(entry))
            try validateSession()
            if let commit {
                try commit.write({ try store.savePairedDeviceList(list) }, published: { try store.loadPairedDeviceList() == list })
            } else {
                try store.savePairedDeviceList(list)
            }
            guard let previous, previous.pairingID != entry.pairingID else { return nil }
            permit.access.revoke(previous.pairingID)
            return previous
        }
    }

    /// Calls no removal hook. A change that may remove an entry and has to
    /// end the device's authority first goes through
    /// `apply(_:beforeRemoving:)` or `DeviceMessenger`.
    @discardableResult
    public func apply(_ change: PairedDeviceChange, permit: DeviceSendPermit? = nil) throws -> PairedDeviceChangeOutcome {
        var list = try store.loadPairedDeviceList()
        let outcome = try list.apply(change)
        if outcome == .applied {
            try save(list, permit: permit)
        }
        return outcome
    }

    /// A permitted replacement validates and commits before yielding to cleanup.
    /// For other changes, calls `hook` before removing an entry.
    /// After the hooks it reads the list again; it writes
    /// only once every entry the write removes has been passed to `hook`,
    /// with no suspension between that read and the write. A hook call does
    /// not prove the removal: the write may still fail or be dropped, and
    /// concurrent changes can pass the same entry twice.
    @discardableResult
    public func apply(_ change: PairedDeviceChange, permit: DeviceSendPermit? = nil,
                      beforeRemoving hook: @Sendable (PairedDevice) async throws -> Void) async throws -> PairedDeviceChangeOutcome {
        if case .add(let entry) = change, let permit {
            if let previous = try add(entry, permit: permit) { try await hook(previous) }
            return .applied
        }
        var announced: Set<RemovedEntry> = []
        while true {
            try permit?.checked {}
            let stored = try store.loadPairedDeviceList()
            var list = stored
            let outcome = try list.apply(change)
            let removed = outcome == .applied ? stored.entriesRemoved(in: list) : []
            let unannounced = removed.filter { !announced.contains(RemovedEntry($0)) }
            guard unannounced.isEmpty else {
                for entry in unannounced {
                    try await hook(entry)
                    announced.insert(RemovedEntry(entry))
                }
                continue
            }
            if outcome == .applied {
                try save(list, permit: permit)
            }
            return outcome
        }
    }

    private func save(_ list: PairedDeviceList, permit: DeviceSendPermit?) throws {
        if let permit { try permit.checked { try store.savePairedDeviceList(list) } }
        else { try store.savePairedDeviceList(list) }
    }

    private struct RemovedEntry: Hashable {
        let deviceID: DeviceID
        let pairingID: PairingID

        init(_ entry: PairedDevice) {
            deviceID = entry.deviceID
            pairingID = entry.pairingID
        }
    }
}

/// Idempotent platform cleanup for the exact revoked pairing. Explicit removal
/// and unpair call it before their list write. Replacement validates, revokes
/// and writes under the gate lock, then calls it for the superseded pairing.
public typealias PairedDeviceRemovalHook = @Sendable (PairedDevice) async -> Void
