@testable import AskKeyDevices
import CryptoKit
import XCTest

/// The specification's T5 rows and T5's signed confirmation in `Vectors/sync.json`, the sync link
/// and both link parsers, and the role-3 confirmation layout.
final class SyncEnrollmentVectorTests: XCTestCase {
    private typealias T = SyncTestData

    private struct File: Decodable {
        struct Rows: Decodable {
            let linkHash, joinerCommitment, transcript, joinerCode, memberCode, enrollmentTag, confirmationHash: String
            let linkTextLength: Int
        }

        struct Signer: Decodable { let card: Data }
        struct Confirmation: Decodable { let bytes: Data; let preimageHash: String }

        let rows: Rows
        let signer: Signer
        let confirmation: Confirmation
    }

    private func load() throws -> File {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "sync", withExtension: "json"))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    /// The table's link: session `ID("session")`, QR secret bytes 0…31, expiry 1,800,000,300,
    /// member `ID("M")` with card 8,570 × M, library `ID("library")`.
    static func tableLink() throws -> SyncEnrollmentLink {
        let qr = try PairingQRPayload(sessionID: PairingSessionID(rawValue: PairingVectorTests.id("session"))!, secret: Data(0...31),
                                      qrExpiry: UnixTime.date(1_800_000_300), initiatorID: T.device("M"),
                                      cardCommitment: PairingQRPayload.commitment(to: Data(repeating: 77, count: 8_570)))
        return SyncEnrollmentLink(pairing: qr, libraryID: T.library)
    }

    func testTableRows() throws {
        let rows = try load().rows
        let link = try Self.tableLink()
        XCTAssertEqual(link.bytes.count, SyncEnrollmentLink.byteCount)
        XCTAssertEqual(link.bytes.prefix(105), link.pairing.bytes, "the first 105 bytes are ADR 0015's payload")
        XCTAssertEqual(Data(SHA256.hash(data: link.bytes)).hex, rows.linkHash)
        XCTAssertEqual(link.text.utf8.count, rows.linkTextLength)
        XCTAssertLessThanOrEqual(link.text.utf8.count, PairingQRPayload.maximumTextLength)
        XCTAssertEqual(try SyncEnrollmentLink(text: link.text), link)

        let joinerSecret = Data((0...31).reversed())
        let commitment = PairingDerivation.commitment(sessionID: link.sessionID, secret: joinerSecret)
        XCTAssertEqual(commitment.hex, rows.joinerCommitment)
        let transcript = SyncEnrollmentDerivation.transcript(link: link.bytes, joinerCard: Data(repeating: 74, count: 8_570),
                                                             commitment: commitment, memberCard: Data(repeating: 77, count: 8_570),
                                                             nonce: Data(repeating: 78, count: 32), joinerSecret: joinerSecret)
        XCTAssertEqual(transcript.rawValue.hex, rows.transcript)
        XCTAssertEqual(SyncEnrollmentDerivation.joinerCode(qrSecret: Data(0...31), transcript: transcript).formatted, rows.joinerCode)
        XCTAssertEqual(SyncEnrollmentDerivation.memberCode(qrSecret: Data(0...31), transcript: transcript).formatted, rows.memberCode)
        XCTAssertEqual(SyncEnrollmentDerivation.enrollmentTag(transcript: transcript).rawValue.hex, rows.enrollmentTag)
        let preimage = SyncEnrollmentDerivation.confirmationBytes(libraryID: T.library, joinerID: T.device("J"), transcript: transcript)
        XCTAssertEqual(preimage.count, 103)
        XCTAssertEqual(Data(SHA256.hash(data: preimage)).hex, rows.confirmationHash)
        XCTAssertEqual(SyncEnrollmentDerivation.deadline(qrExpiry: link.qrExpiry), UnixTime.date(1_800_000_300 + 24 * 60 * 60))
    }

    func testIndependentSignedConfirmationVerifiesWithLowS() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let file = try load()
        let card = try DeviceCard(bytes: file.signer.card)
        let transcript = try XCTUnwrap(SyncDigest(rawValue: T.bytes(hex: file.rows.transcript)))
        let confirmation = try SyncEnrollmentConfirmation(decoding: file.confirmation.bytes)
        XCTAssertEqual(confirmation.bytes, file.confirmation.bytes)
        XCTAssertEqual(confirmation.bytes.count, SyncEnrollmentConfirmation.byteCount)
        XCTAssertEqual(confirmation.joinerID, card.deviceID)
        XCTAssertEqual(confirmation.transcript, transcript)
        let preimage = SyncEnrollmentDerivation.confirmationBytes(libraryID: T.library, joinerID: card.deviceID, transcript: transcript)
        XCTAssertEqual(Data(SHA256.hash(data: preimage)).hex, file.confirmation.preimageHash)
        XCTAssertTrue(SyncSignature.hasLowS(confirmation.signature))
        // Each half on its own, under the card's approval keys.
        let curve = try P256.Signing.ECDSASignature(rawRepresentation: confirmation.signature.prefix(64))
        XCTAssertTrue(card.approvalPublicKey.isValidSignature(curve, for: preimage), "the ECDSA half")
        let lattice = try MLDSA65.PublicKey(rawRepresentation: XCTUnwrap(card.latticeKeys).approval)
        XCTAssertTrue(lattice.isValidSignature(Data(confirmation.signature.dropFirst(64)), for: preimage), "the ML-DSA half")
        let repeats = [
            (0..<20).filter { _ in card.approvalPublicKey.isValidSignature(curve, for: preimage) }.count,
            (0..<20).filter { _ in lattice.isValidSignature(Data(confirmation.signature.dropFirst(64)), for: preimage) }.count,
            (0..<20).filter { _ in confirmation.isValid(libraryID: T.library, transcript: transcript, joinerCard: card) }.count,
        ]
        XCTAssertEqual(repeats, [20, 20, 20], "ECDSA, ML-DSA and pair verifications that passed out of 20")
        XCTAssertTrue(confirmation.isValid(libraryID: T.library, transcript: transcript, joinerCard: card))

        // Another library or transcript, or the same pair with a high `s`, does not verify.
        XCTAssertFalse(confirmation.isValid(libraryID: T.id("other library"), transcript: transcript, joinerCard: card))
        XCTAssertFalse(confirmation.isValid(libraryID: T.library, transcript: T.digest("other transcript"), joinerCard: card))
        let high = SyncEnrollmentConfirmation(joinerID: card.deviceID, transcript: transcript, signature: Self.negatingS(confirmation.signature))
        XCTAssertTrue(HybridSignature.verify(high.signature, data: preimage, curve: card.approvalPublicKey, lattice: card.latticeKeys?.approval),
                      "n − s still verifies under ECDSA")
        XCTAssertFalse(high.isValid(libraryID: T.library, transcript: transcript, joinerCard: card), "sync readers refuse a high s")
        // Each half corrupted, and a message-key pair over the same bytes, are refused.
        for offset in [0, 63, 64, HybridSignature.byteCount - 1] {
            var signature = confirmation.signature
            signature[offset] ^= 1
            let corrupted = SyncEnrollmentConfirmation(joinerID: card.deviceID, transcript: transcript, signature: signature)
            XCTAssertFalse(corrupted.isValid(libraryID: T.library, transcript: transcript, joinerCard: card), "offset \(offset)")
        }
        XCTAssertFalse(HybridSignature.verify(confirmation.signature, data: preimage, curve: card.messagePublicKey,
                                              lattice: card.latticeKeys?.message), "the approval keys sign it, not the message keys")
    }

    func testRoleThreeLayoutIsStrictAndApartFromThePhonesConfirmation() throws {
        let bytes = try load().confirmation.bytes
        XCTAssertNoThrow(try SyncEnrollmentConfirmation(decoding: bytes))
        XCTAssertThrowsError(try PairingConfirmationPayload(decoding: bytes), "the phone's decoder refuses role 3")
        for role: UInt8 in [0, 1, 2, 4] {
            XCTAssertThrowsError(try SyncEnrollmentConfirmation(decoding: Data([role]) + bytes.dropFirst()), "role \(role)")
        }
        XCTAssertThrowsError(try SyncEnrollmentConfirmation(decoding: bytes.dropLast()))
        XCTAssertThrowsError(try SyncEnrollmentConfirmation(decoding: bytes + [0]))
    }

    func testEachParserRefusesTheOthersLink() throws {
        let link = try Self.tableLink()
        let phone = link.pairing
        XCTAssertEqual(phone.text.utf8.count, PairingQRPayload.textLength)
        XCTAssertThrowsError(try PairingQRPayload(text: link.text)) {
            XCTAssertEqual($0 as? PairingQRPayloadError, .malformed, "the iPhone requires 171 characters")
        }
        XCTAssertThrowsError(try SyncEnrollmentLink(text: phone.text)) {
            XCTAssertEqual($0 as? PairingQRPayloadError, .malformed, "the sync parser requires 194 characters")
        }
        XCTAssertThrowsError(try SyncEnrollmentLink(text: "https://askkey.sudohg.com/sync#" + link.text.dropFirst(PairingQRPayload.prefix.count))) {
            XCTAssertEqual($0 as? PairingQRPayloadError, .notAPairingCode)
        }
        func text(_ bytes: Data) -> String { PairingQRPayload.prefix + Base64URL.encode(bytes) }
        var otherPurpose = link.bytes
        otherPurpose[105] = 2
        var otherVersion = link.bytes
        otherVersion[0] = 1
        var lateExpiry = link.bytes
        lateExpiry.replaceSubrange(49..<57, with: SyncTestData.be(UInt64.max))
        for bytes in [otherPurpose, otherVersion, lateExpiry] {
            XCTAssertThrowsError(try SyncEnrollmentLink(text: text(bytes))) { XCTAssertEqual($0 as? PairingQRPayloadError, .malformed) }
        }
        // Padding, or a last character with its unused low bits set, is not the canonical text.
        XCTAssertThrowsError(try SyncEnrollmentLink(text: link.text + "="))
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        let last = try XCTUnwrap(alphabet.firstIndex(of: link.text.last!))
        XCTAssertEqual(last & 3, 0, "122 bytes leave two unused bits in the last character")
        XCTAssertThrowsError(try SyncEnrollmentLink(text: String(link.text.dropLast()) + String(alphabet[last | 1]))) {
            XCTAssertEqual($0 as? PairingQRPayloadError, .malformed)
        }
    }

    /// `s` replaced by `n − s`, computed here byte by byte.
    private static func negatingS(_ pair: Data) -> Data {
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
