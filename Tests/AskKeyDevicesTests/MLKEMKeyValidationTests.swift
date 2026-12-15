@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// FIPS 203 §7.2's encapsulation key check, and the places that accept an ML-KEM-768 key from
/// another device.
final class MLKEMKeyValidationTests: XCTestCase {
    override func setUpWithError() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("ML-KEM-768 requires macOS 26") }
    }

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    /// Where a v2 card's ML-KEM-768 key sits: after the header, three P-256 keys and the ML-DSA message key.
    private static let cardRecipientRange = 2_061..<3_245

    /// Coefficient `index` of the packed vector, read bit by bit as FIPS 203's ByteDecode12 defines it.
    private static func coefficient(_ index: Int, in key: Data) -> UInt16 {
        let bytes = [UInt8](key)
        return (0..<12).reduce(UInt16(0)) { value, bit in
            let position = index * 12 + bit
            return value | UInt16(bytes[position / 8] >> UInt8(position % 8) & 1) << UInt16(bit)
        }
    }

    /// `key` with coefficient `index` (0..<768) set to `value`, which may be up to 4,095.
    private static func setting(_ index: Int, to value: UInt16, in key: Data) -> Data {
        var bytes = [UInt8](key)
        for bit in 0..<12 {
            let position = index * 12 + bit
            let mask = UInt8(1) << UInt8(position % 8)
            bytes[position / 8] = value >> UInt16(bit) & 1 == 1 ? bytes[position / 8] | mask : bytes[position / 8] & ~mask
        }
        return Data(bytes)
    }

    private static func generatedKey() throws -> Data {
        guard #available(macOS 26, *) else { throw XCTSkip("ML-KEM-768 requires macOS 26") }
        return try MLKEM768.PrivateKey().publicKey.rawRepresentation
    }

    func testKeysCryptoKitGeneratesPass() throws {
        guard #available(macOS 26, *) else { return }
        for _ in 0..<16 {
            let key = try Self.generatedKey()
            XCTAssertTrue((0..<768).allSatisfy { Self.coefficient($0, in: key) < 3_329 })
            XCTAssertTrue(MLKEMKeyValidation.isValidEncapsulationKey(key))
            XCTAssertEqual(MLKEMKeyValidation.publicKey(key)?.rawRepresentation, key)
            // A slice that does not start at index 0, as `suffix` returns.
            XCTAssertTrue(MLKEMKeyValidation.isValidEncapsulationKey((Data([0xFF]) + key).dropFirst()))
        }
    }

    func testACoefficientOfQOrMoreFails() throws {
        guard #available(macOS 26, *) else { return }
        let key = try Self.generatedKey()
        for index in [0, 1, 2, 383, 384, 766, 767] {
            for value: UInt16 in [0, 1, 3_328, 3_329, 3_330, 4_095] {
                let changed = Self.setting(index, to: value, in: key)
                XCTAssertEqual(Self.coefficient(index, in: changed), value)
                XCTAssertEqual(MLKEMKeyValidation.isValidEncapsulationKey(changed), value < 3_329, "coefficient \(index) = \(value)")
                XCTAssertEqual(MLKEMKeyValidation.publicKey(changed) != nil, value < 3_329, "coefficient \(index) = \(value)")
            }
        }
        // Every 12-bit value, in the first and the last coefficient.
        for index in [0, 767] {
            for value in UInt16(0)...4_095 {
                XCTAssertEqual(MLKEMKeyValidation.isValidEncapsulationKey(Self.setting(index, to: value, in: key)), value < 3_329)
            }
        }
        // The 32-byte seed ρ after the vector is not checked.
        XCTAssertTrue(MLKEMKeyValidation.isValidEncapsulationKey(key.prefix(1_152) + Data(repeating: 0xFF, count: 32)))
    }

    func testAllOnesAndWrongLengthsFail() throws {
        guard #available(macOS 26, *) else { return }
        let key = try Self.generatedKey()
        let candidates = [Data(repeating: 0xFF, count: 1_184), Data(), key.prefix(1_152), key.dropLast(), key + [0],
                          key + key]
        for (index, candidate) in candidates.enumerated() {
            XCTAssertFalse(MLKEMKeyValidation.isValidEncapsulationKey(candidate), "candidate \(index)")
            XCTAssertNil(MLKEMKeyValidation.publicKey(candidate), "candidate \(index)")
        }
    }

    /// A card the identity signed itself, with `recipient` as its ML-KEM-768 key.
    private func card(signedBy identity: SoftwareDeviceIdentity, recipient: Data) throws -> Data {
        var bytes = Data(try DeviceCard.make(identity: identity, platform: .iOS, createdAt: now).bytes.prefix(DeviceCard.signedByteCount))
        bytes.replaceSubrange(Self.cardRecipientRange, with: recipient)
        return bytes + (try identity.signWithMessageKey(DomainLabel.deviceCard + bytes))
    }

    func testCardsAndPairingPayloadsWithAKeyThatFailsTheCheckAreRefused() throws {
        let identity = SoftwareDeviceIdentity()
        let lattice = try XCTUnwrap(identity.latticeKeys)
        let invalid = Self.setting(0, to: 3_329, in: lattice.recipient)
        XCTAssertThrowsError(try DeviceLatticeKeys(message: lattice.message, recipient: invalid, approval: lattice.approval)) {
            XCTAssertEqual($0 as? DeviceCardError, .malformed)
        }
        XCTAssertThrowsError(try DeviceLatticeKeys(message: lattice.message, recipient: Data(repeating: 0xFF, count: 1_184),
                                                   approval: lattice.approval)) {
            XCTAssertEqual($0 as? DeviceCardError, .malformed)
        }

        // A correctly signed card whose only defect is its ML-KEM-768 key. The same card with an
        // in-range coefficient parses, so the check is what refuses it.
        let refused = try card(signedBy: identity, recipient: invalid)
        let accepted = try card(signedBy: identity, recipient: Self.setting(0, to: 3_328, in: lattice.recipient))
        XCTAssertThrowsError(try DeviceCard(bytes: refused)) { XCTAssertEqual($0 as? DeviceCardError, .malformed) }
        XCTAssertEqual(try DeviceCard(bytes: accepted).latticeKeys?.recipient, accepted[Self.cardRecipientRange])

        // A pairing request carrying the card.
        let request = PairingRequestPayload(sessionID: .random(), card: try DeviceCard(bytes: accepted), commitment: Data(count: 32),
                                            displayName: "Phone").encoded
        var refusedRequest = request
        refusedRequest.replaceSubrange(16..<16 + DeviceCard.byteCount, with: refused)
        XCTAssertNoThrow(try PairingRequestPayload(decoding: request))
        XCTAssertThrowsError(try PairingRequestPayload(decoding: refusedRequest)) {
            XCTAssertEqual($0 as? DeviceMessageRefusal, .malformed)
        }
    }

    /// A stored list holding such a card is refused as a whole, like a list with any other invalid card.
    func testAStoredListWithSuchACardIsRefused() throws {
        let identity = SoftwareDeviceIdentity()
        let lattice = try XCTUnwrap(identity.latticeKeys)
        let accepted = try DeviceCard(bytes: try card(signedBy: identity, recipient: Self.setting(0, to: 3_328, in: lattice.recipient)))
        let refused = try card(signedBy: identity, recipient: Self.setting(0, to: 3_329, in: lattice.recipient))
        let owner = try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: now)
        let list = try PairedDeviceList(devices: [PairedDevice(card: accepted, pairingID: PairingID(rawValue: Data(repeating: 1, count: 16))!,
                                                               displayName: "Phone", pairedAt: now)])
        let stored = try list.serialized(owner: owner)
        XCTAssertEqual(try PairedDeviceList(serialized: stored, owner: owner), list)
        let text = try XCTUnwrap(String(data: stored, encoding: .utf8))
        XCTAssertEqual(text.components(separatedBy: accepted.bytes.base64EncodedString()).count, 2)
        let damaged = Data(text.replacingOccurrences(of: accepted.bytes.base64EncodedString(), with: refused.base64EncodedString()).utf8)
        XCTAssertThrowsError(try PairedDeviceList(serialized: damaged, owner: owner)) {
            XCTAssertEqual($0 as? PairedDeviceListError, .malformed)
        }
    }

    /// Both sealers parse the recipient's key with `publicKey(_:)` and refuse it when that returns
    /// nil. Every recipient they take, a card or recovery keys, is also parsed that way, so none can
    /// carry such a key.
    func testSealingRecipientsCannotCarryAKeyThatFailsTheCheck() throws {
        guard #available(macOS 26, *) else { return }
        let (_, card) = try SyncTestData.signer()
        let recipient = try XCTUnwrap(card.latticeKeys?.recipient)
        XCTAssertNotNil(MLKEMKeyValidation.publicKey(recipient))
        XCTAssertNil(MLKEMKeyValidation.publicKey(Self.setting(767, to: 3_329, in: recipient)))
        let lattice = try XCTUnwrap(card.latticeKeys)
        XCTAssertThrowsError(try DeviceLatticeKeys(message: lattice.message, recipient: Self.setting(767, to: 3_329, in: recipient),
                                                   approval: lattice.approval))
        let recovery = try SyncTestData.recoveryKey().publicKeys.bytes
        XCTAssertThrowsError(try SyncRecoveryPublicKeys(bytes: recovery.prefix(33)
                                                         + Self.setting(767, to: 3_329, in: Data(recovery.suffix(1_184))))) {
            XCTAssertEqual($0 as? SyncRecordError, .malformed)
        }
    }
}
