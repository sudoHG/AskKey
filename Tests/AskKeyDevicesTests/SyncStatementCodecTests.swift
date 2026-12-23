@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

final class SyncStatementCodecTests: XCTestCase {
    private typealias T = SyncTestData

    func testEveryTypeRoundTripsAndVerifiesUnderTheSignersCard() async throws {
        let (identity, card) = try T.signer()
        let (_, joiner) = try T.signer()
        let (_, stranger) = try T.signer()
        let key = try T.recoveryKey()
        let departed = [T.departed("a"), T.departed("b")].sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) }
        let cases: [(SyncStatement.Body, approval: Bool)] = [
            (.found(.init(card: card, headID: T.id("head"), displayName: "  Studio Mac\u{202E}\n")), true),
            (.add(T.member(joiner), enrollmentTag: T.digest("tag"), enrollerHeadCounter: 5), true),
            (.remove(target: T.digest("target"), exposure: .lostOrOutOfControl, newEpoch: 2, departed: departed, recoveryKey: .keep), false),
            (.remove(target: T.digest("target"), exposure: .replacedOrReset, newEpoch: 3, departed: [], recoveryKey: .clear), false),
            (.remove(target: T.digest("target"), exposure: .replacedOrReset, newEpoch: 3, departed: departed,
                     recoveryKey: .replace(key.publicKeys)), true),
            (.leave(.joinCancelled, finalHead: nil), true),
            (.leave(.leaveSync, finalHead: .init(counter: 5, digest: T.digest("head"))), true),
            (.rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep), false),
            (.rotate(leaves: [T.digest("leave")], newEpoch: 4, departed: departed, recoveryKey: .clear), false),
            (.recovery(.set(key.publicKeys)), true),
            (.recovery(.replace(key.publicKeys, newEpoch: 5)), true),
            (.recovery(.remove(newEpoch: 6)), true),
        ]
        for (body, approval) in cases {
            let statement = try await T.statement(body, by: identity, recoveryKey: key)
            let parsed = try SyncStatement(bytes: statement.bytes)
            XCTAssertEqual(parsed, statement)
            XCTAssertEqual(parsed.body, body)
            XCTAssertEqual(parsed.body.requiresApproval, approval, "\(body.kind)")
            XCTAssertEqual(parsed.bytes.count, parsed.signedBytes.count + HybridSignature.byteCount * (approval ? 2 : 1))
            XCTAssertEqual(parsed.digest.rawValue, Data(SHA256.hash(data: SyncLabel.v1("statement digest") + parsed.signedBytes)))
            XCTAssertEqual(parsed.recordName.text, "s_" + Base32.encode(parsed.digest.rawValue))
            XCTAssertEqual(parsed.tip, .init(position: parsed.position, statementDigest: parsed.digest))
            XCTAssertTrue(parsed.hasValidSignatures(from: card), "\(body.kind)")
            XCTAssertFalse(parsed.hasValidSignatures(from: stranger), "\(body.kind)")
            XCTAssertEqual(parsed.recoveryAnchor != nil, body.recoveryKeysSet != nil)
            XCTAssertEqual(key.anchors(parsed, foundDigest: T.digest("found")), body.recoveryKeysSet != nil)
        }
        XCTAssertEqual(identity.approvalReasons.count, cases.filter(\.approval).count)
        // Display names are cleaned; lists, envelopes and departed entries are sorted.
        let found = try await T.statement(cases[0].0, by: identity)
        XCTAssertEqual(found.body.admitted?.displayName, "Studio Mac")
        let rotate = try await T.statement(.rotate(leaves: Array([T.digest("b"), T.digest("a")].sorted().reversed()), newEpoch: 2,
                                                   departed: Array(departed.reversed()), recoveryKey: .keep),
                                           by: identity, envelopes: [.init(recipient: T.digest("y"), digest: T.digest("1")),
                                                                     .init(recipient: T.digest("x"), digest: T.digest("2"))])
        XCTAssertEqual(rotate.body, .rotate(leaves: [T.digest("b"), T.digest("a")].sorted(), newEpoch: 2, departed: departed,
                                            recoveryKey: .keep))
        XCTAssertEqual(rotate.envelopes.map(\.recipient), [T.digest("y"), T.digest("x")].sorted())
    }

    func testRawLayoutsFromTheSpecificationParse() throws {
        let raw = try Raw.presets()
        let found = try SyncStatement(bytes: raw.found.bytes)
        XCTAssertEqual(found.body, .found(.init(card: raw.card, headID: T.id("head"), displayName: "Studio Mac")))
        XCTAssertEqual(found.position, 0)
        XCTAssertEqual(try SyncStatement(bytes: raw.add.bytes).body,
                       .add(.init(card: raw.card, headID: T.id("head"), displayName: "Studio Mac"), enrollmentTag: T.digest("tag"),
                            enrollerHeadCounter: 5))
        XCTAssertEqual(try SyncStatement(bytes: raw.remove.bytes).body,
                       .remove(target: T.digest("target"), exposure: .lostOrOutOfControl, newEpoch: 2, departed: [], recoveryKey: .keep))
        XCTAssertEqual(try SyncStatement(bytes: raw.leave.bytes).body, .leave(.leaveSync, finalHead: .init(counter: 5, digest: T.digest("head"))))
        XCTAssertEqual(try SyncStatement(bytes: raw.rotate.bytes).body, .rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep))
        let recovery = try SyncStatement(bytes: raw.recovery.bytes)
        XCTAssertEqual(recovery.body, .recovery(.set(raw.keys)))
        XCTAssertEqual(recovery.recoveryAnchor, T.digest("anchor").rawValue)
        XCTAssertEqual(recovery.recoveryEnvelope, T.digest("recovery envelope"))
        XCTAssertEqual(recovery.envelopes, [])
        XCTAssertEqual(try SyncStatement(bytes: raw.remove.bytes).envelopes, [.init(recipient: T.digest("signer"), digest: T.digest("envelope 0"))])
    }

    func testStatementRulesAreRefused() throws {
        let raw = try Raw.presets()
        let (_, phone) = try T.signer(platform: .iOS)
        let (low, high) = [T.digest("a"), T.digest("b")].sorted().pair
        let entry = { (name: String) in T.departed(name).bytes }
        let entries = [entry("a"), entry("b")].sorted { $0.lexicographicallyPrecedes($1) }
        let keysAndAnchor = raw.keys.bytes + T.digest("anchor").rawValue
        var variants: [(String, Raw)] = []
        func variant(_ name: String, _ base: Raw, _ change: (inout Raw) -> Void) {
            var copy = base
            change(&copy)
            variants.append((name, copy))
        }
        variant("format 0", raw.found) { $0.format = 0 }
        variant("type 0", raw.leave) { $0.kind = 0 }
        variant("type 7", raw.leave) { $0.kind = 7 }
        variant("Found at 1", raw.found) { $0.position = 1 }
        variant("Found with a predecessor", raw.found) { $0.predecessor = T.digest("pred") }
        variant("Found with a signer", raw.found) { $0.signer = T.digest("signer") }
        variant("Add at 0", raw.add) { $0.position = 0 }
        variant("Add without a predecessor", raw.add) { $0.predecessor = .zero }
        variant("Add without a signer", raw.add) { $0.signer = .zero }
        variant("Found without an envelope", raw.found) { $0.recipients = [] }
        variant("Found with two envelopes", raw.found) { $0.recipients = [.zero, .zero] }
        variant("Add to a member", raw.add) { $0.recipients = [T.digest("signer")] }
        variant("Leave with an envelope", raw.leave) { $0.recipients = [T.digest("signer")] }
        variant("Recovery 1 with an envelope", raw.recovery) { $0.recipients = [T.digest("signer")] }
        variant("Remove without envelopes", raw.remove) { $0.recipients = [] }
        variant("Rotate without envelopes", raw.rotate) { $0.recipients = [] }
        variant("Rotate to zeros", raw.rotate) { $0.recipients = [.zero, low] }
        variant("unsorted envelopes", raw.rotate) { $0.recipients = [high, low] }
        variant("duplicate envelopes", raw.rotate) { $0.recipients = [low, low] }
        variant("Remove to its target", raw.remove) { $0.recipients = [T.digest("target")] }
        variant("Remove of its signer", raw.remove) { $0.signer = T.digest("target"); $0.recipients = [low] }
        variant("Remove of zeros", raw.remove) { $0.body.replaceSubrange(0..<32, with: Data(count: 32)) }
        variant("Found with a recovery envelope", raw.found) { $0.recoveryEnvelope = low }
        variant("Add with a recovery envelope", raw.add) { $0.recoveryEnvelope = low }
        variant("Leave with a recovery envelope", raw.leave) { $0.recoveryEnvelope = low }
        variant("Recovery 1 without one", raw.recovery) { $0.recoveryEnvelope = .zero }
        variant("Recovery 3 with one", raw.recovery) { $0.body = Raw.recovery(3, epoch: 2); $0.recipients = [low]; $0.recoveryEnvelope = low }
        variant("Remove clearing with one", raw.remove) { $0.body = Raw.remove(action: 1); $0.recoveryEnvelope = low }
        variant("Rotate clearing with one", raw.rotate) { $0.body = Raw.rotate(action: 1); $0.recoveryEnvelope = low }
        variant("Remove replacing without one", raw.remove) { $0.body = Raw.remove(action: 2, keys: keysAndAnchor); $0.pairs = 2 }
        variant("Remove replacing without approval", raw.remove) {
            $0.body = Raw.remove(action: 2, keys: keysAndAnchor)
            $0.recoveryEnvelope = low
        }
        variant("Remove to epoch 1", raw.remove) { $0.body = Raw.remove(epoch: 1) }
        variant("Rotate to epoch 0", raw.rotate) { $0.body = Raw.rotate(epoch: 0) }
        variant("Recovery 2 to epoch 1", raw.recovery) { $0.body = Raw.recovery(2, epoch: 1, keysAndAnchor); $0.recipients = [low] }
        variant("Recovery 1 with an epoch", raw.recovery) { $0.body = Raw.recovery(1, epoch: 2, keysAndAnchor) }
        variant("Recovery 1 without keys", raw.recovery) { $0.body = Raw.recovery(1, epoch: 0) }
        variant("Recovery 1 without its anchor", raw.recovery) { $0.body = Raw.recovery(1, epoch: 0, raw.keys.bytes) }
        variant("Recovery 1 with invalid keys", raw.recovery) {
            $0.body = Raw.recovery(1, epoch: 0, Data(repeating: 65, count: 33) + raw.keys.bytes.suffix(1_184) + Data(count: 32))
        }
        variant("Recovery action 0", raw.recovery) { $0.body = Raw.recovery(0, epoch: 0, keysAndAnchor) }
        variant("Recovery action 4", raw.recovery) { $0.body = Raw.recovery(4, epoch: 2); $0.recipients = [low]; $0.recoveryEnvelope = .zero }
        variant("exposure 0", raw.remove) { $0.body = Raw.remove(exposure: 0) }
        variant("exposure 3", raw.remove) { $0.body = Raw.remove(exposure: 3) }
        variant("Remove action 3", raw.remove) { $0.body = Raw.remove(action: 3) }
        variant("Rotate action 2", raw.rotate) { $0.body = Raw.rotate(action: 2, keys: keysAndAnchor); $0.recoveryEnvelope = low }
        variant("unsorted departed", raw.remove) { $0.body = Raw.remove(departed: entries.reversed()) }
        variant("duplicate departed", raw.remove) { $0.body = Raw.remove(departed: [entries[0], entries[0]]) }
        variant("departed count past the body", raw.rotate) { $0.body = Data([0]) + T.be(UInt32(2)) + T.be(UInt32.max) + [0] }
        variant("unsorted Leaves", raw.rotate) { $0.body = Raw.rotate(leaves: [high, low]) }
        variant("duplicate Leaves", raw.rotate) { $0.body = Raw.rotate(leaves: [low, low]) }
        variant("a zero Leave", raw.rotate) { $0.body = Raw.rotate(leaves: [.zero]) }
        variant("reason 0", raw.leave) { $0.body[0] = 0 }
        variant("reason 5", raw.leave) { $0.body[0] = 5 }
        variant("a final head without a digest", raw.leave) { $0.body = Data([1]) + T.be(UInt64(5)) + Data(count: 32) }
        variant("a final digest without a counter", raw.leave) { $0.body = Data([1]) + T.be(UInt64(0)) + T.digest("head").rawValue }
        variant("a name not UTF-8", raw.found) { $0.body = Raw.member(raw.card, name: Data([0xFF])) }
        variant("a name not cleaned", raw.found) { $0.body = Raw.member(raw.card, name: Data(" Studio Mac".utf8)) }
        variant("a name with a control character", raw.found) { $0.body = Raw.member(raw.card, name: Data("Studio\u{7}Mac".utf8)) }
        variant("a name over 256 bytes", raw.found) { $0.body = Raw.member(raw.card, name: Data(repeating: 97, count: 257)) }
        variant("an iPhone card", raw.found) { $0.body = Raw.member(phone) }
        variant("a forged card", raw.add) { $0.body[8_000] ^= 1 }
        variant("a trailing body byte", raw.leave) { $0.body += [0] }
        variant("a body length past the bytes", raw.leave) { $0.bodyCount = UInt32($0.body.count + 1) }
        variant("Found without its approval pair", raw.found) { $0.pairs = 1 }
        variant("Rotate with an approval pair", raw.rotate) { $0.pairs = 2 }
        variant("a trailing byte", raw.remove) { $0.trailing = Data([0]) }
        for (name, base) in [("Found", raw.found), ("Add", raw.add), ("Remove", raw.remove), ("Leave", raw.leave),
                             ("Rotate", raw.rotate), ("Recovery", raw.recovery)] {
            XCTAssertNoThrow(try SyncStatement(bytes: base.bytes), name)
        }
        for (name, raw) in variants {
            XCTAssertThrowsError(try SyncStatement(bytes: raw.bytes), name) { XCTAssertEqual($0 as? SyncRecordError, .malformed, name) }
        }
        T.assertRefused(try SyncStatement(bytes: Data(count: SyncSealing.maximumSealedCount(for: .member) - SyncSealing.overhead + 1)))
    }

    func testTheBodyLimitIsEightMiBOfCompleteBody() async throws {
        let raw = try Raw.presets()
        // A Remove body is 42 bytes plus 80 per departed entry: 104,857 entries fit in 8 MiB, 104,858 do not.
        let entries = (0..<UInt32(104_858)).map {
            T.digest("target").rawValue + Data(count: 12) + T.be($0) + T.digest("version").rawValue
        }
        var fits = raw.remove
        fits.body = Raw.remove(departed: Array(entries.dropLast()))
        var over = raw.remove
        over.body = Raw.remove(departed: entries)
        XCTAssertEqual(fits.body.count, SyncStatement.maximumBodyCount - 6)
        XCTAssertEqual(over.body.count, SyncStatement.maximumBodyCount + 74)
        // Both bodies are complete and both statements fit the sealed record's limit, so only the body limit differs.
        XCTAssertLessThanOrEqual(over.bytes.count, SyncSealing.maximumSealedCount(for: .member) - SyncSealing.overhead)
        XCTAssertEqual(try SyncStatement(bytes: fits.bytes).body.departed.count, 104_857)
        T.assertRefused(try SyncStatement(bytes: over.bytes))
        // The writer refuses the larger body before signing: a signing attempt would throw the identity's error.
        let (identity, _) = try T.signer()
        identity.messageSigningError = .unusable
        let departed = (0..<UInt32(104_858)).map {
            SyncStatement.DepartedVersion(writerAdmission: T.digest("target"), itemID: SyncID(rawValue: Data(count: 12) + T.be($0))!,
                                          versionDigest: T.digest("version"))
        }
        do {
            _ = try await T.statement(.remove(target: T.digest("target"), exposure: .lostOrOutOfControl, newEpoch: 2,
                                              departed: departed, recoveryKey: .keep), by: identity)
            XCTFail("an oversized body was signed")
        } catch {
            XCTAssertEqual(error as? SyncRecordError, .malformed)
        }
    }

    /// The longest prefix of the sorted entries that the rest of the body leaves room for, each of them once.
    func testAListOverTheBodyLimitKeepsItsLongestPrefix() throws {
        func entry(_ index: UInt32) -> SyncStatement.DepartedVersion {
            .init(writerAdmission: T.digest("target"), itemID: SyncID(rawValue: Data(count: 12) + T.be(index))!, versionDigest: T.digest("version"))
        }
        let sorted = (0..<UInt32(104_900)).map(entry), stale = [entry(200_000)]
        // Only the second of each pair is filled, which takes seconds.
        func bodies(_ departed: [SyncStatement.DepartedVersion]) throws -> [(SyncStatement.Body, room: Int)] {
            let leaves = ["first", "second"].map(T.digest).sorted(), key = try T.recoveryKey().publicKeys
            return [
                (.rotate(leaves: [leaves[0]], newEpoch: 2, departed: departed, recoveryKey: .clear), 104_857),
                (.rotate(leaves: leaves, newEpoch: 2, departed: departed, recoveryKey: .keep), 104_856),
                (.remove(target: T.digest("target"), exposure: .replacedOrReset, newEpoch: 3, departed: departed, recoveryKey: .keep), 104_857),
                (.remove(target: T.digest("target"), exposure: .lostOrOutOfControl, newEpoch: 3, departed: departed, recoveryKey: .replace(key)), 104_841)
            ]
        }
        let few = try bodies(Array(sorted.prefix(3)))
        for (index, body) in try bodies(stale).enumerated() {
            XCTAssertEqual(body.0.listing(sorted.prefix(3).reversed() + sorted.prefix(2)), few[index].0)
            guard index % 2 == 1 else { continue }
            let full = body.0.listing(sorted.reversed())
            XCTAssertEqual(full.departed.count, body.room)
            XCTAssertEqual(full.departed, Array(sorted.prefix(body.room)))
        }
        let leave = SyncStatement.Body.leave(.leaveSync, finalHead: nil)
        XCTAssertEqual(leave.listing(sorted.prefix(1)), leave)
    }

    func testEachPairVerifiesUnderItsOwnKeysAndLabel() async throws {
        let (identity, card) = try T.signer()
        let (other, otherCard) = try T.signer()
        let leave = try await T.statement(.leave(.leaveSync, finalHead: nil), by: identity)
        let signed = leave.signedBytes
        let message = leave.bytes.subdata(in: signed.count..<(signed.count + HybridSignature.byteCount))
        let approval = Data(leave.bytes.suffix(HybridSignature.byteCount))
        XCTAssertTrue(SyncSignature.hasLowS(message) && SyncSignature.hasLowS(approval))
        let messageKeysOverApproval = try SyncSignature.signWithMessageKey(signed, label: SyncLabel.v1("statement approval"),
                                                                            identity: identity)
        let pairs: [[Data]] = [[approval, message], [message, message], [message, messageKeysOverApproval],
                               [Self.negatingS(message), approval], [message, Self.negatingS(approval)]]
        var candidates: [Data] = pairs.map { signed + $0[0] + $0[1] }
        for offset in [0, 64, HybridSignature.byteCount, HybridSignature.byteCount + 64] {
            var bytes = leave.bytes
            bytes[signed.count + offset] ^= 1
            candidates.append(bytes)
        }
        for (index, bytes) in candidates.enumerated() {
            XCTAssertFalse(try SyncStatement(bytes: bytes).hasValidSignatures(from: card), "candidate \(index)")
        }
        // High `s` is still valid ECDSA, so only the sync rule refuses it.
        XCTAssertTrue(HybridSignature.verify(Self.negatingS(message), data: SyncLabel.v1("statement") + signed,
                                             curve: card.messagePublicKey, lattice: card.latticeKeys?.message))
        // A Found verifies only under the card it carries, even when its signer's own card verifies the pairs.
        let found = try await T.statement(.found(T.member(otherCard)), by: identity)
        XCTAssertFalse(found.hasValidSignatures(from: card))
        XCTAssertFalse(found.hasValidSignatures(from: otherCard))
        let ownFound = try await T.statement(.found(T.member(otherCard)), by: other)
        XCTAssertTrue(ownFound.hasValidSignatures(from: otherCard))
        // A Rotate carries only its message pair.
        let rotate = try await T.statement(.rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep), by: identity)
        XCTAssertTrue(rotate.hasValidSignatures(from: card))
        XCTAssertEqual(identity.approvalReasons, ["sign", "sign"])
    }

    func testRecordsBindTheirNameLibraryAndEnrollmentTag() async throws {
        let (identity, _) = try T.signer()
        let (_, joiner) = try T.signer()
        let key = SymmetricKey(data: Data(repeating: 75, count: 32))
        let add = try await T.statement(.add(T.member(joiner), enrollmentTag: T.digest("tag"), enrollerHeadCounter: 5), by: identity)
        let leave = try await T.statement(.leave(.leaveSync, finalHead: nil), by: identity)
        let sealed = try add.sealed(membershipRecordKey: key)
        let tag = T.digest("tag").rawValue
        func open(_ sealed: Data, _ name: SyncRecordName, library: SyncID = T.library, format: Int64 = 1, epoch: Int64 = 0,
                  tag: Data? = tag) throws -> SyncOpened<SyncStatement> {
            try SyncStatement.open(record: sealed, name: name, libraryID: library, formatVersion: format, epoch: epoch,
                                   enrollmentTag: tag, membershipRecordKey: key)
        }
        XCTAssertEqual(try open(sealed, add.recordName), .current(add))
        XCTAssertEqual(try open(try leave.sealed(membershipRecordKey: key), leave.recordName, tag: nil), .current(leave))
        // A member holding the key can seal a statement under another name or library; the binding refuses it.
        let elsewhere = SyncRecordName.statement(leave.digest)
        let library = T.id("other library")
        T.assertRefused(try open(try SyncSealing.seal(add.bytes, key: key, libraryID: T.library, name: elsewhere, epoch: 0), elsewhere),
                        .wrongBinding)
        T.assertRefused(try open(try SyncSealing.seal(add.bytes, key: key, libraryID: library, name: add.recordName, epoch: 0),
                                 add.recordName, library: library), .wrongBinding)
        T.assertRefused(try open(sealed, add.recordName, tag: nil), .wrongBinding)
        T.assertRefused(try open(sealed, add.recordName, tag: T.digest("other").rawValue), .wrongBinding)
        T.assertRefused(try open(try leave.sealed(membershipRecordKey: key), leave.recordName), .wrongBinding)
        T.assertRefused(try open(sealed, .tip), .wrongBinding)
        T.assertRefused(try open(sealed, .item(T.id("item"))), .wrongBinding)
        T.assertRefused(try open(sealed, add.recordName, library: library), .doesNotOpen)
        T.assertRefused(try open(sealed, add.recordName, epoch: 1))
        T.assertRefused(try open(Data(count: SyncSealing.maximumSealedCount(for: .member) + 1), add.recordName))
        // Newer formats stop the chain without being opened or parsed.
        XCTAssertEqual(try open(sealed, add.recordName, format: 2), .newer)
        let newer = try SyncSealing.seal(Data([2]) + add.bytes.dropFirst(), key: key, libraryID: T.library, name: add.recordName,
                                         epoch: 0)
        XCTAssertEqual(try open(newer, add.recordName), .newer)
    }

    func testTheTip() throws {
        let key = SymmetricKey(data: Data(repeating: 75, count: 32))
        let tip = SyncStatement.Tip(position: 7, statementDigest: T.digest("statement"))
        XCTAssertEqual(tip.bytes, Data([1]) + T.be(UInt32(7)) + T.digest("statement").rawValue)
        XCTAssertEqual(try SyncStatement.Tip(bytes: tip.bytes), tip)
        for bytes in [tip.bytes + [0], tip.bytes.dropLast(), Data([0]) + tip.bytes.dropFirst(), Data()] {
            T.assertRefused(try SyncStatement.Tip(bytes: bytes))
        }
        func open(_ sealed: Data, _ name: SyncRecordName = .tip, format: Int64 = 1,
                  key: SymmetricKey = key) throws -> SyncOpened<SyncStatement.Tip> {
            try SyncStatement.Tip.open(record: sealed, name: name, libraryID: T.library, formatVersion: format, epoch: 0,
                                       membershipRecordKey: key)
        }
        let sealed = try tip.sealed(membershipRecordKey: key, libraryID: T.library)
        XCTAssertEqual(try open(sealed), .current(tip))
        T.assertRefused(try open(sealed, .statement(T.digest("statement"))), .wrongBinding)
        T.assertRefused(try open(sealed, key: SymmetricKey(data: Data(repeating: 76, count: 32))), .doesNotOpen)
        XCTAssertEqual(try open(sealed, format: 2), .newer)
        let newer = try SyncSealing.seal(Data([2]) + tip.bytes.dropFirst(), key: key, libraryID: T.library, name: .tip, epoch: 0)
        XCTAssertEqual(try open(newer), .newer)
    }

    /// `s` replaced by `n − s`.
    static func negatingS(_ pair: Data) -> Data {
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

/// A statement's raw layout, written here from the specification independently of the codec, with
/// all-zero signature pairs for structural checks.
private struct Raw {
    typealias T = SyncTestData

    var format: UInt8 = 1
    var kind: UInt8
    var position: UInt32 = 1
    var predecessor = T.digest("pred")
    var signer = T.digest("signer")
    var body: Data
    var bodyCount: UInt32?
    var recipients = [T.digest("signer")]
    var recoveryEnvelope = SyncDigest.zero
    var pairs = 1
    var trailing = Data()

    var bytes: Data {
        let entries = recipients.enumerated().map { $0.element.rawValue + T.digest("envelope \($0.offset)").rawValue }
        let parts: [Data] = [
            Data([format, kind]), T.library.rawValue, T.be(position), predecessor.rawValue, signer.rawValue,
            T.be(UInt64(1_800_000_000)), T.be(bodyCount ?? UInt32(body.count)), body, Data([UInt8(recipients.count)]),
            Data(entries.joined()), recoveryEnvelope.rawValue, Data(count: pairs * HybridSignature.byteCount), trailing,
        ]
        return Data(parts.joined())
    }

    static func member(_ card: DeviceCard, name: Data = Data("Studio Mac".utf8), add: Bool = false) -> Data {
        card.bytes + T.id("head").rawValue + (add ? T.digest("tag").rawValue + T.be(UInt64(5)) : Data()) + T.be(UInt32(name.count)) + name
    }

    static func rotation(epoch: UInt32, departed: [Data], action: UInt8, keys: Data) -> Data {
        T.be(epoch) + T.be(UInt32(departed.count)) + Data(departed.joined()) + Data([action]) + keys
    }

    static func remove(exposure: UInt8 = 1, epoch: UInt32 = 2, departed: [Data] = [], action: UInt8 = 0, keys: Data = Data()) -> Data {
        T.digest("target").rawValue + Data([exposure]) + rotation(epoch: epoch, departed: departed, action: action, keys: keys)
    }

    static func rotate(leaves: [SyncDigest] = [], epoch: UInt32 = 2, action: UInt8 = 0, keys: Data = Data()) -> Data {
        Data([UInt8(leaves.count)]) + Data(leaves.map(\.rawValue).joined()) + rotation(epoch: epoch, departed: [], action: action, keys: keys)
    }

    static func recovery(_ action: UInt8, epoch: UInt32, _ keys: Data = Data()) -> Data { Data([action]) + T.be(epoch) + keys }

    /// One valid statement of each type, and the card and recovery keys they carry.
    static func presets() throws -> (found: Raw, add: Raw, remove: Raw, leave: Raw, rotate: Raw, recovery: Raw,
                                     card: DeviceCard, keys: SyncRecoveryPublicKeys) {
        let (_, card) = try T.signer()
        let keys = try T.recoveryKey().publicKeys
        let creating: [SyncDigest] = [.zero]
        return (Raw(kind: 1, position: 0, predecessor: .zero, signer: .zero, body: member(card), recipients: creating, pairs: 2),
                Raw(kind: 2, body: member(card, add: true), recipients: creating, pairs: 2),
                Raw(kind: 3, body: remove()),
                Raw(kind: 4, body: Data([1]) + T.be(UInt64(5)) + T.digest("head").rawValue, recipients: [], pairs: 2),
                Raw(kind: 5, body: rotate()),
                Raw(kind: 6, body: recovery(1, epoch: 0, keys.bytes + T.digest("anchor").rawValue), recipients: [],
                    recoveryEnvelope: T.digest("recovery envelope"), pairs: 2),
                card, keys)
    }
}

extension SyncTestData {
    /// A software Mac or iPhone with a frozen hybrid card.
    static func signer(platform: DevicePlatform) throws -> (SoftwareDeviceIdentity, DeviceCard) {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let identity = SoftwareDeviceIdentity()
        try identity.freeze(platform: platform)
        return (identity, try XCTUnwrap(identity.frozenCard))
    }

    static func recoveryKey(secret: Data = Data(0..<16), library: SyncID = library) throws -> SyncRecoveryKey {
        guard #available(macOS 26, *) else { throw XCTSkip("Recovery keys require macOS 26") }
        return try SyncRecoveryKey(secret: secret, libraryID: library)
    }

    static func member(_ card: DeviceCard) -> SyncStatement.Member {
        .init(card: card, headID: id("head"), displayName: "Studio Mac")
    }

    static func departed(_ name: String) -> SyncStatement.DepartedVersion {
        .init(writerAdmission: digest("target"), itemID: id(name), versionDigest: digest(name))
    }

    /// Signs a statement with what its type needs: Found at position 0; one envelope to the admission
    /// a Found or Add creates, one to `digest("signer")` for a statement that rotates, none otherwise;
    /// a recovery envelope where keys are set; anchors over `digest("found")`.
    static func statement(_ body: SyncStatement.Body, by identity: any DeviceIdentity, position: UInt32 = 1,
                          predecessor: SyncDigest = digest("pred"), envelopes: [SyncStatement.EnvelopeEntry]? = nil,
                          recoveryEnvelope: SyncDigest? = nil, recoveryKey: SyncRecoveryKey? = nil) async throws -> SyncStatement {
        let founding = body.kind == .found
        let creating = founding || body.kind == .add
        let defaultEnvelopes: [SyncStatement.EnvelopeEntry] = creating ? [.init(recipient: .zero, digest: digest("envelope"))]
            : body.newEpoch == nil ? [] : [.init(recipient: digest("signer"), digest: digest("envelope"))]
        return try await SyncStatement.make(
            libraryID: library, position: founding ? 0 : position, predecessor: founding ? .zero : predecessor,
            signer: founding ? .zero : digest("signer"), createdAt: UnixTime.date(1_800_000_000), body: body,
            envelopes: envelopes ?? defaultEnvelopes,
            recoveryEnvelope: recoveryEnvelope ?? (body.recoveryKeysSet == nil ? nil : digest("recovery envelope")),
            recoveryKey: recoveryKey, foundDigest: digest("found"), identity: identity, approvalReason: "sign")
    }
}

private extension Array where Element == SyncDigest {
    var pair: (SyncDigest, SyncDigest) { (self[0], self[1]) }
}
