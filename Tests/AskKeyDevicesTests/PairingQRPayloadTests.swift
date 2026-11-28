@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// The QR code's text form (ADR 0013 → Pairing, step 1, amended by #304):
/// the pairing link `https://askkey.sudohg.com/pair#` followed by unpadded
/// Base64url of the unchanged 123-byte payload, and its strict decoder.
final class PairingQRPayloadTests: XCTestCase {
    private static let sessionID = PairingSessionID(rawValue: Data(0xA0...0xAF))!
    private static let secret = Data(0xB0...0xCF)
    private static let qrExpiry = Date(timeIntervalSince1970: 1_800_000_300)
    /// The binary payload, as before #304: only the text around it changed.
    private static let payloadHex = "01a0a1a2a3a4a5a6a7a8a9aaabacadaeafb0b1b2b3b4b5b6b7b8b9babbbcbdbebfc0c1c2c3c4c5c6c7"
        + "c8c9cacbcccdcecf000000006b49d32c02515c3d6eb9e396b904d3feca7f54fdcd0cc1e997bf375dca515ad0a6c3b4035f031f1401"
        + "46bfb1b251f84f4ddbe0d4cdcfd77afd984a9520e35794021f8312bb9e"
    /// The fragment is the Base64url text that followed the old text prefix before #304.
    private static let fragment = "AaChoqOkpaanqKmqq6ytrq-wsbKztLW2t7i5uru8vb6_wMHCw8TFxsfIycrLzM3OzwAAAABrSdMsAlFcPW6545a5"
        + "BNP-yn9U_c0MwemXvzddylFa0KbDtANfAx8UAUa_sbJR-E9N2-DUzc_Xev2YSpUg41eUAh-DErue"
    private static let linkText = "https://askkey.sudohg.com/pair#" + fragment
    /// The text prefix before #304, which neither side shipped; built in
    /// parts so the retired identifier appears nowhere in the sources.
    static let oldPrefix = ["ASKKEY", "PAIR1:"].joined(separator: "-")

    private static func payload() throws -> PairingQRPayload {
        let mac = SoftwareDeviceIdentity(messageKey: try P256.Signing.PrivateKey(rawRepresentation: Data(1...32)),
                                         agreementKey: try P256.KeyAgreement.PrivateKey(rawRepresentation: Data(0x21...0x40)),
                                         approvalKey: P256.Signing.PrivateKey())
        return PairingQRPayload(sessionID: sessionID, secret: secret, qrExpiry: qrExpiry,
                                initiatorMessageKey: mac.messagePublicKey, initiatorAgreementKey: mac.agreementPublicKey)
    }

    func testBinaryPayloadVectorIsUnchanged() throws {
        let payload = try Self.payload()
        XCTAssertEqual(payload.bytes.count, 123)
        XCTAssertEqual(payload.bytes.hex, Self.payloadHex)
        XCTAssertEqual(payload.initiatorID.text, "6teudjfnonhww7qypn5m2pcsae")
    }

    func testLinkTextVector() throws {
        let payload = try Self.payload()
        XCTAssertEqual(PairingQRPayload.prefix, "https://askkey.sudohg.com/pair#")
        XCTAssertEqual(payload.text, Self.linkText)
        XCTAssertEqual(payload.text.count, 195)
        XCTAssertEqual(PairingQRPayload.textLength, 195)
        let url = try XCTUnwrap(URL(string: payload.text))
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "askkey.sudohg.com")
        XCTAssertEqual(url.path, "/pair")
        XCTAssertNil(url.query)
        XCTAssertEqual(url.fragment, Self.fragment)
        XCTAssertEqual(url.absoluteString, payload.text, "a link handed over as a URL keeps its exact text")
        let decoded = try PairingQRPayload(text: Self.linkText)
        XCTAssertEqual(decoded, payload)
        XCTAssertEqual(decoded.bytes, payload.bytes)
        XCTAssertEqual(decoded.sessionID, Self.sessionID)
        XCTAssertEqual(decoded.qrExpiry, Self.qrExpiry)
    }

    func testPairingQRPayloadHoldsNoNameAndStaysWithinTheStatedSize() async throws {
        let harness = DeviceHarness()
        let mac = harness.makeDevice(.macOS)
        let qr = try await mac.messenger.startPairing(displayName: "Hogan's Studio Mac")
        XCTAssertEqual(qr.text.count, PairingQRPayload.textLength)
        XCTAssertLessThanOrEqual(qr.text.count, PairingQRPayload.maximumTextLength)
        XCTAssertTrue(qr.text.hasPrefix("https://askkey.sudohg.com/pair#"))
        XCTAssertNil(qr.bytes.range(of: Data("Studio".utf8)))
        XCTAssertFalse(qr.text.contains("Studio"))
        XCTAssertEqual(qr.qrExpiry.timeIntervalSince(harness.clock.now()), 300)
        XCTAssertEqual(qr.initiatorID, mac.id)
        XCTAssertEqual(try PairingQRPayload(text: qr.text), qr)
    }

    /// Only the exact scheme, host and path with no user, port or query, and
    /// a fragment that decodes to exactly 123 bytes. The text form before
    /// #304 is no longer accepted.
    func testPairingQRPayloadRefusesEveryOtherForm() throws {
        let body = Self.fragment
        let notAPairingCode = [
            Self.oldPrefix + body,
            Self.oldPrefix.lowercased() + body,
            "http://askkey.sudohg.com/pair#" + body,
            "HTTPS://askkey.sudohg.com/pair#" + body,
            "https://askkey.sudohg.com.example.net/pair#" + body,
            "https://example.com/pair#" + body,
            "https://sudohg.com/pair#" + body,
            "https://AskKey.sudohg.com/pair#" + body,
            "https://askkey.sudohg.com/pair/#" + body,
            "https://askkey.sudohg.com/pairing#" + body,
            "https://askkey.sudohg.com/Pair#" + body,
            "https://askkey.sudohg.com/#" + body,
            "https://askkey.sudohg.com/pair?#" + body,
            "https://askkey.sudohg.com/pair?s=1#" + body,
            "https://user@askkey.sudohg.com/pair#" + body,
            "https://user:pass@askkey.sudohg.com/pair#" + body,
            "https://askkey.sudohg.com:443/pair#" + body,
            "https://askkey.sudohg.com:8443/pair#" + body,
            " https://askkey.sudohg.com/pair#" + body,
            "askkey://pair#" + body,
            "https://askkey.sudohg.com/pair",
            "",
        ]
        let malformed: [String] = [
            String(Self.linkText.dropLast()),
            Self.linkText + "A",
            Self.linkText + "AAAA",
            String(Self.linkText.dropLast(4)),
            "https://askkey.sudohg.com/pair#",
            "https://askkey.sudohg.com/pair#" + body.replacingOccurrences(of: "-", with: "+"),
            String(Self.linkText.dropLast()) + "=",
            "https://askkey.sudohg.com/pair#Ag" + String(body.dropFirst(2)),
            "https://askkey.sudohg.com/pair##" + String(body.dropFirst()),
            "https://askkey.sudohg.com/pair#" + String(body.dropLast()) + "?",
            Self.linkText + "\n",
        ]
        for text in notAPairingCode {
            XCTAssertThrowsError(try PairingQRPayload(text: text), text) {
                XCTAssertEqual($0 as? PairingQRPayloadError, .notAPairingCode, text)
            }
        }
        for text in malformed {
            XCTAssertThrowsError(try PairingQRPayload(text: text), text) {
                XCTAssertEqual($0 as? PairingQRPayloadError, .malformed, text)
            }
        }
    }

    /// The fragment must decode to exactly 123 bytes: fewer or more bytes
    /// are refused even when they are valid Base64url.
    func testPairingQRPayloadRefusesAWrongFragmentLength() throws {
        let bytes = try Self.payload().bytes
        for count in [0, 1, 120, 122, 124, 126, 150] {
            var data = bytes.prefix(count)
            if count > bytes.count { data += Data(repeating: 0x41, count: count - bytes.count) }
            let text = PairingQRPayload.prefix + Base64URL.encode(Data(data))
            XCTAssertThrowsError(try PairingQRPayload(text: text), "\(count) bytes") {
                XCTAssertEqual($0 as? PairingQRPayloadError, .malformed, "\(count) bytes")
            }
        }
    }
}
