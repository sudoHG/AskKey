@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// Fixed vectors of ADR 0014 → Encodings, with the inputs the ADR lists;
/// the expected outputs come from an independent Python implementation
/// (hashlib) recorded in the pull request.
final class ApprovalVectorTests: XCTestCase {
    static let approver = DeviceID(rawValue: Data(0x10...0x1F))!
    static let requester = DeviceID(rawValue: Data(0x20...0x2F))!
    static let pairingID = PairingID(rawValue: Data(0x30...0x3F))!
    static let responseID = MessageID(rawValue: Data(0x40...0x4F))!
    static let requestDigest = Data(0x50...0x6F)

    static func bindingA(retransmission: String? = nil) throws -> Data {
        try ApprovalBinding.digest(requestID: "6F1C2A9E-4B3D-4E5F-8A7B-9C0D1E2F3A4B", operationID: "op-0001",
                                   credentialID: "7A8B9C0D-1E2F-4A3B-8C4D-5E6F7A8B9C0D",
                                   targetID: "7A8B9C0D-1E2F-4A3B-8C4D-5E6F7A8B9C0D", operation: "read",
                                   payloadDigest: String(repeating: "a", count: 64),
                                   readProjectionDigest: String(repeating: "b", count: 64),
                                   retransmissionDigest: retransmission)
    }

    func testBindingDigests() throws {
        XCTAssertEqual(try Self.bindingA().hex, "3839cd0356b3472297062c7e7a6725db645390424ebce95045dd2d58e7ffcba8")
        XCTAssertEqual(try Self.bindingA(retransmission: "").hex, try Self.bindingA().hex, "absent is the empty string")
        XCTAssertEqual(try Self.bindingA(retransmission: String(repeating: "C", count: 64)).hex,
                       "98d895c371613054ab87353da4e43f8f78799011075159c0aed4eb7eb25b7cbc", "no case folding")
        XCTAssertThrowsError(try ApprovalBinding.digest(requestID: String(repeating: "r", count: 4_097), operationID: "",
                                                        credentialID: "", targetID: "", operation: "read",
                                                        payloadDigest: nil, readProjectionDigest: nil,
                                                        retransmissionDigest: nil)) {
            XCTAssertEqual($0 as? ApprovalMessageError, .invalidDigest)
        }
        XCTAssertNoThrow(try ApprovalBinding.digest(requestID: String(repeating: "r", count: 4_096), operationID: "",
                                                    credentialID: "", targetID: "", operation: "read", payloadDigest: nil,
                                                    readProjectionDigest: nil, retransmissionDigest: nil))
    }

    func testReceiptID() {
        XCTAssertEqual(ApprovalReceipt.receiptID(for: Self.responseID).rawValue.hex, "dbc86501473a5a98746328a6309d6be8")
    }

    func testDecisionStatements() {
        let timed = ApprovalDecision.statement(approver: Self.approver, requester: Self.requester, pairingID: Self.pairingID, responseID: Self.responseID,
                                               requestDigest: Self.requestDigest, code: .timedAllowance,
                                               durationCeiling: 1_800)
        XCTAssertEqual(Data(SHA256.hash(data: timed)).hex, "afe8a9d86896ee30663f681abc9ced2e3e71b6781083f71e3643968563b09e30")
        XCTAssertEqual(timed.count, 134)
        let once = ApprovalDecision.statement(approver: Self.approver, requester: Self.requester, pairingID: Self.pairingID, responseID: Self.responseID,
                                              requestDigest: Self.requestDigest, code: .allowOnce, durationCeiling: 0)
        XCTAssertEqual(Data(SHA256.hash(data: once)).hex, "4fe25bcf792efb7352c6327ff5c51c7434f0a94b056135d64c407f0439b8133f")
    }

    // MARK: Requests

    static let vectorDisplay = ApprovalRequestDisplay(
        requesterName: "Codex", purpose: "", credentialName: "GitHub Token", commandLine: "./deploy.sh --prod",
        workingDirectory: "~/src/app", executableName: "deploy.sh",
        deliveryRows: [ApprovalDeliveryRow(kind: .environmentVariable, label: "", variable: "GITHUB_TOKEN")])

    static func vectorRequest(display: ApprovalRequestDisplay = vectorDisplay, offers: ApprovalOffers = .denyOrAllowOnce,
                              timed: UInt64 = 0) throws -> ApprovalRequest {
        try ApprovalRequest.build(display: display, pairingID: pairingID, responseID: responseID,
                                  bindingDigest: try bindingA(), deadline: 1_800_000_300, launchTime: 1_799_999_000,
                                  offers: offers, timedDuration: timed)
    }

    /// The inner message of ADR 0014's request-digest vector: its 3,373-byte
    /// signature slot holds 0x77 bytes, so it needs no signing.
    static func vectorInner(payload: Data) throws -> InnerMessage {
        var writer = ByteWriter()
        writer.append(2)
        writer.append(MessageKind.approvalRequest.rawValue)
        writer.append(requester.rawValue)
        writer.append(approver.rawValue)
        writer.append(Data(0x70...0x7F))
        writer.appendTime(1_800_000_000)
        writer.appendTime(1_800_000_600)
        writer.appendLengthPrefixed(payload)
        writer.append(Data(repeating: 0x77, count: 3373))
        return try InnerMessage(parsing: writer.data)
    }

    func testRequestDigestVector() throws {
        let request = try Self.vectorRequest()
        XCTAssertEqual(request.encoded.count, 191)
        XCTAssertEqual(request.shortened, [])
        XCTAssertEqual(request.offers, .denyOrAllowOnce)
        let inner = try Self.vectorInner(payload: request.encoded)
        XCTAssertEqual(inner.bytes.count, 3634)
        XCTAssertEqual(inner.digest.hex, "e4708b16afe070f09de924be269db93ef00f2e8dd4518ef187b6ad80d2ab4fb2")
        XCTAssertNil(request.checkTimes(sentAt: inner.sentAt, expiresAt: inner.expiresAt))

        let decoded = try ApprovalRequest(decoding: request.encoded)
        XCTAssertEqual(decoded, request)
        XCTAssertEqual(decoded.pairingID, Self.pairingID)
        XCTAssertEqual(decoded.responseID, Self.responseID)
        XCTAssertEqual(decoded.bindingDigest, try Self.bindingA())
        XCTAssertEqual(decoded.deadline, Date(timeIntervalSince1970: 1_800_000_300))
        XCTAssertEqual(decoded.launchTime, Date(timeIntervalSince1970: 1_799_999_000))
        XCTAssertEqual(decoded.timedDuration, 0)
        XCTAssertFalse(decoded.deliveryMetadataUnavailable)
        XCTAssertEqual([decoded.requesterName, decoded.purpose, decoded.credentialName, decoded.commandLine,
                        decoded.workingDirectory, decoded.executableName],
                       ["Codex", "", "GitHub Token", "./deploy.sh --prod", "~/src/app", "deploy.sh"])
        XCTAssertEqual(decoded.deliveryRows, Self.vectorDisplay.deliveryRows)
        XCTAssertEqual(request.encoded.subdata(in: 92..<96), Data([0, 0, 0, 5]), "the requester's length follows the 92 fixed bytes")
        XCTAssertEqual(request.encoded.subdata(in: 0..<17), Self.pairingID.rawValue + [2])
    }

    static func maximumDisplay(extra field: Int? = nil, longerFirstLabel: Bool = false) -> ApprovalRequestDisplay {
        let caps = [256, 1_024, 1_024, 6_144, 1_024, 256]
        let texts = caps.enumerated().map { String(repeating: "x", count: $1 + ($0 == field ? 1 : 0)) }
        var rows = Array(repeating: ApprovalDeliveryRow(kind: .environmentVariable, label: String(repeating: "L", count: 19),
                                                        variable: String(repeating: "V", count: 20)), count: 64)
        if longerFirstLabel { rows[0].label += "L" }
        return ApprovalRequestDisplay(requesterName: texts[0], purpose: texts[1], credentialName: texts[2],
                                      commandLine: texts[3], workingDirectory: texts[4], executableName: texts[5],
                                      deliveryRows: rows)
    }

    func testMaximumSizeRequestVectorSealsAndOpens() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        let request = try Self.vectorRequest(display: Self.maximumDisplay(), offers: .all, timed: 1_800)
        XCTAssertEqual(request.encoded.count, ApprovalRequest.maximumByteCount)
        XCTAssertEqual(request.encoded.count, 12_917)
        XCTAssertEqual(Data(SHA256.hash(data: request.encoded)).hex,
                       "7aa64cef0e7251ba018190eb7105c94ee0ad7bebfc9a68c157ab40e9a05d2534")
        XCTAssertEqual(request.shortened, [])
        XCTAssertEqual(request.offers, .all)
        XCTAssertEqual(request.deliveryRows.reduce(0) { $0 + $1.encodedByteCount }, 3_072)
        XCTAssertLessThan(request.encoded.count, InnerMessage.maximumPayloadByteCount)

        let mac = SoftwareDeviceIdentity()
        let phone = SoftwareDeviceIdentity()
        let sealed = try MessageCodec.seal(kind: .approvalRequest, payload: request.encoded, identity: mac,
                                           to: DeviceCard.make(identity: phone, platform: .iOS, createdAt: Date()), scope: Self.pairingID.rawValue,
                                           preSharedKey: nil, sentAt: 1_800_000_000, expiresAt: 1_800_000_600)
        XCTAssertEqual(sealed.envelope.body.count, 17_530)
        let now = Date(timeIntervalSince1970: 1_800_000_001)
        let routing = try MessageCodec.routing(of: sealed.envelope, ownID: phone.deviceID, now: now)
        let inner = try MessageCodec.open(sealed.envelope, routing: routing, ownID: phone.deviceID, identity: phone,
                                          scope: Self.pairingID.rawValue, preSharedKey: nil, now: now)
        XCTAssertEqual(try ApprovalRequest(decoding: inner.payload), request)
    }

    func testOneMoreByteShortensTheFieldAndOneMoreRowByteDropsTheLastRow() throws {
        let flags: [ApprovalShortenedFields] = [.requesterName, .purpose, .credentialName, .commandLine, .workingDirectory,
                                                .executableName]
        for (field, flag) in flags.enumerated() {
            let request = try Self.vectorRequest(display: Self.maximumDisplay(extra: field), offers: .all, timed: 1_800)
            XCTAssertEqual(request.shortened, flag, "field \(11 + field)")
            XCTAssertEqual(request.offers, .denyOnly, "a shortened field offers only Deny")
            XCTAssertEqual(request.timedDuration, 0)
            XCTAssertLessThanOrEqual(request.encoded.count, ApprovalRequest.maximumByteCount)
            XCTAssertTrue(try ApprovalRequest(decoding: request.encoded).shortened.contains(flag))
        }
        let dropped = try Self.vectorRequest(display: Self.maximumDisplay(longerFirstLabel: true), offers: .all, timed: 1_800)
        XCTAssertEqual(dropped.deliveryRows.count, 63, "the row that no longer fits is dropped")
        XCTAssertEqual(dropped.deliveryRows.first?.label.count, 20)
        XCTAssertEqual(dropped.shortened, .deliveryRows)
        XCTAssertEqual(dropped.offers, .denyOnly)
    }
}
