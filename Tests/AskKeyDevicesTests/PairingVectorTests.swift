@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class PairingVectorTests: XCTestCase {
    static func id(_ name: String) -> Data { Data(SHA256.hash(data: Data(name.utf8)).prefix(16)) }

    func testQRAndComparisonCode() throws {
        let session = PairingSessionID(rawValue: Self.id("session"))!
        let secret = Data(0...31)
        let mac = Data(repeating: 77, count: 8570)
        let phone = Data(repeating: 80, count: 8570)
        let qr = try PairingQRPayload(sessionID: session, secret: secret, qrExpiry: UnixTime.date(1800000300),
                                      initiatorID: DeviceID(rawValue: Self.id("M"))!, cardCommitment: PairingQRPayload.commitment(to: mac))
        XCTAssertEqual(Data(SHA256.hash(data: qr.bytes)).hex, "17427299acb0ed45f0e7f78be89221b90dcf3e23340c04f297cd68d51590e39d")
        let reveal = Data(secret.reversed())
        let commitment = PairingDerivation.commitment(sessionID: session, secret: reveal)
        XCTAssertEqual(commitment.hex, "7eb7193393b2f11b366471db88f2aaf5061a4d3d2c35fee937bdda0dba7bd5d2")
        let transcript = PairingDerivation.transcriptHash(qrPayload: qr.bytes, responderCard: phone, commitment: commitment,
                                                         initiatorCard: mac, nonce: Data(repeating: 78, count: 32), revealedSecret: reveal)
        XCTAssertEqual(transcript.hex, "9d39035c31fb32ac20ecdabd5e05c1b94473b6dd7ae08795484d1d7e67220f07")
        XCTAssertEqual(PairingDerivation.comparisonCode(secret: secret, transcriptHash: transcript).formatted, "540 778")
        let header = MessageCodec.header(kind: .pairingRequest, sender: DeviceID(rawValue: Self.id("P"))!, recipient: qr.initiatorID,
                                         messageID: MessageID(rawValue: Self.id("msg"))!, sentAt: 1800000000, expiresAt: 1800000600)
        let (info, psk) = MessageCodec.parameters(header: header, scope: session.rawValue, curve: Data(repeating: 65, count: 33),
                                                  lattice: Data(repeating: 75, count: 1184), encapsulation: Data(repeating: 69, count: 1088),
                                                  secret: SymmetricKey(data: Data(repeating: 90, count: 32)), pairingSalt: qr.preSharedKey)
        XCTAssertEqual(Data(SHA256.hash(data: info)).hex, "2e6fe61b38bbb7832f191122bb8a530b015bbe6362e0c4fc251f8f67e2a58299")
        XCTAssertEqual(psk.key.withUnsafeBytes { Data($0).hex }, "ed25ebba673684a2c11a4f46dd49ac6ca32b358152a98f608e2302f667a1a69a")
    }

    func testUpgradeTranscript() {
        let macPins = Data(repeating: 109, count: 99)
        let phonePins = Data(repeating: 112, count: 99)
        let base = Data([1, 2]) + Self.id("pair") + Self.id("M") + Self.id("P")
            + UpgradeProof.hash(macPins) + UpgradeProof.hash(phonePins)
        let t = UpgradeProof.transcript(base: base, macNonce: macPins.prefix(32), phoneNonce: phonePins.prefix(32),
                                        macCard: Data(repeating: 77, count: 8570), phoneCard: Data(repeating: 80, count: 8570))
        XCTAssertEqual(t.hex, "74e128d66b48f894407a63d11fb6e9324ada2264aa6467a3cc1bd2d24b8ce057")
    }

    func testDecisionStatement() {
        let bytes = ApprovalDecision.statement(approver: DeviceID(rawValue: Self.id("P"))!, requester: DeviceID(rawValue: Self.id("M"))!,
                                              pairingID: PairingID(rawValue: Self.id("pair"))!, responseID: MessageID(rawValue: Self.id("response"))!,
                                              requestDigest: Data(SHA256.hash(data: Data("request".utf8))), code: .timedAllowance, durationCeiling: 1800)
        XCTAssertEqual(bytes.count, 134)
        XCTAssertEqual(Data(SHA256.hash(data: bytes)).hex, "20d66d3a1534cb3f200a7fe7c54a7c0232b99c60fff260d49efce626cd251011")
    }

    /// OpenSSL 3.6 generated the ML-KEM encapsulation and ML-DSA signatures. Python generated the
    /// ECDSA signatures, performed RFC 9180 DHKEM and the PSK key schedule, then sealed with AES-GCM.
    func testOpensIndependentHybridVector() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        struct Vector: Decodable { let card, body: Data; let innerHash, tag, psk, infoHash: String }
        let file = try XCTUnwrap(Bundle.module.url(forResource: "hybrid", withExtension: "json"))
        let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: file))
        let card = try DeviceCard(bytes: vector.card)
        let scalar = Data(count: 31)
        let recipient = try SoftwareDeviceIdentity(messageKey: P256.Signing.PrivateKey(rawRepresentation: scalar + [4]),
                                                  agreementKey: P256.KeyAgreement.PrivateKey(rawRepresentation: scalar + [5]),
                                                  approvalKey: P256.Signing.PrivateKey(rawRepresentation: scalar + [6]),
                                                  recipientSeed: Data(repeating: 82, count: 64))
        let id = MessageID(rawValue: Self.id("message"))!
        let now = UnixTime.date(1800000000)
        let envelope = DeviceEnvelope(recordType: .alert, recordName: id.text, sender: card.deviceID.text, recipient: recipient.deviceID.text,
                                      kind: 7, sentAt: now, expiresAt: now.addingTimeInterval(600), body: vector.body)
        let routing = try MessageCodec.routing(of: envelope, ownID: recipient.deviceID, now: now)
        let inner = try MessageCodec.open(envelope, routing: routing, ownID: recipient.deviceID, identity: recipient, scope: Self.id("pair"),
                                          preSharedKey: nil, now: now)
        XCTAssertTrue(inner.hasValidSignature(from: card))
        XCTAssertEqual(inner.payload, Self.id("pair"))
        XCTAssertEqual(inner.digest.hex, vector.innerHash)
        XCTAssertEqual(vector.body.suffix(16).hex, vector.tag)
        let enc = vector.body.subdata(in: 1..<1089)
        let (info, psk) = try MessageCodec.parameters(header: inner.bytes.prefix(66), scope: inner.payload,
                                                      curve: recipient.agreementPublicKey.compressedRepresentation,
                                                      lattice: XCTUnwrap(recipient.latticeKeys).recipient, encapsulation: enc,
                                                      secret: recipient.decapsulate(enc), pairingSalt: nil)
        XCTAssertEqual(Data(SHA256.hash(data: info)).hex, vector.infoHash)
        XCTAssertEqual(psk.key.withUnsafeBytes { Data($0).hex }, vector.psk)
        for index in [1, 1089, vector.body.count - 1] {
            var bad = envelope
            bad.body[index] ^= 1
            XCTAssertThrowsError(try MessageCodec.open(bad, routing: routing, ownID: recipient.deviceID, identity: recipient,
                                                       scope: inner.payload, preSharedKey: nil, now: now))
        }
        XCTAssertTrue(inner.hasValidSignature(from: try DeviceCard(bytes: vector.card)))
        for offset in [0, 64] {
            var bytes = inner.bytes
            bytes[bytes.count - HybridSignature.byteCount + offset] ^= 1
            XCTAssertFalse(try InnerMessage(parsing: bytes).hasValidSignature(from: DeviceCard(bytes: vector.card)))
        }
        for index in [5197, 5261] {
            var bad = vector.card
            bad[index] ^= 1
            XCTAssertThrowsError(try DeviceCard(bytes: bad))
        }
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
