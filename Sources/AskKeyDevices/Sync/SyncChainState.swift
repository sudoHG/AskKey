import Foundation

/// A member's admission: the Found or Add that created it, known by that statement's digest
/// (credential-sync spec → Admissions, epochs and eligibility).
public struct SyncAdmission: Hashable, Sendable {
    /// How an admission ended: the Remove that named it, or its own Leave.
    public struct Departure: Hashable, Sendable {
        public enum Cause: Hashable, Sendable {
            /// A Remove signed by another admission, with its lost-or-not answer.
            case removed(by: SyncDigest, exposure: SyncStatement.Exposure)
            case left(SyncStatement.LeaveReason, finalHead: SyncStatement.FinalHead?)
        }

        /// The Remove or the Leave.
        public let statement: SyncDigest
        public let cause: Cause
        /// The newest epoch before the admission ended, the end of its range.
        public let lastEpoch: UInt32
        /// For a Leave, the Rotate that lists it, once one does.
        public internal(set) var rotate: SyncDigest?
    }

    public let digest: SyncDigest
    /// The card, head ID and display name its Found or Add carries.
    public let member: SyncStatement.Member
    /// The admission that signed the Add; nil for the founder.
    public let addedBy: SyncDigest?
    public let position: UInt32
    public let admittedAt: Date
    /// The newest epoch at admission, the start of its range.
    public let firstEpoch: UInt32
    public internal(set) var departure: Departure?

    public var card: DeviceCard { member.card }
    public var isCurrent: Bool { departure == nil }
}

/// The recovery key a chain has set.
public struct SyncRecoveryKeyState: Hashable, Sendable {
    public let publicKeys: SyncRecoveryPublicKeys
    /// The admission that signed the statement that set the key: its Remove, and the Rotate that
    /// lists its Leave, must clear the key.
    public let setter: SyncDigest
    /// The Recovery or Remove that set it.
    public let statement: SyncDigest
}

/// Why the chain refuses a statement (credential-sync spec → Membership statements → The chain rule).
public enum SyncChainViolation: Error, Hashable, Sendable {
    /// The chain's Found is missing, is not a Found of this library, or does not verify.
    case foundInvalid
    /// The statement this Mac followed last, or one it chose, is not a valid statement of the chain.
    case unknownStatement
    /// Its predecessor is refused, so it is too.
    case invalidPredecessor
    case wrongLibrary
    /// Not its predecessor's position + 1, or a Found past position 0.
    case wrongPosition
    /// Its signer is not a current member of the set up to its predecessor.
    case signerNotMember
    case badSignature
    /// While a Leave is pending only another Leave and the Rotate that lists them are valid.
    case leavePending
    /// An Add to a set that already has eight members.
    case memberLimit
    /// An Add of a card whose device ID is a current member's.
    case deviceAlreadyMember
    /// An Add whose head ID an earlier admission was assigned.
    case headIDReused
    /// A Remove whose target is not a current member other than its signer.
    case targetNotMember
    /// A Rotate whose Leave list is not exactly the pending Leaves.
    case leavesNotPending
    /// A departed entry written by an admission the statement does not end.
    case departedWriter
    /// A new epoch other than the previous maximum + 1.
    case wrongEpoch
    /// Member envelopes not exactly one to each member after the statement.
    case wrongEnvelopes
    /// A recovery action the key state does not allow.
    case recoveryKeyState
    /// A recovery envelope issued without a key set after the statement, or missing with one.
    case recoveryEnvelope
    /// The key's setter's Remove, or the Rotate that lists its Leave, does not clear the key, or
    /// another Rotate changes it.
    case recoveryKeySetter
}

/// The set a chain produces up to one statement: members and departed admissions, the newest
/// epoch, pending Leaves and the recovery key. Every Mac that follows the same statements
/// computes the same state.
public struct SyncChainState: Sendable {
    public static let memberLimit = 8

    public let libraryID: SyncID
    /// The Found this chain starts from.
    public let found: SyncDigest
    /// The position and digest of the statement this state follows.
    public private(set) var position: UInt32
    public private(set) var digest: SyncDigest
    /// The newest epoch: 1 at Found, raised by every statement that rotates.
    public private(set) var newestEpoch: UInt32
    /// Pending Leaves, ascending by digest.
    public private(set) var pendingLeaves: [SyncDigest]
    public private(set) var recoveryKey: SyncRecoveryKeyState?
    private var byDigest: [SyncDigest: SyncAdmission]
    /// Current admissions, ascending.
    private var current: [SyncDigest]
    /// The admission each pending Leave ends.
    private var leavers: [SyncDigest: SyncDigest]
    /// The departed entries of the Remove that ended an admission, or of the Rotate that lists its Leave.
    private var listed: [SyncDigest: Set<SyncStatement.DepartedVersion>]
    /// Every head ID a Found or Add on this chain assigned.
    private var headIDs: Set<SyncID>

    /// The state after a Found: its founder is the only member, under epoch 1. The Found must
    /// verify under the card it carries.
    public init(found statement: SyncStatement) throws {
        guard case .found(let founder) = statement.body, statement.hasValidSignatures(from: founder.card) else {
            throw SyncChainViolation.foundInvalid
        }
        libraryID = statement.libraryID
        found = statement.digest
        position = 0
        digest = statement.digest
        newestEpoch = 1
        pendingLeaves = []
        byDigest = [:]
        current = []
        leavers = [:]
        listed = [:]
        headIDs = []
        admit(founder, statement, addedBy: nil)
    }

    /// Current members, ascending by admission.
    public var members: [SyncAdmission] { current.compactMap { byDigest[$0] } }
    /// Every admission on this chain, current or ended, in chain order.
    public var admissions: [SyncAdmission] { byDigest.values.sorted { $0.position < $1.position } }

    public func admission(_ digest: SyncDigest) -> SyncAdmission? { byDigest[digest] }
    public func isMember(_ admission: SyncDigest) -> Bool { byDigest[admission]?.isCurrent == true }

    /// The versions the Remove that ended an admission lists, or the Rotate that lists its Leave.
    public func listedVersions(of admission: SyncDigest) -> Set<SyncStatement.DepartedVersion> { listed[admission] ?? [] }

    /// The state after `statement`, if the chain rule admits it here: its predecessor is this
    /// state's statement, its position one more, its library this one, its signer a current
    /// member whose card verifies its signatures, and its type's rules hold.
    public func appending(_ statement: SyncStatement) throws -> SyncChainState {
        try appending(statement, isVerified: false)
    }

    /// `isVerified`: the statement's signatures were checked before. The signer's card is part of
    /// what its digest covers, so they hold on whatever branch it is.
    func appending(_ statement: SyncStatement, isVerified: Bool) throws -> SyncChainState {
        guard statement.libraryID == libraryID else { throw SyncChainViolation.wrongLibrary }
        guard statement.kind != .found, statement.predecessor == digest, position < .max, statement.position == position + 1 else {
            throw SyncChainViolation.wrongPosition
        }
        guard let signer = byDigest[statement.signer], signer.isCurrent else { throw SyncChainViolation.signerNotMember }
        guard isVerified || statement.hasValidSignatures(from: signer.card) else { throw SyncChainViolation.badSignature }
        guard pendingLeaves.isEmpty || statement.kind == .leave || statement.kind == .rotate else {
            throw SyncChainViolation.leavePending
        }
        var next = self
        next.position = statement.position
        next.digest = statement.digest
        switch statement.body {
        case .found:
            throw SyncChainViolation.wrongPosition
        case .add(let member, _, _):
            try next.add(member, statement)
        case .remove(let target, let exposure, _, let departed, let change):
            try next.remove(target, exposure: exposure, departed: departed, change: change, statement)
        case .leave(let reason, let finalHead):
            next.leave(reason, finalHead: finalHead, statement)
        case .rotate(let leaves, _, let departed, let change):
            try next.rotate(leaves, departed: departed, change: change, statement)
        case .recovery(let action):
            try next.recover(action, statement)
        }
        if let epoch = statement.body.newEpoch {
            // Member envelopes go to exactly the set after the statement, and a recovery
            // envelope is issued exactly when a key is set after it.
            guard newestEpoch < .max, epoch == newestEpoch + 1 else { throw SyncChainViolation.wrongEpoch }
            next.newestEpoch = epoch
            guard statement.envelopes.map(\.recipient) == next.current else { throw SyncChainViolation.wrongEnvelopes }
            guard (statement.recoveryEnvelope != nil) == (next.recoveryKey != nil) else {
                throw SyncChainViolation.recoveryEnvelope
            }
        }
        return next
    }

    private mutating func admit(_ member: SyncStatement.Member, _ statement: SyncStatement, addedBy: SyncDigest?) {
        byDigest[statement.digest] = SyncAdmission(digest: statement.digest, member: member, addedBy: addedBy,
                                                   position: statement.position, admittedAt: statement.createdAt,
                                                   firstEpoch: newestEpoch, departure: nil)
        current.append(statement.digest)
        current.sort()
        headIDs.insert(member.headID)
    }

    private mutating func end(_ admission: SyncDigest, _ departure: SyncAdmission.Departure) {
        byDigest[admission]?.departure = departure
        current.removeAll { $0 == admission }
    }

    /// Add: fewer than eight members, a device that is no current member's, and a head ID no
    /// earlier admission was assigned. The pending-Leave rule ran before.
    private mutating func add(_ member: SyncStatement.Member, _ statement: SyncStatement) throws {
        guard current.count < Self.memberLimit else { throw SyncChainViolation.memberLimit }
        guard !members.contains(where: { $0.card.deviceID == member.card.deviceID }) else {
            throw SyncChainViolation.deviceAlreadyMember
        }
        guard !headIDs.contains(member.headID) else { throw SyncChainViolation.headIDReused }
        admit(member, statement, addedBy: statement.signer)
    }

    /// Remove: the target is a current member other than the signer; departed entries are the
    /// target's; the key's setter's Remove clears the key.
    private mutating func remove(_ target: SyncDigest, exposure: SyncStatement.Exposure,
                                 departed: [SyncStatement.DepartedVersion], change: SyncStatement.RecoveryKeyChange,
                                 _ statement: SyncStatement) throws {
        guard target != statement.signer, isMember(target) else { throw SyncChainViolation.targetNotMember }
        guard departed.allSatisfy({ $0.writerAdmission == target }) else { throw SyncChainViolation.departedWriter }
        if change != .keep, recoveryKey == nil { throw SyncChainViolation.recoveryKeyState }
        if recoveryKey?.setter == target, change != .clear { throw SyncChainViolation.recoveryKeySetter }
        end(target, .init(statement: statement.digest, cause: .removed(by: statement.signer, exposure: exposure),
                          lastEpoch: newestEpoch))
        listed[target] = Set(departed)
        switch change {
        case .keep: break
        case .clear: recoveryKey = nil
        case .replace(let keys):
            recoveryKey = .init(publicKeys: keys, setter: statement.signer, statement: statement.digest)
        }
    }

    /// Leave: removes its signer at once, pending until a Rotate lists it.
    private mutating func leave(_ reason: SyncStatement.LeaveReason, finalHead: SyncStatement.FinalHead?,
                                _ statement: SyncStatement) {
        end(statement.signer, .init(statement: statement.digest, cause: .left(reason, finalHead: finalHead),
                                    lastEpoch: newestEpoch))
        leavers[statement.digest] = statement.signer
        pendingLeaves.append(statement.digest)
        pendingLeaves.sort()
    }

    /// Rotate: lists exactly the pending Leaves, departed entries only of their admissions, and
    /// clears the key if it lists its setter's Leave, keeping it otherwise.
    private mutating func rotate(_ leaves: [SyncDigest], departed: [SyncStatement.DepartedVersion],
                                 change: SyncStatement.RecoveryKeyChange, _ statement: SyncStatement) throws {
        guard leaves == pendingLeaves else { throw SyncChainViolation.leavesNotPending }
        let departing = Set(leaves.compactMap { leavers[$0] })
        guard departed.allSatisfy({ departing.contains($0.writerAdmission) }) else { throw SyncChainViolation.departedWriter }
        if change == .clear, recoveryKey == nil { throw SyncChainViolation.recoveryKeyState }
        let clears = recoveryKey.map { departing.contains($0.setter) } ?? false
        guard change == (clears ? .clear : .keep) else { throw SyncChainViolation.recoveryKeySetter }
        for admission in departing {
            byDigest[admission]?.departure?.rotate = statement.digest
            listed[admission] = Set(departed.filter { $0.writerAdmission == admission })
        }
        pendingLeaves = []
        leavers = [:]
        if clears { recoveryKey = nil }
    }

    /// Recovery: action 1 only when no key is set, actions 2 and 3 only when one is.
    private mutating func recover(_ action: SyncStatement.RecoveryAction, _ statement: SyncStatement) throws {
        switch action {
        case .set(let keys):
            guard recoveryKey == nil else { throw SyncChainViolation.recoveryKeyState }
            recoveryKey = .init(publicKeys: keys, setter: statement.signer, statement: statement.digest)
        case .replace(let keys, _):
            guard recoveryKey != nil else { throw SyncChainViolation.recoveryKeyState }
            recoveryKey = .init(publicKeys: keys, setter: statement.signer, statement: statement.digest)
        case .remove:
            guard recoveryKey != nil else { throw SyncChainViolation.recoveryKeyState }
            recoveryKey = nil
        }
    }
}
