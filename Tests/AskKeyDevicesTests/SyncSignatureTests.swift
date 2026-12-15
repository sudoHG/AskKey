@testable import AskKeyDevices
import CryptoKit
import XCTest

final class SyncSignatureTests: XCTestCase {
    private typealias T = SyncTestData

    func testItemsAndHeadsVerifyOnlyUnderTheWritersCard() throws {
        let (identity, card) = try T.signer()
        let (_, stranger) = try T.signer()
        let item = try T.signedItem(identity)
        XCTAssertEqual(item.writerDevice, card.deviceID)
        XCTAssertTrue(item.hasValidSignature(from: card))
        XCTAssertFalse(item.hasValidSignature(from: stranger))
        let head = try T.signedHead(identity, versions: [.init(itemID: item.itemID, vector: item.vector, digest: item.digest)])
        XCTAssertEqual(head.memberDevice, card.deviceID)
        XCTAssertTrue(head.hasValidSignature(from: card))
        XCTAssertFalse(head.hasValidSignature(from: stranger))
        // Labels keep the kinds apart.
        XCTAssertFalse(SyncSignature.isValid(item.signature, label: SyncLabel.v1("head"), signedBytes: item.signedBytes, card: card))
        XCTAssertFalse(SyncSignature.isValid(item.signature, label: SyncLabel.v1("item"), signedBytes: head.signedBytes, card: card))
        // `U` ends before the pair, so signing again keeps the digest.
        let again = try T.signedItem(identity)
        XCTAssertNotEqual(again.bytes, item.bytes)
        XCTAssertEqual(again.digest, item.digest)
        XCTAssertEqual(head.digest.rawValue, Data(SHA256.hash(data: SyncLabel.v1("head digest") + head.signedBytes)))
    }

    func testAValidPairFromAnotherMacThanTheNamedWriterIsRefused() throws {
        // The raw item names ID("M") as its writer and the head ID("M") as its member, but this
        // Mac signs them: its pair verifies under its card, yet the card is not the named one.
        let (identity, card) = try T.signer()
        let itemBytes = T.Item().bytes.dropLast(HybridSignature.byteCount)
        let itemPair = try SyncSignature.signWithMessageKey(Data(itemBytes), label: SyncLabel.v1("item"), identity: identity)
        let item = try SyncItemVersion(bytes: itemBytes + itemPair)
        XCTAssertTrue(SyncSignature.isValid(itemPair, label: SyncLabel.v1("item"), signedBytes: item.signedBytes, card: card))
        XCTAssertFalse(item.hasValidSignature(from: card))
        let headBytes = T.Head().bytes.dropLast(HybridSignature.byteCount)
        let headPair = try SyncSignature.signWithMessageKey(Data(headBytes), label: SyncLabel.v1("head"), identity: identity)
        let head = try SyncHead(bytes: headBytes + headPair)
        XCTAssertTrue(SyncSignature.isValid(headPair, label: SyncLabel.v1("head"), signedBytes: head.signedBytes, card: card))
        XCTAssertFalse(head.hasValidSignature(from: card))
    }

    func testEachHalfCorruptedRemovedOrExchangedIsRefused() throws {
        let (identity, card) = try T.signer()
        let (stranger, _) = try T.signer()
        let item = try T.signedItem(identity)
        let other = try T.signedItem(identity, itemID: T.id("other"))
        let head = try T.signedHead(identity)
        let strangerPair = try SyncSignature.signWithMessageKey(item.signedBytes, label: SyncLabel.v1("item"), identity: stranger)
        let curve = { (pair: Data) in pair.prefix(64) }
        let lattice = { (pair: Data) in pair.suffix(3_309) }

        var candidates = [Data]()
        for offset in [0, 63, 64, HybridSignature.byteCount - 1] {
            var bytes = item.bytes
            bytes[item.signedBytes.count + offset] ^= 1
            candidates.append(bytes)
        }
        candidates += [
            item.signedBytes + Data(count: 64) + lattice(item.signature),
            item.signedBytes + curve(item.signature) + Data(count: 3_309),
            item.signedBytes + curve(other.signature) + lattice(item.signature),
            item.signedBytes + curve(item.signature) + lattice(other.signature),
            item.signedBytes + curve(strangerPair) + lattice(item.signature),
            item.signedBytes + curve(item.signature) + lattice(strangerPair),
            item.signedBytes + lattice(item.signature) + curve(item.signature),
        ]
        for (index, bytes) in candidates.enumerated() {
            XCTAssertFalse(try SyncItemVersion(bytes: bytes).hasValidSignature(from: card), "candidate \(index)")
        }
        // A missing pair or half is a layout error.
        for bytes in [item.signedBytes, item.signedBytes + curve(item.signature), item.signedBytes + lattice(item.signature)] {
            T.assertRefused(try SyncItemVersion(bytes: bytes))
        }
        for offset in [0, 64] {
            var bytes = head.bytes
            bytes[head.signedBytes.count + offset] ^= 1
            XCTAssertFalse(try SyncHead(bytes: bytes).hasValidSignature(from: card))
        }
        T.assertRefused(try SyncHead(bytes: head.signedBytes))
    }

    func testHighSIsRefusedAndSignersReplaceIt() throws {
        let (identity, card) = try T.signer()
        let item = try T.signedItem(identity)
        let high = Self.negatingS(item.signature)
        XCTAssertNotEqual(high, item.signature)
        // Both forms are valid ECDSA, but a sync reader takes only the low one.
        let preimage = SyncLabel.v1("item") + item.signedBytes
        XCTAssertTrue(card.messagePublicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: high.prefix(64)),
                                                             for: preimage))
        XCTAssertTrue(SyncSignature.hasLowS(item.signature))
        XCTAssertFalse(SyncSignature.hasLowS(high))
        XCTAssertFalse(try SyncItemVersion(bytes: item.signedBytes + high).hasValidSignature(from: card))
        XCTAssertTrue(HybridSignature.verify(high, data: preimage, curve: card.messagePublicKey, lattice: card.latticeKeys?.message))
        XCTAssertEqual(SyncSignature.normalized(high), item.signature)
        XCTAssertEqual(SyncSignature.normalized(item.signature), item.signature)
        for _ in 0..<8 {
            XCTAssertTrue(SyncSignature.hasLowS(try T.signedItem(identity).signature))
        }
        // `⌊n/2⌋` is the largest low `s`, and `n − (⌊n/2⌋ + 1) = ⌊n/2⌋`.
        let half = T.bytes(hex: "7fffffff800000007fffffffffffffffde737d56d38bcf4279dce5617e3192a8")
        var pair = Data(count: HybridSignature.byteCount)
        pair.replaceSubrange(32..<64, with: half)
        XCTAssertTrue(SyncSignature.hasLowS(pair))
        pair[63] += 1
        XCTAssertFalse(SyncSignature.hasLowS(pair))
        XCTAssertEqual(SyncSignature.normalized(pair).subdata(in: 32..<64), half)
    }

    /// Every ECDSA half arrives with a high `s`, so `make` must replace it in both the message pair and
    /// the approval pair, and the statement still verifies (#450).
    func testStatementsReplaceAHighSInBothPairs() async throws {
        let (base, card) = try T.signer()
        let identity = HighSIdentity(base: base)
        let approval = try await identity.signWithApprovalKey(Data("data".utf8), reason: "sign")
        XCTAssertFalse(SyncSignature.hasLowS(try identity.signWithMessageKey(Data("data".utf8))))
        XCTAssertFalse(SyncSignature.hasLowS(approval))
        // Found and Leave carry both pairs, Rotate only the message pair.
        let bodies: [SyncStatement.Body] = [.found(T.member(card)), .leave(.leaveSync, finalHead: nil),
                                            .rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep)]
        for body in bodies {
            let statement = try await T.statement(body, by: identity)
            let pairs = statement.bytes.dropFirst(statement.signedBytes.count)
            XCTAssertEqual(pairs.count, HybridSignature.byteCount * (body.requiresApproval ? 2 : 1), "\(body.kind)")
            for offset in stride(from: 0, to: pairs.count, by: HybridSignature.byteCount) {
                XCTAssertTrue(SyncSignature.hasLowS(Data(pairs.dropFirst(offset).prefix(HybridSignature.byteCount))), "\(body.kind)")
            }
            XCTAssertTrue(statement.hasValidSignatures(from: card), "\(body.kind)")
        }
    }

    /// `s` replaced by `n − s`, computed here byte by byte.
    fileprivate static func negatingS(_ pair: Data) -> Data {
        let order = T.bytes(hex: "ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551")
        var s = [UInt8](pair.dropFirst(32).prefix(32))
        var borrow = 0
        for index in (0..<32).reversed() {
            let difference = Int(order[index]) - Int(s[index]) - borrow
            s[index] = UInt8(truncatingIfNeeded: difference)
            borrow = difference < 0 ? 1 : 0
        }
        return Data(pair.prefix(32)) + s + pair.dropFirst(64)
    }
}

/// A Mac whose ECDSA halves always have a high `s`, so a sync signer must replace every one.
private struct HighSIdentity: DeviceIdentity {
    let base: any DeviceIdentity

    var messagePublicKey: P256.Signing.PublicKey { base.messagePublicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { base.agreementPublicKey }
    var approvalPublicKey: P256.Signing.PublicKey { base.approvalPublicKey }
    var latticeKeys: DeviceLatticeKeys? { base.latticeKeys }
    var frozenCard: DeviceCard? { base.frozenCard }

    func signWithMessageKey(_ data: Data) throws -> Data { Self.high(try base.signWithMessageKey(data)) }

    func signWithApprovalKey(_ data: Data, reason: String) async throws -> Data {
        Self.high(try await base.signWithApprovalKey(data, reason: reason))
    }

    func openHPKE(_ ciphertext: Data, encapsulatedKey: Data, info: Data, preSharedKey: HPKEPreSharedKey?) throws -> Data {
        try base.openHPKE(ciphertext, encapsulatedKey: encapsulatedKey, info: info, preSharedKey: preSharedKey)
    }

    private static func high(_ pair: Data) -> Data {
        SyncSignature.hasLowS(pair) ? SyncSignatureTests.negatingS(pair) : pair
    }
}
