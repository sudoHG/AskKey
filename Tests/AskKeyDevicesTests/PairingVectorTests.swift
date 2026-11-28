import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// Fixed test vectors for ADR 0013 → Pairing, computed by an independent
/// implementation of the same derivations. The QR payload's own vector and
/// its text form are in `PairingQRPayloadTests`.
final class PairingVectorTests: XCTestCase {
    private static let sessionID = PairingSessionID(rawValue: Data(0xA0...0xAF))!
    private static let secret = Data(0xB0...0xCF)
    private static let qrExpiry = Date(timeIntervalSince1970: 1_800_000_300)

    private static func macIdentity() throws -> SoftwareDeviceIdentity {
        SoftwareDeviceIdentity(messageKey: try P256.Signing.PrivateKey(rawRepresentation: Data(1...32)),
                               agreementKey: try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(0x21...0x40)),
                               approvalKey: P256.Signing.PrivateKey())
    }

    private static func payload() throws -> PairingQRPayload {
        let mac = try macIdentity()
        return PairingQRPayload(sessionID: sessionID, secret: secret, qrExpiry: qrExpiry,
                                initiatorMessageKey: mac.messagePublicKey, initiatorAgreementKey: mac.agreementPublicKey)
    }

    func testPreSharedKeyVector() {
        let key = PairingDerivation.preSharedKey(secret: Self.secret, sessionID: Self.sessionID)
        XCTAssertEqual(key.withUnsafeBytes { Data($0) }.hex,
                       "e02532c7ca188dfd1a6281ffc65695d7c4d824eb184a70f25e0898c0114317de")
    }

    private static let revealedSecret = Data(repeating: 0x44, count: 32)

    func testCommitmentVector() {
        let commitment = PairingDerivation.commitment(sessionID: Self.sessionID, secret: Self.revealedSecret)
        XCTAssertEqual(commitment.hex, "9ba0b946541b14a646e24e90df394088f8bdcbc28935377f000db1f1a5756432")
    }

    func testTranscriptHashPairingCodeAndPairingIDVectors() throws {
        let hash = PairingDerivation.transcriptHash(qrPayload: try Self.payload().bytes,
                                                    responderCard: Data(repeating: 0x11, count: 173),
                                                    commitment: PairingDerivation.commitment(sessionID: Self.sessionID,
                                                                                             secret: Self.revealedSecret),
                                                    initiatorCard: Data(repeating: 0x22, count: 173),
                                                    nonce: Data(repeating: 0x33, count: 32),
                                                    revealedSecret: Self.revealedSecret)
        XCTAssertEqual(hash.hex, "7d74817d6a3c58992a74fa9be56eae4befec50a0b867b2e2d91f8deeee84a6c9")
        let code = PairingDerivation.comparisonCode(secret: Self.secret, transcriptHash: hash)
        XCTAssertEqual(code.digits, "953087")
        XCTAssertEqual(code.formatted, "953 087")
        XCTAssertEqual(PairingDerivation.pairingID(transcriptHash: hash).rawValue.hex, "f24718c434ec14e85740fe2b6eb03cbf")
    }
}

extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
