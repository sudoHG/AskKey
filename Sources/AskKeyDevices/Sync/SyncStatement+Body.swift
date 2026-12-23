import Foundation

extension SyncStatement {
    public enum Kind: UInt8, Sendable {
        case found = 1
        case add = 2
        case remove = 3
        case leave = 4
        case rotate = 5
        case recovery = 6
    }

    /// The admission a Found or Add creates: a Mac's card, the head ID it is assigned and its
    /// display name, at most 256 bytes once cleaned with `DeviceDisplayName.clean`.
    public struct Member: Hashable, Sendable {
        public let card: DeviceCard
        public let headID: SyncID
        public let displayName: String

        public init(card: DeviceCard, headID: SyncID, displayName: String) {
            self.card = card
            self.headID = headID
            self.displayName = DeviceDisplayName.clean(displayName)
        }
    }

    /// A departing admission's version that a Remove or Rotate lists.
    public struct DepartedVersion: Hashable, Sendable {
        static let byteCount = 2 * SyncDigest.byteCount + SyncID.byteCount

        public let writerAdmission: SyncDigest
        public let itemID: SyncID
        public let versionDigest: SyncDigest

        public init(writerAdmission: SyncDigest, itemID: SyncID, versionDigest: SyncDigest) {
            self.writerAdmission = writerAdmission
            self.itemID = itemID
            self.versionDigest = versionDigest
        }

        /// `writerAdmission[32] | itemID[16] | versionDigest[32]`, which is also the sort key.
        var bytes: Data { writerAdmission.rawValue + itemID.rawValue + versionDigest.rawValue }
    }

    /// A Remove's answer to whether the target is lost (decision Q2).
    public enum Exposure: UInt8, Sendable {
        case lostOrOutOfControl = 1
        case replacedOrReset = 2
    }

    public enum LeaveReason: UInt8, Sendable {
        case leaveSync = 1
        case joinCancelled = 2
        case localErase = 3
        case identityReset = 4
    }

    /// The head a leaver saved just before its Leave.
    public struct FinalHead: Hashable, Sendable {
        /// At least 1; a Leave whose member never wrote a head names none.
        public let counter: UInt64
        public let digest: SyncDigest

        public init(counter: UInt64, digest: SyncDigest) {
            self.counter = counter
            self.digest = digest
        }
    }

    /// A Remove's or Rotate's `recoveryAction`: 0 none, 1 clear, 2 replace. A Rotate never replaces.
    public enum RecoveryKeyChange: Hashable, Sendable {
        case keep
        case clear
        case replace(SyncRecoveryPublicKeys)
    }

    /// A Recovery statement's action: 1 set, 2 replace, 3 remove. Replacing and removing rotate.
    public enum RecoveryAction: Hashable, Sendable {
        case set(SyncRecoveryPublicKeys)
        case replace(SyncRecoveryPublicKeys, newEpoch: UInt32)
        case remove(newEpoch: UInt32)
    }

    /// A statement's body by type. Keys a body sets are followed by their anchor, which the
    /// statement carries apart (`recoveryAnchor`).
    public enum Body: Hashable, Sendable {
        /// `founderCard[8570] | headID[16] | var(name)`
        case found(Member)
        /// `memberCard[8570] | headID[16] | enrollmentTag[32] | enrollerHeadCounter[8] | var(name)`
        case add(Member, enrollmentTag: SyncDigest, enrollerHeadCounter: UInt64)
        /// `target[32] | exposure[1] | newEpoch[4] | count[4] | departed entries | recoveryAction[1]`, then
        /// recovery keys and anchor if it replaces the key
        case remove(target: SyncDigest, exposure: Exposure, newEpoch: UInt32, departed: [DepartedVersion],
                    recoveryKey: RecoveryKeyChange)
        /// `reason[1] | finalHeadCounter[8] | finalHeadDigest[32]`, both zero without a final head
        case leave(LeaveReason, finalHead: FinalHead?)
        /// `count[1] | leaveDigest[32]*count | newEpoch[4] | count[4] | departed entries | recoveryAction[1]`
        case rotate(leaves: [SyncDigest], newEpoch: UInt32, departed: [DepartedVersion], recoveryKey: RecoveryKeyChange)
        /// `action[1] | newEpoch[4]`, then recovery keys and anchor for actions 1 and 2; `newEpoch` 0 for action 1
        case recovery(RecoveryAction)

        public var kind: Kind {
            switch self {
            case .found: .found
            case .add: .add
            case .remove: .remove
            case .leave: .leave
            case .rotate: .rotate
            case .recovery: .recovery
            }
        }

        /// The admission a Found or Add creates.
        public var admitted: Member? {
            switch self {
            case .found(let member), .add(let member, _, _): member
            default: nil
            }
        }

        /// The epoch a Remove, Rotate, or Recovery action 2 or 3 rotates to, at least 2.
        public var newEpoch: UInt32? {
            switch self {
            case .remove(_, _, let epoch, _, _), .rotate(_, let epoch, _, _), .recovery(.replace(_, let epoch)),
                 .recovery(.remove(let epoch)): epoch
            default: nil
            }
        }

        /// The recovery public keys set by Recovery actions 1 and 2 or a Remove with action 2.
        public var recoveryKeysSet: SyncRecoveryPublicKeys? {
            switch self {
            case .remove(_, _, _, _, .replace(let keys)), .recovery(.set(let keys)), .recovery(.replace(let keys, _)): keys
            default: nil
            }
        }

        /// A Remove or Rotate with action 1, or Recovery action 3.
        public var clearsRecoveryKey: Bool {
            switch self {
            case .remove(_, _, _, _, .clear), .rotate(_, _, _, .clear), .recovery(.remove): true
            default: false
            }
        }

        public var departed: [DepartedVersion] {
            switch self {
            case .remove(_, _, _, let departed, _), .rotate(_, _, let departed, _): departed
            default: []
            }
        }

        /// A Remove or Rotate that lists `versions` in place of its own departed entries: all of them, or the longest prefix
        /// of the sorted list that fits the body (Departed entries). Other bodies list none.
        public func listing(_ versions: some Sequence<DepartedVersion>) -> Body {
            func body(_ departed: [DepartedVersion]) -> Body {
                switch self {
                case .remove(let target, let exposure, let epoch, _, let change):
                    .remove(target: target, exposure: exposure, newEpoch: epoch, departed: departed, recoveryKey: change)
                case .rotate(let leaves, let epoch, _, let change):
                    .rotate(leaves: leaves, newEpoch: epoch, departed: departed, recoveryKey: change)
                case .found, .add, .leave, .recovery: self
                }
            }
            var rest = ByteWriter()
            body([]).write(to: &rest)
            let anchorCount = recoveryKeysSet == nil ? 0 : SyncDigest.byteCount
            let room = (SyncStatement.maximumBodyCount - anchorCount - rest.data.count) / DepartedVersion.byteCount
            let sorted = Set(versions).map { ($0.bytes, $0) }.sorted { $0.0.lexicographicallyPrecedes($1.0) }
            return body(sorted.prefix(room).map(\.1))
        }

        /// Found, Add, Leave, Recovery, and a Remove that replaces the recovery key carry an approval pair.
        public var requiresApproval: Bool {
            switch self {
            case .found, .add, .leave, .recovery: true
            case .remove: recoveryKeysSet != nil
            case .rotate: false
            }
        }

        /// The body up to its anchor, which the statement appends when the body sets keys, with its
        /// lists sorted.
        func write(to writer: inout ByteWriter) {
            switch self {
            case .found(let member):
                Self.write(member.card, member.headID, to: &writer)
                Self.write(member.displayName, to: &writer)
            case .add(let member, let tag, let counter):
                Self.write(member.card, member.headID, to: &writer)
                writer.append(tag.rawValue)
                writer.appendUInt64(counter)
                Self.write(member.displayName, to: &writer)
            case .remove(let target, let exposure, let epoch, let departed, let change):
                writer.append(target.rawValue)
                writer.append(exposure.rawValue)
                Self.write(epoch, departed, change, to: &writer)
            case .leave(let reason, let head):
                writer.append(reason.rawValue)
                writer.appendUInt64(head?.counter ?? 0)
                writer.append((head?.digest ?? .zero).rawValue)
            case .rotate(let leaves, let epoch, let departed, let change):
                writer.append(UInt8(clamping: leaves.count))
                leaves.sorted().forEach { writer.append($0.rawValue) }
                Self.write(epoch, departed, change, to: &writer)
            case .recovery(let action):
                switch action {
                case .set(let keys): writer.append(1); writer.appendUInt32(0); writer.append(keys.bytes)
                case .replace(let keys, let epoch): writer.append(2); writer.appendUInt32(epoch); writer.append(keys.bytes)
                case .remove(let epoch): writer.append(3); writer.appendUInt32(epoch)
                }
            }
        }

        private static func write(_ card: DeviceCard, _ headID: SyncID, to writer: inout ByteWriter) {
            writer.append(card.bytes)
            writer.append(headID.rawValue)
        }

        private static func write(_ name: String, to writer: inout ByteWriter) {
            writer.appendLengthPrefixed(Data(DeviceDisplayName.clean(name).utf8))
        }

        private static func write(_ epoch: UInt32, _ departed: [DepartedVersion], _ change: RecoveryKeyChange,
                                  to writer: inout ByteWriter) {
            writer.appendUInt32(epoch)
            writer.appendUInt32(UInt32(clamping: departed.count))
            departed.map(\.bytes).sorted { $0.lexicographicallyPrecedes($1) }.forEach { writer.append($0) }
            switch change {
            case .keep: writer.append(0)
            case .clear: writer.append(1)
            case .replace(let keys): writer.append(2); writer.append(keys.bytes)
            }
        }

        /// Parses a body strictly: every field of its type, the anchor after keys it sets, sorted
        /// and unique lists, and a new epoch of at least 2 where the type rotates.
        static func read(_ kind: Kind, from bytes: Data) throws -> (Body, anchor: Data?) {
            var reader = ByteReader(bytes)
            let body: Body
            switch kind {
            case .found:
                let (card, headID) = try readMember(&reader)
                body = .found(Member(card: card, headID: headID, displayName: try readName(&reader)))
            case .add:
                let (card, headID) = try readMember(&reader)
                let tag = try reader.readDigest()
                let counter = try reader.readUInt64()
                body = .add(Member(card: card, headID: headID, displayName: try readName(&reader)), enrollmentTag: tag,
                            enrollerHeadCounter: counter)
            case .remove:
                let target = try reader.readDigest()
                guard target != .zero, let exposure = Exposure(rawValue: try reader.readByte()) else { throw SyncRecordError.malformed }
                let (epoch, departed, change) = try readRotation(&reader)
                body = .remove(target: target, exposure: exposure, newEpoch: epoch, departed: departed, recoveryKey: change)
            case .leave:
                guard let reason = LeaveReason(rawValue: try reader.readByte()) else { throw SyncRecordError.malformed }
                let counter = try reader.readUInt64()
                let digest = try reader.readDigest()
                guard (counter == 0) == (digest == .zero) else { throw SyncRecordError.malformed }
                body = .leave(reason, finalHead: counter == 0 ? nil : FinalHead(counter: counter, digest: digest))
            case .rotate:
                let leaves = try (0..<reader.readByte()).map { _ in try reader.readDigest() }
                let (epoch, departed, change) = try readRotation(&reader)
                guard leaves.first != .zero, isAscending(leaves.map(\.rawValue)), change.isKeepOrClear
                else { throw SyncRecordError.malformed }
                body = .rotate(leaves: leaves, newEpoch: epoch, departed: departed, recoveryKey: change)
            case .recovery:
                let action = try reader.readByte()
                let epoch = try reader.readUInt32()
                switch action {
                case 1 where epoch == 0: body = .recovery(.set(try readKeys(&reader)))
                case 2: body = .recovery(.replace(try readKeys(&reader), newEpoch: epoch))
                case 3: body = .recovery(.remove(newEpoch: epoch))
                default: throw SyncRecordError.malformed
                }
            }
            let anchor = body.recoveryKeysSet == nil ? nil : try reader.readBytes(SyncDigest.byteCount)
            try reader.finish()
            guard body.newEpoch.map({ $0 >= 2 }) ?? true else { throw SyncRecordError.malformed }
            return (body, anchor)
        }

        /// A Mac's hybrid card and its head ID.
        private static func readMember(_ reader: inout ByteReader) throws -> (DeviceCard, SyncID) {
            let card = try DeviceCard(bytes: reader.readBytes(DeviceCard.byteCount))
            guard card.platform == .macOS, card.isHybrid else { throw SyncRecordError.malformed }
            return (card, try reader.readSyncID())
        }

        /// UTF-8 of at most 256 bytes that cleaning leaves unchanged.
        private static func readName(_ reader: inout ByteReader) throws -> String {
            let bytes = try reader.readLengthPrefixed(maximumCount: DeviceDisplayName.maximumByteCount)
            guard let name = String(data: bytes, encoding: .utf8), Data(DeviceDisplayName.clean(name).utf8) == bytes
            else { throw SyncRecordError.malformed }
            return name
        }

        private static func readKeys(_ reader: inout ByteReader) throws -> SyncRecoveryPublicKeys {
            try SyncRecoveryPublicKeys(bytes: reader.readBytes(SyncRecoveryPublicKeys.byteCount))
        }

        /// `newEpoch[4] | count[4] | departed entries | recoveryAction[1]` and any keys, checking the
        /// count against the bytes left before allocating.
        private static func readRotation(_ reader: inout ByteReader) throws -> (UInt32, [DepartedVersion], RecoveryKeyChange) {
            let epoch = try reader.readUInt32()
            let count = Int(try reader.readUInt32())
            guard count <= reader.remainingCount / DepartedVersion.byteCount else { throw SyncRecordError.malformed }
            var departed = [DepartedVersion]()
            departed.reserveCapacity(count)
            for _ in 0..<count {
                departed.append(DepartedVersion(writerAdmission: try reader.readDigest(), itemID: try reader.readSyncID(),
                                                versionDigest: try reader.readDigest()))
            }
            guard isAscending(departed.map(\.bytes)) else { throw SyncRecordError.malformed }
            switch try reader.readByte() {
            case 0: return (epoch, departed, .keep)
            case 1: return (epoch, departed, .clear)
            case 2: return (epoch, departed, .replace(try readKeys(&reader)))
            default: throw SyncRecordError.malformed
            }
        }
    }

    /// Strictly ascending unsigned byte order, so sorted and unique.
    static func isAscending(_ keys: [Data]) -> Bool {
        zip(keys, keys.dropFirst()).allSatisfy { $0.lexicographicallyPrecedes($1) }
    }
}

private extension SyncStatement.RecoveryKeyChange {
    var isKeepOrClear: Bool {
        if case .replace = self { return false }
        return true
    }
}
