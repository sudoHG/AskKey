import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Finding the library that a recovery key opens, and reading it (credential-sync spec → Recovery key, rotation and restore).
final class SyncRestoreFlowTests: SyncRestoreTestCase {
    static let before = SyncID(rawValue: Data(repeating: 1, count: 16))!, after = SyncID(rawValue: Data(repeating: 9, count: 16))!

    /// Another library of the account: what is in this one, which its ID keeps every key from opening.
    func createOther(_ zone: SyncID) {
        server.createZone(zone)
        for record in server.records(in: Mac.libraryID) { server.insert(record, in: zone) }
    }

    var stagedRows: Int { get throws { try r.vault.store.readSyncTables { try $0.stagedRows(orderedBy: #""sequence""#) }.count } }

    // MARK: Finding

    /// The whole of it: what a member has is what the restore would bring, and it changes nothing on this Mac or in iCloud.
    func testTheKeyFindsItsLibraryAmongOthers() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        try a.create("SYNTHETIC-ONE")
        try a.create("SYNTHETIC-TWO", permission: .hidden)
        try a.recycle("SYNTHETIC-TWO")
        b.clock.advance(by: 60)
        for mac in [a, b, a] { try await mac.sync() }
        createOther(Self.before)
        createOther(Self.after)
        try await restore()
        for name in ["SYNTHETIC-HERE", "SYNTHETIC-GONE"] {
            _ = try r.vault.createTextCredential(.init(name: name, value: "synthetic"), using: .allow)
        }
        try r.recycle("SYNTHETIC-GONE")
        let there = server.records(in: Mac.libraryID), here = try r.credentials
        // As the person types it.
        let preview = try preview(try await find(written.groupedText.lowercased().replacingOccurrences(of: "-", with: " ")))
        XCTAssertEqual(preview.libraryID, Mac.libraryID)
        XCTAssertEqual(preview.members.sorted(), ["A", "B"])
        XCTAssertEqual(preview.lastActivity, b.clock.now())
        XCTAssertEqual([preview.credentialsHere, preview.decisionsEnding, preview.credentials, preview.openConflicts, preview.missing,
                        preview.needsUpdate], [2, 0, 2, 0, 0, 0])
        XCTAssertEqual("\(preview)", "SyncRestorePreview(members: 2, credentialsHere: 2, decisionsEnding: 0, credentials: 2, "
            + "openConflicts: 0, missing: 0, needsUpdate: 0)")
        XCTAssertEqual(scans.count, 2, "the search ends at the library that the key opens")
        XCTAssertEqual(server.records(in: Mac.libraryID), there)
        XCTAssertEqual(try r.credentials, here)
        XCTAssertNil(try r.vault.syncBinding())
        XCTAssertGreaterThan(try stagedRows, 0)
        await reader.stop()
        XCTAssertEqual(try stagedRows, 0)
        await assertThrows(SyncTransportError.stalePermit) { try await find() }
    }

    func testATypoIsSaidBeforeAnythingIsAsked() async throws {
        try await restorable("A")
        try await restore()
        r.transport.failNext(.libraryZones, with: .networkUnavailable)
        var text = Array(written.groupedText)
        text[0] = text[0] == "0" ? "1" : "0"
        await assertThrows(BackupRecoveryKeyError.checksumMismatch) { try await find(String(text)) }
        await assertThrows(BackupRecoveryKeyError.malformed) { try await find("ABCD") }
        XCTAssertEqual(scans, [])
        await assertThrows(SyncTransportError.networkUnavailable) { try await find() }
    }

    func testNoLibraryOpens() async throws {
        try await restore()
        let empty = try await find()
        XCTAssertEqual(empty, .doesNotOpen)
        try await restorable("A")
        let wrong = try await find(BackupRecoveryKey.generate().groupedText)
        XCTAssertEqual(wrong, .doesNotOpen)
        createOther(Self.before)
        server.deleteZone(Mac.libraryID)
        let gone = try await find()
        XCTAssertEqual(gone, .doesNotOpen)
    }

    /// The library that could not be read may be the one. Its error is no word on the key, whatever the others say, and a
    /// later library is still tried.
    func testALibraryThatCannotBeReadIsNoWrongKey() async throws {
        try await restorable("A")
        createOther(Self.before)
        createOther(Self.after)
        try await restore()
        var answer = SyncRestoreAnswer.doesNotOpen
        for (index, error) in [SyncTransportError.networkUnavailable, .timedOut].enumerated() {
            r.transport.failNext(.scanZone, with: error)
            answer = try await find()
            XCTAssertEqual(try preview(answer).members, ["A"])
            XCTAssertEqual(scans.count, 5 * index + 2)
            r.transport.failNext(.scanZone, with: error)
            await assertThrows(error) { try await find(BackupRecoveryKey.generate().groupedText) }
            XCTAssertEqual(scans.count, 5 * index + 5, "every library was tried")
        }
        // What no later one can be free of ends the search.
        for error in [SyncTransportError.accountUnavailable, .cancelled, .notResponding, .rateLimited(retryAfter: 30)] {
            r.transport.failNext(.scanZone, with: error)
            await assertThrows(error) { try await find() }
        }
        XCTAssertEqual(scans.count, 14)

        // An envelope that only an update opens may be this key's, but a library that could not be read comes first.
        var newer = try forgedEnvelope()
        newer.formatVersion = 2
        server.insert(newer, in: Self.after)
        let wrong = BackupRecoveryKey.generate().groupedText
        answer = try await find(wrong)
        XCTAssertEqual(answer, .needsNewerVersion)
        r.transport.failNext(.scanZone, with: .other)
        await assertThrows(SyncTransportError.other) { try await find(wrong) }
        insert(newer)
        answer = try await find()
        XCTAssertEqual(try preview(answer).members, ["A"], "another one opens")
    }

    /// A scan that ends early leaves nothing for the next one, which gets twice the time after a timeout.
    func testAScanThatEndsEarlyStartsOver() async throws {
        let a = try await restorable("A")[0]
        for name in ["SYNTHETIC-ONE", "SYNTHETIC-TWO"] { try a.create(name) }
        try await a.sync()
        try await restore()
        r.transport.pageSize = 1
        for error in [SyncTransportError.timedOut, .networkUnavailable, .timedOut] {
            r.transport.failNext(.scanZone, with: error, after: 3)
            await assertThrows(error) { try await find() }
            XCTAssertEqual(try stagedRows, 3)
        }
        try await assertLacks(0, credentials: 2)
        XCTAssertEqual(try stagedRows, server.records(in: Mac.libraryID).count)
        XCTAssertEqual(scans, [600, 1200, 1200, 2400].map { .seconds($0) })
        for _ in 0..<2 {
            r.transport.failNext(.scanZone, with: .timedOut)
            await assertThrows(SyncTransportError.timedOut) { try await find() }
        }
        try await assertLacks(0, credentials: 2)
        XCTAssertEqual(scans.last, .seconds(3_600))
    }

    /// There may be no Mac left to save a credential again, so the restore goes on without it. Any other record may be the
    /// Remove of a lost Mac, or what opens the library.
    func testASingleRecordThatCannotBeRead() async throws {
        let a = try await restorable("A")[0], item = try a.create("SYNTHETIC-ONE")
        try a.create("SYNTHETIC-TWO")
        try await a.sync()
        try await restore()
        r.transport.unreadableRecords = [SyncRecordName.item(item).text: .other]
        try await assertLacks(1, credentials: 1)
        // Nor can this one, which no head lists yet.
        let new = Mac.id("new"), version = try a.version(new, [(a, 1_000)], content: Mac.content("SYNTHETIC-NEW"))
        insert(try await a.sealed(version))
        r.transport.unreadableRecords[SyncRecordName.item(new).text] = .other
        try await assertLacks(2, credentials: 1)
        server.deleteRecord(named: SyncRecordName.item(new).text, in: Mac.libraryID)
        let chain = try await a.pass.chain
        let others = [chain.tip.recordName, .tip, .head(a.member.headID), .recoveryEnvelope(try XCTUnwrap(chain.tip.recoveryEnvelope))]
        for other in others {
            r.transport.unreadableRecords = [SyncRecordName.item(item).text: .other, other.text: .quotaExceeded]
            await assertThrows(SyncTransportError.quotaExceeded) { try await find() }
        }
        // Another scan may get it, and an answer now would say that the credential is lost.
        for error in [SyncTransportError.networkUnavailable, .rateLimited(retryAfter: 30)] {
            r.transport.unreadableRecords = [SyncRecordName.item(item).text: error]
            await assertThrows(error) { try await find() }
        }
        r.transport.unreadableRecords = [:]
        try await assertLacks(0, credentials: 2)
    }

    // MARK: The key

    /// Who left still knows the key's public half and the membership key, and can save envelopes to it: they show the
    /// library, and nothing in them counts.
    func testAForgedEnvelopeDecidesNothing() async throws {
        let a = try await restorable("A", "B")[0]
        try a.create("SYNTHETIC-ONE")
        try await a.sync()
        try await restore()
        let membershipKey = try await a.pass.keyring.membershipKey
        for _ in 0..<4 { insert(try forgedEnvelope()) }
        insert(try forgedEnvelope(membershipKey: membershipKey))
        try await assertLacks(0, credentials: 1)
        firstCopies = [try forgedEnvelope()]
        try await assertLacks(0, credentials: 1, "a forged one comes first")
        let real = try await a.pass.chain.tip
        server.deleteRecord(named: SyncRecordName.recoveryEnvelope(try XCTUnwrap(real.recoveryEnvelope)).text, in: Mac.libraryID)
        // The statements open, and show that the key is the library's. No epoch key comes from an envelope that none issued.
        try await assertLacks(2, credentials: 0, "the head and the credential")
        for record in server.records(in: Mac.libraryID) where record.name.hasPrefix("r_") {
            server.deleteRecord(named: record.name, in: Mac.libraryID)
        }
        insert(try forgedEnvelope())
        let answer = try await find()
        XCTAssertEqual(answer, .doesNotOpen)
    }

    /// Every member knows the public keys, and only who has the secret can anchor a statement that sets them: B's is no side
    /// of a fork.
    func testAStatementWithoutTheAnchorSetsNothing() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], before = try await a.pass.chain
        try await set(on: a)
        let forged = try await SyncStatement.make(
            libraryID: Mac.libraryID, position: before.state.position + 1, predecessor: before.tip.digest, signer: b.admission,
            createdAt: b.clock.now(), body: .recovery(.set(key.publicKeys)), envelopes: [], recoveryEnvelope: Mac.digest("envelope"),
            recoveryKey: key, foundDigest: Mac.digest("not the Found"), identity: b.identity, approvalReason: "")
        insert(try await record(forged, of: b))
        try await assertLacks(0, credentials: 0)
    }

    /// The envelope of a statement on the path may hold no epoch that the path does not have. This one is a member's own, so
    /// it is not the envelope that is refused elsewhere, but the keys for what it says.
    func testAnEnvelopeOfWrongEpochsIsNotUsed() async throws {
        let a = try await restorable("A")[0], pass = try await a.pass, chain = pass.chain, epoch = SymmetricKey(size: .bits256)
        for (isWrong, epochs) in [(false, [1, 2]), (true, [1, 2, 9])] as [(Bool, [UInt32])] {
            let keys = try SyncLibraryKeys(membershipKey: pass.keyring.membershipKey, epochKeys: Dictionary(
                uniqueKeysWithValues: epochs.map { ($0, pass.keyring.epochKeys[$0] ?? epoch) }))
            let envelope = try SyncEnvelope.seal(keys, position: chain.state.position + 1, predecessor: chain.tip.digest,
                                                 libraryID: Mac.libraryID, to: .recovery(key.publicKeys))
            a.clock.advance(by: 1)
            let rotation = try await SyncStatement.make(
                libraryID: Mac.libraryID, position: chain.state.position + 1, predecessor: chain.tip.digest, signer: a.admission,
                createdAt: a.clock.now(), body: .rotate(leaves: [], newEpoch: 2, departed: [], recoveryKey: .keep),
                envelopes: [.init(recipient: a.admission, digest: Mac.digest("envelope"))], recoveryEnvelope: envelope.digest,
                identity: a.identity, approvalReason: "")
            let version = try a.version(Mac.id("item"), [(a, 1)], content: Mac.content("SYNTHETIC-ONE"), epoch: 2)
            let contentKey = SyncKeys.contentKey(epochKey: epoch, libraryID: Mac.libraryID, epoch: 2)
            let statement = try await record(rotation, of: a)
            insert(statement)
            insert(SyncFetchedRecord(type: .member, name: envelope.recoveryRecordName.text, formatVersion: 1, epoch: 0,
                                     body: envelope.bytes, systemFields: Data()))
            insert(SyncFetchedRecord(
                type: .item, name: SyncRecordName.item(version.itemID).text, formatVersion: 1, epoch: 2,
                body: try version.sealed(contentKey: contentKey, wrapEpoch: 2),
                systemFields: Data()))
            try await assertLacks(isWrong ? 1 : 0, credentials: isWrong ? 0 : 1, "\(epochs)")
            server.deleteRecord(named: statement.name, in: Mac.libraryID)
        }
    }

    /// An old key says when it ended while an envelope to it is left, and opens nothing without one.
    func testAKeyThatWasReplacedOrRemoved() async throws {
        for isReplaced in [true, false] {
            try await startOver()
            let a = try await restorable("A", "B")[0], b = macs[1]
            a.clock.advance(by: 100)
            let end = try await isReplaced ? replace(on: a) : removeKey(on: a)
            // What comes later is not what ended it.
            for mac in [a, b] { mac.clock.advance(by: 100) }
            try await a.rotate()
            if !isReplaced { try await set(on: a, .generate()) }
            let ended = try await find()
            XCTAssertEqual(ended, .keyEnded(end.createdAt), "replaced: \(isReplaced)")
            let old = try await a.pass.chain.path.first { $0.body.recoveryKeysSet == (try? key.publicKeys) }?.recoveryEnvelope
            server.deleteRecord(named: SyncRecordName.recoveryEnvelope(try XCTUnwrap(old)).text, in: Mac.libraryID)
            let gone = try await find()
            XCTAssertEqual(gone, .doesNotOpen)
        }
    }
}
