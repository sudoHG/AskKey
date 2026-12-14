@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class SyncRecoveryKeyTests: XCTestCase {
    private typealias T = SyncTestData

    func testKeysDependOnTheSecretAndTheLibrary() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Recovery keys require macOS 26") }
        let key = try T.recoveryKey()
        XCTAssertEqual(try T.recoveryKey().publicKeys, key.publicKeys)
        let others = [try T.recoveryKey(secret: Data(1...16)), try T.recoveryKey(library: T.id("other library"))]
        for other in others {
            XCTAssertNotEqual(other.publicKeys.bytes.prefix(33), key.publicKeys.bytes.prefix(33))
            XCTAssertNotEqual(other.publicKeys.bytes.suffix(1_184), key.publicKeys.bytes.suffix(1_184))
            XCTAssertNotEqual(other.publicKeys.recipientID, key.publicKeys.recipientID)
            XCTAssertNotEqual(other.anchorKey.data, key.anchorKey.data)
        }
        XCTAssertEqual(key.agreementKey.publicKey.compressedRepresentation, key.publicKeys.bytes.prefix(33))
        XCTAssertEqual(try MLKEM768.PrivateKey(seedRepresentation: key.latticeSeed, publicKey: nil).publicKey.rawRepresentation,
                       key.publicKeys.bytes.suffix(1_184))
        XCTAssertEqual(key.publicKeys.recipientID,
                       Data(SHA256.hash(data: SyncLabel.v1("recovery recipient") + key.publicKeys.bytes).prefix(16)))
        for secret in [Data(count: 15), Data(count: 17), Data()] {
            T.assertRefused(try SyncRecoveryKey(secret: secret, libraryID: T.library))
        }
        XCTAssertEqual(try SyncRecoveryPublicKeys(bytes: key.publicKeys.bytes), key.publicKeys)
        let lattice = key.publicKeys.bytes.suffix(1_184)
        let uncompressed = key.agreementKey.publicKey.x963Representation
        // A first coefficient of q = 3,329 fails FIPS 203's modulus check, which CryptoKit alone does not make.
        var unreduced = key.publicKeys.bytes
        unreduced[33] = 0x01
        unreduced[34] = unreduced[34] & 0xF0 | 0x0D
        for (index, bytes) in [Data(repeating: 65, count: 33) + lattice, key.publicKeys.bytes + [0], key.publicKeys.bytes.dropLast(),
                               uncompressed + lattice, key.publicKeys.bytes.prefix(33) + Data(repeating: 0xFF, count: 1_184),
                               unreduced].enumerated() {
            XCTAssertThrowsError(try SyncRecoveryPublicKeys(bytes: bytes), "candidate \(index)")
        }
    }

    func testTheAnchorBindsTheTransitionItsSignerAuthorized() async throws {
        let (identity, _) = try T.signer()
        let key = try T.recoveryKey()
        let set = try await T.statement(.recovery(.set(key.publicKeys)), by: identity, recoveryKey: key)
        let prefix = try XCTUnwrap(set.anchoredPrefix)
        XCTAssertEqual(prefix.count, 1_320)
        XCTAssertEqual(set.signedBytes.dropFirst(prefix.count).prefix(32), set.recoveryAnchor)
        XCTAssertEqual(set.recoveryAnchor,
                       Data(HMAC<SHA256>.authenticationCode(for: SyncLabel.v1("recovery anchor") + T.library.rawValue
                                                                + T.digest("found").rawValue + prefix, using: key.anchorKey)))
        XCTAssertTrue(key.anchors(set, foundDigest: T.digest("found")))
        XCTAssertFalse(key.anchors(set, foundDigest: T.digest("another found")))
        XCTAssertFalse(try T.recoveryKey(secret: Data(1...16)).anchors(set, foundDigest: T.digest("found")))
        // An anchor copied into a sibling on another predecessor, or by another signer, no longer fits.
        for range in [22..<54, 54..<86] {
            var sibling = set.bytes
            sibling.replaceSubrange(range, with: T.digest("sibling").rawValue)
            XCTAssertFalse(key.anchors(try SyncStatement(bytes: sibling), foundDigest: T.digest("found")))
        }
        // A replacing Remove carries its own anchor; a statement that sets no key has none.
        let replace = try await T.statement(.remove(target: T.digest("target"), exposure: .lostOrOutOfControl, newEpoch: 2,
                                                    departed: [], recoveryKey: .replace(key.publicKeys)), by: identity,
                                            recoveryKey: key)
        XCTAssertTrue(key.anchors(replace, foundDigest: T.digest("found")))
        let removal = try await T.statement(.recovery(.remove(newEpoch: 2)), by: identity, recoveryKey: key)
        XCTAssertNil(removal.recoveryAnchor)
        XCTAssertFalse(key.anchors(removal, foundDigest: T.digest("found")))
        // Signing refuses keys without their secret, another key's or another library's, or no Found digest.
        for other in [nil, try T.recoveryKey(secret: Data(1...16)), try T.recoveryKey(library: T.id("other library"))] {
            await Self.assertRefused {
                _ = try await T.statement(.recovery(.set(key.publicKeys)), by: identity, recoveryKey: other)
            }
        }
        await Self.assertRefused {
            _ = try await SyncStatement.make(libraryID: T.library, position: 1, predecessor: T.digest("pred"), signer: T.digest("signer"),
                                             createdAt: Date(), body: .recovery(.set(key.publicKeys)), envelopes: [],
                                             recoveryEnvelope: T.digest("envelope"), recoveryKey: key, foundDigest: nil,
                                             identity: identity, approvalReason: "sign")
        }
    }

    private static func assertRefused(file: StaticString = #filePath, line: UInt = #line,
                                      _ operation: () async throws -> Void) async {
        do {
            try await operation()
            XCTFail("not refused", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? SyncRecordError, .malformed, file: file, line: line)
        }
    }
}
