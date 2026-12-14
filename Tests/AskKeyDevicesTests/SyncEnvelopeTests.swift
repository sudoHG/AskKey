@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class SyncEnvelopeTests: XCTestCase {
    private typealias T = SyncTestData

    private static func keys(_ epochs: ClosedRange<UInt32> = 1...2) throws -> SyncLibraryKeys {
        try SyncLibraryKeys(membershipKey: SymmetricKey(data: Data(repeating: 75, count: 32)),
                            epochKeys: Dictionary(uniqueKeysWithValues: epochs.map { ($0, SymmetricKey(data: Data(repeating: UInt8($0 % 256), count: 32))) }))
    }

    private static func assertSameKeys(_ keys: SyncLibraryKeys, _ expected: SyncLibraryKeys, file: StaticString = #filePath,
                                       line: UInt = #line) {
        XCTAssertEqual(keys.membershipKey.data, expected.membershipKey.data, file: file, line: line)
        XCTAssertEqual(keys.epochKeys.mapValues(\.data), expected.epochKeys.mapValues(\.data), file: file, line: line)
    }

    func testAnAddEnvelopeOpensOnlyForItsJoinerAndTranscriptAndOnlyAtItsStatement() async throws {
        let (member, memberCard) = try T.signer()
        let (joiner, joinerCard) = try T.signer()
        let transcript = T.digest("transcript")
        let keys = try Self.keys()
        let envelope = try SyncEnvelope.seal(keys, position: 1, predecessor: T.digest("found"), libraryID: T.library,
                                             to: .member(joinerCard, transcript: transcript))
        XCTAssertEqual(envelope.bytes.count, SyncEnvelope.minimumByteCount + 36)
        XCTAssertEqual(envelope.digest.rawValue, Data(SHA256.hash(data: SyncLabel.v1("envelope digest") + envelope.bytes)))
        XCTAssertEqual(try SyncEnvelope(bytes: envelope.bytes), envelope)
        func add(position: UInt32 = 1, predecessor: SyncDigest = T.digest("found"),
                 listing digest: SyncDigest = envelope.digest) async throws -> SyncStatement {
            try await T.statement(.add(T.member(joinerCard), enrollmentTag: T.digest("tag"), enrollerHeadCounter: 1), by: member,
                                  position: position, predecessor: predecessor, envelopes: [.init(recipient: .zero, digest: digest)])
        }
        let opened = try envelope.open(identity: joiner, purpose: .member, transcript: transcript, libraryID: T.library)
        XCTAssertEqual(opened.position, 1)
        XCTAssertEqual(opened.predecessor, T.digest("found"))
        XCTAssertEqual(opened.envelopeDigest, envelope.digest)
        XCTAssertEqual(opened.membershipRecordKey.data,
                       SyncKeys.membershipRecordKey(membershipKey: keys.membershipKey, libraryID: T.library).data)
        let listing = try await add()
        Self.assertSameKeys(try opened.accept(listing, signerCard: memberCard), keys)
        // The keys are released only by the statement that lists the envelope, at its position.
        for statement in [try await add(position: 2), try await add(predecessor: T.digest("other")),
                          try await add(listing: T.digest("other envelope"))] {
            T.assertRefused(try opened.accept(statement, signerCard: memberCard), .wrongBinding)
        }
        T.assertRefused(try opened.accept(listing, signerCard: joinerCard), .wrongBinding)
        // Only the joiner, with `T`, in this library and for purpose 1, opens it.
        for (identity, purpose, bound, library) in [(joiner, SyncEnvelope.Purpose.member, nil, T.library),
                                                    (joiner, .member, T.digest("other"), T.library),
                                                    (joiner, .local, transcript, T.library),
                                                    (joiner, .member, transcript, T.id("other library")),
                                                    (member, .member, transcript, T.library),
                                                    (joiner, .recovery, transcript, T.library)] as [(SoftwareDeviceIdentity, SyncEnvelope.Purpose, SyncDigest?, SyncID)] {
            T.assertRefused(try envelope.open(identity: identity, purpose: purpose, transcript: bound, libraryID: library), .doesNotOpen)
        }
        for index in [1, 1_088, envelope.bytes.count - 1] {
            var bytes = envelope.bytes
            bytes[index] ^= 1
            T.assertRefused(try SyncEnvelope(bytes: bytes).open(identity: joiner, purpose: .member, transcript: transcript,
                                                                 libraryID: T.library), .doesNotOpen)
        }
        joiner.isUnusable = true
        XCTAssertThrowsError(try envelope.open(identity: joiner, purpose: .member, transcript: transcript, libraryID: T.library)) {
            XCTAssertEqual($0 as? DeviceIdentityError, .unusable)
        }
    }

    func testTheLayoutIsCheckedBeforeAnyKey() throws {
        let (_, card) = try T.signer()
        let envelope = try SyncEnvelope.seal(Self.keys(1...1), position: 0, predecessor: .zero, libraryID: T.library,
                                             to: .member(card, transcript: nil))
        XCTAssertEqual(envelope.bytes.count, SyncEnvelope.minimumByteCount)
        var otherFormat = envelope.bytes
        otherFormat[0] = 2
        var compressedKey = envelope.bytes
        compressedKey[1_089] = 2
        var offCurve = envelope.bytes
        offCurve[1_100] ^= 1
        for bytes in [envelope.bytes.dropLast(), envelope.bytes + [0], envelope.bytes + Data(count: 36 * 255), otherFormat,
                      compressedKey, offCurve, Data()] {
            T.assertRefused(try SyncEnvelope(bytes: bytes))
        }
    }

    func testRecoveryEnvelopesOpenOnlyWithTheirKeyAndBindTheirRecordName() async throws {
        let (identity, card) = try T.signer()
        let recovery = try T.recoveryKey()
        let keys = try Self.keys()
        let envelope = try SyncEnvelope.seal(keys, position: 3, predecessor: T.digest("pred"), libraryID: T.library,
                                             to: .recovery(recovery.publicKeys))
        let opened = try envelope.open(recoveryKey: recovery)
        XCTAssertEqual(opened.purpose, .recovery)
        let setting = try await T.statement(.recovery(.set(recovery.publicKeys)), by: identity, position: 3,
                                            recoveryEnvelope: envelope.digest, recoveryKey: recovery)
        Self.assertSameKeys(try opened.accept(setting, signerCard: card), keys)
        let other = try await T.statement(.recovery(.set(recovery.publicKeys)), by: identity, position: 3, recoveryKey: recovery)
        T.assertRefused(try opened.accept(other, signerCard: card), .wrongBinding)
        for key in [try T.recoveryKey(secret: Data(repeating: 1, count: 16)), try T.recoveryKey(library: T.id("other library"))] {
            T.assertRefused(try envelope.open(recoveryKey: key), .doesNotOpen)
        }
        T.assertRefused(try envelope.open(identity: identity, purpose: .member, transcript: nil, libraryID: T.library), .doesNotOpen)
        // The record is the envelope itself, named by its digest.
        XCTAssertEqual(envelope.recoveryRecordName.text, "r_" + Base32.encode(envelope.digest.rawValue))
        XCTAssertEqual(try SyncEnvelope(record: envelope.bytes, name: envelope.recoveryRecordName), envelope)
        for name in [SyncRecordName.recoveryEnvelope(T.digest("other")), .statement(envelope.digest), .tip] {
            T.assertRefused(try SyncEnvelope(record: envelope.bytes, name: name), .wrongBinding)
        }
    }

    func testALocalEnvelopeBindsTheMacsAdmissionAndNeedsNoListing() async throws {
        let (identity, card) = try T.signer()
        let admission = T.digest("admission")
        let keys = try Self.keys(2...4)
        let envelope = try SyncEnvelope.seal(keys, position: 4, predecessor: T.digest("pred"), libraryID: T.library,
                                             to: .local(card, admission: admission))
        let opened = try envelope.open(identity: identity, purpose: .local, transcript: admission, libraryID: T.library)
        let rotate = { (position: UInt32) in
            try await T.statement(.rotate(leaves: [], newEpoch: 4, departed: [], recoveryKey: .keep), by: identity, position: position)
        }
        Self.assertSameKeys(try opened.accept(try await rotate(4), signerCard: card), keys)
        let later = try await rotate(5)
        T.assertRefused(try opened.accept(later, signerCard: card), .wrongBinding)
        T.assertRefused(try envelope.open(identity: identity, purpose: .member, transcript: admission, libraryID: T.library),
                        .doesNotOpen)
        T.assertRefused(try envelope.open(identity: identity, purpose: .local, transcript: T.digest("other"), libraryID: T.library),
                        .doesNotOpen)
    }

    func testTheRecordsEnvelopesFieldFollowsTheStatementsOrder() async throws {
        let (identity, _) = try T.signer()
        let (_, first) = try T.signer()
        let (_, second) = try T.signer()
        let keys = try Self.keys()
        let envelopes = try [first, second].map {
            try SyncEnvelope.seal(keys, position: 1, predecessor: T.digest("pred"), libraryID: T.library, to: .member($0, transcript: nil))
        }
        let (low, high) = (min(T.digest("x"), T.digest("y")), max(T.digest("x"), T.digest("y")))
        let rotate = try await T.statement(.rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep), by: identity,
                                           envelopes: [.init(recipient: high, digest: envelopes[0].digest),
                                                       .init(recipient: low, digest: envelopes[1].digest)])
        let ordered = [envelopes[1], envelopes[0]]
        let field = try rotate.envelopesField(envelopes)
        var expected = Data([2])
        ordered.forEach { expected += T.be(UInt32($0.bytes.count)) + $0.bytes }
        XCTAssertEqual(field, expected)
        XCTAssertEqual(try rotate.envelopes(fromField: field), ordered)
        let stray = try SyncEnvelope.seal(keys, position: 1, predecessor: T.digest("pred"), libraryID: T.library,
                                          to: .member(first, transcript: nil))
        for given in [[envelopes[0]], [envelopes[0], stray], envelopes + [stray]] {
            T.assertRefused(try rotate.envelopesField(given), .wrongBinding)
        }
        var swapped = Data([2])
        envelopes.forEach { swapped += T.be(UInt32($0.bytes.count)) + $0.bytes }
        T.assertRefused(try rotate.envelopes(fromField: swapped), .wrongBinding)
        T.assertRefused(try rotate.envelopes(fromField: Data([1]) + field.dropFirst()), .wrongBinding)
        T.assertRefused(try rotate.envelopes(fromField: field + [0]))
        T.assertRefused(try rotate.envelopes(fromField: Data([2]) + T.be(UInt32(SyncEnvelope.maximumByteCount + 1))))
    }

    func testEnvelopesCarryOneTo255EpochsAndTheirPosition() async throws {
        let (identity, card) = try T.signer()
        let key = SymmetricKey(data: Data(count: 32))
        for epochs in [[:], [0: key], Dictionary(uniqueKeysWithValues: (1...256).map { (UInt32($0), key) })] as [[UInt32: SymmetricKey]] {
            T.assertRefused(try SyncLibraryKeys(membershipKey: key, epochKeys: epochs))
        }
        T.assertRefused(try SyncLibraryKeys(membershipKey: SymmetricKey(size: .bits128), epochKeys: [1: key]))
        let most = try Self.keys(1...255)
        let envelope = try SyncEnvelope.seal(most, position: 9, predecessor: T.digest("pred"), libraryID: T.library,
                                             to: .member(card, transcript: nil))
        XCTAssertEqual(envelope.bytes.count, SyncEnvelope.maximumByteCount)
        let opened = try envelope.open(identity: identity, purpose: .member, transcript: nil, libraryID: T.library)
        XCTAssertEqual(opened.position, 9)
        // Each of the 255 epochs comes back with its own key.
        let rotate = try await T.statement(.rotate(leaves: [], newEpoch: 255, departed: [], recoveryKey: .keep), by: identity,
                                           position: 9, envelopes: [.init(recipient: T.digest("signer"), digest: envelope.digest)])
        Self.assertSameKeys(try opened.accept(rotate, signerCard: card), most)
        for (position, predecessor) in [(UInt32(0), T.digest("pred")), (1, SyncDigest.zero)] {
            T.assertRefused(try SyncEnvelope.seal(most, position: position, predecessor: predecessor, libraryID: T.library,
                                                  to: .member(card, transcript: nil)))
        }
    }
}

extension SymmetricKey {
    var data: Data { withUnsafeBytes { Data($0) } }
}
