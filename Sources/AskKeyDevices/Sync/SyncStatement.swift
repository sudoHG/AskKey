import CryptoKit
import Foundation

/// A membership statement (credential-sync spec → Membership statements):
///
/// ```text
/// statement = 01 | type[1] | libraryID[16] | position[4] | predecessor[32] | signer[32] | createdAt[8]
///           | var(body) | envelopeCount[1] | (recipient[32] | envelopeDigest[32]) * envelopeCount
///           | recoveryEnvelope[32]
///           | messagePair over S("statement") ‖ U
///           | approvalPair over S("statement approval") ‖ U, for Found, Add, Leave, Recovery and a
///             Remove that replaces the recovery key
/// ```
///
/// Parsing checks what the statement alone decides: the layout, each body's fields, and the
/// position, envelope and recovery-envelope rules for its type. Whether the chain admits it (its
/// signer, the member set, epochs, the recovery key state and exactly which envelopes it owes) is
/// the chain's to decide.
public struct SyncStatement: Hashable, Sendable {
    /// One envelope the statement issues.
    public struct EnvelopeEntry: Hashable, Sendable {
        /// The recipient's admission, or zeros for the admission this statement creates.
        public let recipient: SyncDigest
        public let digest: SyncDigest

        public init(recipient: SyncDigest, digest: SyncDigest) {
            self.recipient = recipient
            self.digest = digest
        }
    }

    public static let maximumBodyCount = 8 << 20
    static let messageLabel = SyncLabel.v1("statement")
    static let approvalLabel = SyncLabel.v1("statement approval")

    public let libraryID: SyncID
    /// 0 for Found; otherwise the predecessor's position + 1.
    public let position: UInt32
    /// Zeros for Found.
    public let predecessor: SyncDigest
    /// The signer's admission; zeros for Found, which its founder's card signs.
    public let signer: SyncDigest
    public let createdAt: Date
    public let body: Body
    /// The MAC that follows recovery keys the body sets, the body's last field.
    public let recoveryAnchor: Data?
    /// Exactly one, to zeros, for Found and Add; none for a Leave or Recovery action 1; otherwise at
    /// least one, ascending by admission.
    public let envelopes: [EnvelopeEntry]
    /// The digest of the recovery envelope this statement issues.
    public let recoveryEnvelope: SyncDigest?
    /// The exact signed bytes: `U` and its pairs.
    public let bytes: Data
    /// `H(S("statement digest") ‖ U)`, which the signatures do not change.
    public let digest: SyncDigest
    /// The length of `U`.
    private let signedCount: Int
    /// Where the anchor starts, if the body sets keys.
    private let anchorOffset: Int?

    public var kind: Kind { body.kind }
    /// `U`: the bytes up to the start of the message pair.
    public var signedBytes: Data { Data(bytes.prefix(signedCount)) }
    public var recordName: SyncRecordName { .statement(digest) }
    /// What the tip names once this statement is appended.
    public var tip: Tip { Tip(position: position, statementDigest: digest) }
    /// The bytes from the format byte up to the anchor, which the anchor's MAC covers.
    var anchoredPrefix: Data? { anchorOffset.map { Data(bytes.prefix($0)) } }

    /// Parses a current-format statement strictly.
    public init(bytes: Data) throws {
        guard bytes.count <= SyncSealing.maximumSealedCount(for: .member) - SyncSealing.overhead else {
            throw SyncRecordError.malformed
        }
        var reader = ByteReader(bytes)
        do {
            guard try reader.readByte() == SyncLabel.formatVersion,
                  let kind = Kind(rawValue: try reader.readByte()) else { throw SyncRecordError.malformed }
            libraryID = try reader.readSyncID()
            position = try reader.readUInt32()
            predecessor = try reader.readDigest()
            signer = try reader.readDigest()
            createdAt = UnixTime.date(try reader.readTime())
            let (body, anchor) = try Body.read(kind, from: reader.readLengthPrefixed(maximumCount: Self.maximumBodyCount))
            let bodyEnd = bytes.count - reader.remainingCount
            let envelopes = try (0..<reader.readByte()).map { _ in
                EnvelopeEntry(recipient: try reader.readDigest(), digest: try reader.readDigest())
            }
            let recovery = try reader.readDigest()
            signedCount = bytes.count - reader.remainingCount
            _ = try reader.readBytes(HybridSignature.byteCount * (body.requiresApproval ? 2 : 1))
            try reader.finish()
            try Self.check(body, position: position, predecessor: predecessor, signer: signer, envelopes: envelopes,
                           recoveryEnvelope: recovery)
            self.body = body
            recoveryAnchor = anchor
            anchorOffset = anchor.map { _ in bodyEnd - SyncDigest.byteCount }
            self.envelopes = envelopes
            recoveryEnvelope = recovery == .zero ? nil : recovery
        } catch let error as SyncRecordError {
            throw error
        } catch {
            throw SyncRecordError.malformed
        }
        self.bytes = Data(bytes)
        digest = Self.digest(signedBytes: self.bytes.prefix(signedCount))
    }

    /// Builds and signs a statement: the message pair with the identity's message keys and, where
    /// the type needs one, the approval pair with its approval keys, which may prompt with
    /// `approvalReason`. Lists are sorted. A body that sets recovery keys takes that key, whose
    /// anchor covers the prefix and the library's Found digest.
    public static func make(libraryID: SyncID, position: UInt32, predecessor: SyncDigest, signer: SyncDigest,
                            createdAt: Date, body: Body, envelopes: [EnvelopeEntry], recoveryEnvelope: SyncDigest?,
                            recoveryKey: SyncRecoveryKey? = nil, foundDigest: SyncDigest? = nil,
                            identity: any DeviceIdentity, approvalReason: String) async throws -> SyncStatement {
        var bodyWriter = ByteWriter()
        body.write(to: &bodyWriter)
        let anchorCount = body.recoveryKeysSet == nil ? 0 : SyncDigest.byteCount
        guard bodyWriter.data.count + anchorCount <= maximumBodyCount, envelopes.count <= Int(UInt8.max) else {
            throw SyncRecordError.malformed
        }
        var writer = ByteWriter()
        writer.append(SyncLabel.formatVersion)
        writer.append(body.kind.rawValue)
        writer.append(libraryID.rawValue)
        writer.appendUInt32(position)
        writer.append(predecessor.rawValue)
        writer.append(signer.rawValue)
        writer.appendTime(UnixTime.seconds(createdAt))
        writer.appendUInt32(UInt32(bodyWriter.data.count + anchorCount))
        writer.append(bodyWriter.data)
        if let keys = body.recoveryKeysSet {
            guard let recoveryKey, let foundDigest, recoveryKey.publicKeys == keys, recoveryKey.libraryID == libraryID else {
                throw SyncRecordError.malformed
            }
            writer.append(recoveryKey.anchor(foundDigest: foundDigest, prefix: writer.data))
        }
        writer.append(UInt8(envelopes.count))
        envelopes.sorted { $0.recipient < $1.recipient }.forEach { writer.append($0.recipient.rawValue + $0.digest.rawValue) }
        writer.append((recoveryEnvelope ?? .zero).rawValue)
        let signed = writer.data
        // Refuse before signing anything a reader would refuse.
        _ = try SyncStatement(bytes: signed + Data(count: HybridSignature.byteCount * (body.requiresApproval ? 2 : 1)))
        var pairs = try SyncSignature.signWithMessageKey(signed, label: messageLabel, identity: identity)
        if body.requiresApproval {
            let pair = try await identity.signWithApprovalKey(approvalLabel + signed, reason: approvalReason)
            guard pair.count == HybridSignature.byteCount else { throw DeviceIdentityError.unusable }
            pairs += SyncSignature.normalized(pair)
        }
        return try SyncStatement(bytes: signed + pairs)
    }

    /// The statement an approval signature over `data` would sign, with blank pairs; nil if `data` is
    /// not `S("statement approval") ‖ U`.
    public static func approved(by data: Data) -> SyncStatement? {
        guard data.starts(with: approvalLabel) else { return nil }
        return try? SyncStatement(bytes: data.dropFirst(approvalLabel.count) + Data(count: 2 * HybridSignature.byteCount))
    }

    /// The message pair verifies over `S("statement") ‖ U` under the card's message keys and, where
    /// the type needs one, the approval pair over `S("statement approval") ‖ U` under its approval
    /// keys, each with a low `s`. The card is the signer admission's, which the chain resolves; a
    /// Found verifies only under the card it carries.
    public func hasValidSignatures(from card: DeviceCard) -> Bool {
        if case .found(let founder) = body, founder.card != card { return false }
        let message = bytes.subdata(in: signedCount..<(signedCount + HybridSignature.byteCount))
        guard SyncSignature.isValid(message, label: Self.messageLabel, signedBytes: signedBytes, card: card) else { return false }
        guard body.requiresApproval else { return true }
        let approval = Data(bytes.suffix(HybridSignature.byteCount))
        return SyncSignature.hasLowS(approval)
            && HybridSignature.verify(approval, data: Self.approvalLabel + signedBytes, curve: card.approvalPublicKey,
                                      lattice: card.latticeKeys?.approval)
    }

    /// Seals this statement under the membership record key, with a fresh nonce.
    public func sealed(membershipRecordKey: SymmetricKey) throws -> Data {
        try SyncSealing.seal(bytes, key: membershipRecordKey, libraryID: libraryID, name: recordName, epoch: 0)
    }

    /// Opens a statement record. Sealed bytes over 8 MiB + 64 KiB are refused before opening. The
    /// recomputed digest must equal the record name, the library the record's, and an Add's
    /// enrollment tag the record's plaintext `enrollmentTag`, which no other type carries.
    public static func open(record sealed: Data, name: SyncRecordName, libraryID: SyncID, formatVersion: Int64,
                            epoch: Int64, enrollmentTag: Data?,
                            membershipRecordKey: SymmetricKey) throws -> SyncOpened<SyncStatement> {
        guard case .statement(let digest) = name else { throw SyncRecordError.wrongBinding }
        guard case .current(let plaintext) = try SyncSealing.open(sealed, key: membershipRecordKey, libraryID: libraryID,
                                                                  name: name, formatVersion: formatVersion, epoch: epoch)
        else { return .newer }
        guard case .current(let statement) = try SyncSealing.format(of: plaintext, parse: Self.init(bytes:)) else { return .newer }
        var tag: Data?
        if case .add(_, let added, _) = statement.body { tag = added.rawValue }
        guard statement.digest == digest, statement.libraryID == libraryID, enrollmentTag == tag else {
            throw SyncRecordError.wrongBinding
        }
        return .current(statement)
    }

    /// The record's `envelopes` field, `u8(count) ‖ var(envelope) * count` in the statement's
    /// order, from exactly the envelopes it lists.
    public func envelopesField(_ given: [SyncEnvelope]) throws -> Data {
        let byDigest = Dictionary(given.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
        guard given.count == envelopes.count else { throw SyncRecordError.wrongBinding }
        var writer = ByteWriter()
        writer.append(UInt8(envelopes.count))
        for entry in envelopes {
            guard let envelope = byDigest[entry.digest] else { throw SyncRecordError.wrongBinding }
            writer.appendLengthPrefixed(envelope.bytes)
        }
        return writer.data
    }

    /// The envelopes in a record's `envelopes` field: one per entry, in order, each with its
    /// entry's digest.
    public func envelopes(fromField field: Data) throws -> [SyncEnvelope] {
        var reader = ByteReader(field)
        do {
            guard Int(try reader.readByte()) == envelopes.count else { throw SyncRecordError.wrongBinding }
            let result = try envelopes.map { entry in
                let envelope = try SyncEnvelope(bytes: reader.readLengthPrefixed(maximumCount: SyncEnvelope.maximumByteCount))
                guard envelope.digest == entry.digest else { throw SyncRecordError.wrongBinding }
                return envelope
            }
            try reader.finish()
            return result
        } catch let error as SyncRecordError {
            throw error
        } catch {
            throw SyncRecordError.malformed
        }
    }

    static func digest(signedBytes: Data) -> SyncDigest { SyncLabel.hash(SyncLabel.v1("statement digest"), signedBytes) }

    /// Found alone sits at position 0 with no predecessor or signer. Found and Add issue one
    /// envelope, to the admission they create; a Leave and Recovery action 1 none; a statement
    /// that rotates at least one, ascending by admission, none to a Remove's target. A statement
    /// that sets recovery keys issues a recovery envelope; one that clears them, Found, Add and
    /// Leave never do.
    private static func check(_ body: Body, position: UInt32, predecessor: SyncDigest, signer: SyncDigest,
                              envelopes: [EnvelopeEntry], recoveryEnvelope: SyncDigest) throws {
        let founding = body.kind == .found
        let rotates = body.newEpoch != nil
        let recipients = envelopes.map(\.recipient)
        var valid = founding == (position == 0) && founding == (predecessor == .zero) && founding == (signer == .zero)
        if body.kind == .found || body.kind == .add {
            valid = valid && recipients == [.zero]
        } else if rotates {
            valid = valid && recipients.first.map { $0 != .zero } == true && isAscending(recipients.map(\.rawValue))
        } else {
            valid = valid && recipients.isEmpty
        }
        if case .remove(let target, _, _, _, _) = body {
            valid = valid && target != signer && !recipients.contains(target)
        }
        let issues = recoveryEnvelope != .zero
        if body.recoveryKeysSet != nil {
            valid = valid && issues
        } else if body.clearsRecoveryKey || !rotates {
            valid = valid && !issues
        }
        guard valid else { throw SyncRecordError.malformed }
    }

    public static func == (lhs: SyncStatement, rhs: SyncStatement) -> Bool { lhs.bytes == rhs.bytes }
    public func hash(into hasher: inout Hasher) { hasher.combine(bytes) }
}
