@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// `Vectors/sync.json`, written by `Vectors/sync_vectors.py`, which reproduces the specification's
/// test-vector table and refuses to write if any row differs.
final class SyncVectorTests: XCTestCase {
    private typealias T = SyncTestData

    private struct File: Decodable {
        struct Rows: Decodable {
            struct Padding: Decodable { let inner, padded: Int; let field: String }
            let contentKeyLabel, contentKey, membershipRecordKey, itemAADHash, localTableKey, zone: String
            let padding: [Padding]
            let envelopeInfoHash, envelopePSK, recoveryP256Candidate, recoveryMLKEMSeed, recoveryAnchorKey, recoveryRecipientID,
                recoveryAnchor, recoveryStatementDigest, recoveryMessagePreimageHash, recoveryApprovalPreimageHash: String
        }

        struct Signer: Decodable { let card, messageSeed, recipientSeed, approvalSeed: Data; let scalars: [UInt8] }
        struct Signed: Decodable { let bytes: Data; let digest, preimageHash: String; let approvalPreimageHash: String? }
        struct Sealed: Decodable { let name: String; let epoch: Int64; let body: Data }
        struct Envelope: Decodable { let bytes: Data; let digest, infoHash, psk, transcript, predecessor: String; let position: UInt32 }
        struct RecoveryKey: Decodable { let secret: String; let publicKeys: Data }

        let rows: Rows
        let signer, joiner: Signer
        let items, statements: [String: Signed]
        let head: Signed
        let sealedItem, sealedHead: Sealed
        let envelope: Envelope
        let recoveryKey: RecoveryKey
    }

    /// The chain the generator signs, in order.
    private static let chain = ["found", "add", "recovery", "remove", "rotate", "leave"]

    private func load() throws -> File {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "sync", withExtension: "json"))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url))
    }

    private static func key(_ letter: Character) -> SymmetricKey {
        SymmetricKey(data: Data(repeating: letter.asciiValue!, count: 32))
    }

    func testTableRows() throws {
        let rows = try load().rows
        XCTAssertEqual(SyncLabel.v1("content key").hex, rows.contentKeyLabel)
        XCTAssertEqual(SyncKeys.contentKey(epochKey: Self.key("E"), libraryID: T.library, epoch: 1).hex, rows.contentKey)
        XCTAssertEqual(SyncKeys.membershipRecordKey(membershipKey: Self.key("K"), libraryID: T.library).hex, rows.membershipRecordKey)
        XCTAssertEqual(SyncKeys.localTableKey(vaultKey: Self.key("V")).hex, rows.localTableKey)
        let name = SyncRecordName.item(T.id("item"))
        XCTAssertEqual(name.text, "i_jiz6vtk7uzpswlriohgrgeugwu")
        let aad = SyncSealing.additionalData(libraryID: T.library, name: name, epoch: 1)
        XCTAssertEqual(aad.count, 74)
        XCTAssertEqual(Data(SHA256.hash(data: aad)).hex, rows.itemAADHash)
        XCTAssertEqual(T.library.zoneName, rows.zone)
        XCTAssertEqual(rows.padding.count, 5)
        for row in rows.padding {
            XCTAssertEqual(SyncSealing.paddedCount(innerCount: row.inner), row.padded)
            XCTAssertEqual(SyncSealing.usesAsset(sealedCount: row.padded + SyncSealing.overhead), row.field == "asset")
        }
    }

    func testIndependentFixturesOpenAndVerify() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let file = try load()
        let card = try DeviceCard(bytes: file.signer.card)
        var items = [String: SyncItemVersion]()
        for (name, vector) in file.items {
            let item = try SyncItemVersion(bytes: vector.bytes)
            XCTAssertEqual(item.digest.rawValue.hex, vector.digest, name)
            XCTAssertEqual(Data(SHA256.hash(data: SyncLabel.v1("item") + item.signedBytes)).hex, vector.preimageHash, name)
            XCTAssertTrue(item.hasValidSignature(from: card), name)
            XCTAssertTrue(SyncSignature.hasLowS(item.signature), name)
            items[name] = item
        }
        let credential = try XCTUnwrap(items["credential"])
        let group = try XCTUnwrap(items["group"])
        let branch = try XCTUnwrap(items["branch"])
        let cleanup = try XCTUnwrap(items["cleanup"])
        XCTAssertEqual([credential, group, branch, cleanup].map(\.kind), [.credential, .group, .branch, .branch])
        XCTAssertEqual([credential, group, branch, cleanup].map(\.meaning), [.version, .version, .branch, .cleanup])
        XCTAssertEqual(group.content, Data(#"{"name":"Work","present":true}"#.utf8))
        XCTAssertEqual(branch.content, credential.content)
        XCTAssertEqual(branch.originID, credential.itemID)
        XCTAssertEqual(cleanup.itemID, branch.itemID)
        XCTAssertEqual(cleanup.resolves, [credential.digest, branch.digest].sorted())
        XCTAssertEqual(cleanup.vector.compare(branch.vector), .dominates)

        let head = try SyncHead(bytes: file.head.bytes)
        XCTAssertEqual(head.digest.rawValue.hex, file.head.digest)
        XCTAssertEqual(Data(SHA256.hash(data: SyncLabel.v1("head") + head.signedBytes)).hex, file.head.preimageHash)
        XCTAssertTrue(head.hasValidSignature(from: card))
        XCTAssertTrue(SyncSignature.hasLowS(head.bytes.suffix(HybridSignature.byteCount)))
        XCTAssertEqual(head.versions, [credential, group, branch].map { SyncHead.Version(itemID: $0.itemID, vector: $0.vector,
                                                                                           digest: $0.digest) })
        XCTAssertEqual(head.branches, [SyncHead.Branch(originID: credential.itemID, branchID: branch.itemID)])

        // The sealed records open under the table's content key, and CryptoKit seals the same bytes.
        let contentKey = SyncKeys.contentKey(epochKey: Self.key("E"), libraryID: T.library, epoch: 1)
        let itemName = try XCTUnwrap(SyncRecordName(text: file.sealedItem.name))
        XCTAssertEqual(file.sealedItem.body.count, 4_096 + SyncSealing.overhead)
        XCTAssertEqual(try SyncItemVersion.open(record: file.sealedItem.body, name: itemName, libraryID: T.library, formatVersion: 1,
                                                epoch: file.sealedItem.epoch, contentKey: contentKey), .current(credential))
        XCTAssertEqual(try SyncSealing.seal(SyncSealing.pad(credential.bytes), key: contentKey, libraryID: T.library, name: itemName,
                                            epoch: 1, nonce: AES.GCM.Nonce(data: file.sealedItem.body.prefix(12))),
                       file.sealedItem.body)
        let headName = try XCTUnwrap(SyncRecordName(text: file.sealedHead.name))
        XCTAssertEqual(try SyncHead.open(record: file.sealedHead.body, name: headName, libraryID: T.library, formatVersion: 1,
                                         epoch: file.sealedHead.epoch, contentKey: contentKey), .current(head))
        XCTAssertEqual(try SyncSealing.seal(head.bytes, key: contentKey, libraryID: T.library, name: headName, epoch: 1,
                                            nonce: AES.GCM.Nonce(data: file.sealedHead.body.prefix(12))),
                       file.sealedHead.body)
    }

    /// The generator's Mac as a software identity: the same scalars and seeds give the card's keys.
    private func softwareIdentity(_ signer: File.Signer) throws -> (SoftwareDeviceIdentity, DeviceCard) {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let card = try DeviceCard(bytes: signer.card)
        let scalars = signer.scalars.map { Data(count: 31) + [$0] }
        let identity = try SoftwareDeviceIdentity(messageKey: .init(rawRepresentation: scalars[0]),
                                                  agreementKey: .init(rawRepresentation: scalars[1]),
                                                  approvalKey: .init(rawRepresentation: scalars[2]))
        XCTAssertEqual(identity.messagePublicKey.compressedRepresentation + identity.agreementPublicKey.compressedRepresentation
                       + identity.approvalPublicKey.compressedRepresentation, card.curveKeys)
        // `restoreHybrid` throws unless CryptoKit's lattice keys from these seeds are the card's.
        try identity.restoreHybrid(DeviceIdentityKeyBlobs(
            message: Data(), agreement: Data(), approval: Data(),
            hybrid: HybridDeviceKeyBlobs(message: signer.messageSeed, recipient: signer.recipientSeed,
                                         approval: signer.approvalSeed, card: card)))
        XCTAssertEqual(identity.deviceID, card.deviceID)
        return (identity, card)
    }

    func testCryptoKitDerivesTheGeneratorsKeys() throws {
        let file = try load()
        let (identity, card) = try softwareIdentity(file.signer)

        // The Swift writers rebuild every fixture's `U` byte for byte; only the signatures differ.
        let fixtures = try file.items.mapValues { try SyncItemVersion(bytes: $0.bytes) }
        func make(_ kind: SyncItemKind, _ item: String, origin: String? = nil, counter: UInt64, other: UInt64? = 2,
                  resolves: [SyncDigest] = [], format: UInt16 = 1, content: Data) throws -> SyncItemVersion {
            var counters = [identity.deviceID: counter]
            if let other { counters[T.device("J")] = other }
            return try SyncItemVersion.make(kind: kind, libraryID: T.library, itemID: T.id(item), originID: origin.map { T.id($0) },
                                            writerAdmission: T.digest("found"), firstEpoch: 1,
                                            writtenAt: UnixTime.date(1_800_000_000), vector: SyncVersionVector(counters),
                                            resolves: resolves, contentFormat: format, content: content, identity: identity)
        }
        let content = try XCTUnwrap(fixtures["credential"]).content
        let credential = try make(.credential, "item", counter: 3, content: content)
        let group = try make(.group, "group", counter: 1, other: nil, content: Data(#"{"name":"Work","present":true}"#.utf8))
        let branch = try make(.branch, "branch", origin: "item", counter: 4, content: content)
        let cleanup = try make(.branch, "branch", origin: "item", counter: 6, resolves: [credential.digest, branch.digest].sorted(),
                               format: 0, content: Data())
        for (name, built) in ["credential": credential, "group": group, "branch": branch, "cleanup": cleanup] {
            XCTAssertEqual(built.signedBytes, fixtures[name]?.signedBytes, name)
            XCTAssertEqual(built.digest, fixtures[name]?.digest, name)
            XCTAssertTrue(built.hasValidSignature(from: card), name)
        }
        // `make` sorts the head's lists, so they go in out of order here.
        let head = try SyncHead.make(libraryID: T.library, headID: T.id("head"), memberAdmission: T.digest("found"), counter: 5,
                                     epoch: 1, chainPosition: 0, chainDigest: T.digest("found"),
                                     writtenAt: UnixTime.date(1_800_000_060),
                                     versions: [branch, group, credential].map {
                                         SyncHead.Version(itemID: $0.itemID, vector: $0.vector, digest: $0.digest)
                                     },
                                     branches: [SyncHead.Branch(originID: T.id("item"), branchID: T.id("branch"))],
                                     identity: identity)
        XCTAssertEqual(head.signedBytes, try SyncHead(bytes: file.head.bytes).signedBytes)
        XCTAssertTrue(head.hasValidSignature(from: card))
    }

    func testT3aTableRows() throws {
        let file = try load()
        let rows = file.rows
        let transcript = try XCTUnwrap(SyncDigest(rawValue: T.bytes(hex: file.envelope.transcript)))
        let header = SyncEnvelope.header(purpose: .member, recipient: T.id("J").rawValue, transcript: transcript)
        XCTAssertEqual(header.count, 50)
        let (info, psk) = SyncEnvelope.parameters(header: header, libraryID: T.library, curve: Data(repeating: 65, count: 33),
                                                  lattice: Data(repeating: 75, count: 1_184),
                                                  encapsulation: Data(repeating: 69, count: 1_088), secret: Self.key("Z"))
        let infoLabel = SyncLabel.v1("envelope HPKE")
        XCTAssertEqual(info.count, infoLabel.count + 98)
        XCTAssertEqual(psk.identifier, SyncLabel.v1("envelope psk id") + info.dropFirst(infoLabel.count))
        XCTAssertEqual(Data(SHA256.hash(data: info)).hex, rows.envelopeInfoHash)
        XCTAssertEqual(psk.key.hex, rows.envelopePSK)

        XCTAssertEqual(file.recoveryKey.secret, Data(0..<16).hex)
        let recovery = try T.recoveryKey(secret: T.bytes(hex: file.recoveryKey.secret))
        XCTAssertEqual(recovery.agreementKey.rawRepresentation.hex, rows.recoveryP256Candidate)
        XCTAssertEqual(recovery.latticeSeed.hex, rows.recoveryMLKEMSeed)
        XCTAssertEqual(recovery.anchorKey.hex, rows.recoveryAnchorKey)
        XCTAssertEqual(recovery.publicKeys.bytes, file.recoveryKey.publicKeys)
        let keys = Data(repeating: 65, count: 33) + Data(repeating: 75, count: 1_184)
        XCTAssertEqual(SyncRecoveryPublicKeys.recipientID(of: keys).hex, rows.recoveryRecipientID)

        // The row's Recovery statement, action 1, written here from the specification.
        let body = Data([1]) + T.be(UInt32(0)) + keys
        let prefix = Data([1, 6]) + T.library.rawValue + T.be(UInt32(5)) + T.digest("pred").rawValue + T.digest("signer").rawValue
            + T.be(UInt64(1_800_000_000)) + T.be(UInt32(body.count + 32)) + body
        XCTAssertEqual(prefix.count, 1_320)
        let anchor = recovery.anchor(foundDigest: T.digest("found"), prefix: prefix)
        XCTAssertEqual(anchor.hex, rows.recoveryAnchor)
        let signed = prefix + anchor + [0] + T.digest("recovery envelope").rawValue
        XCTAssertEqual(signed.count, 1_385)
        XCTAssertEqual(SyncStatement.digest(signedBytes: signed).rawValue.hex, rows.recoveryStatementDigest)
        XCTAssertEqual(Data(SHA256.hash(data: SyncStatement.messageLabel + signed)).hex, rows.recoveryMessagePreimageHash)
        XCTAssertEqual(Data(SHA256.hash(data: SyncStatement.approvalLabel + signed)).hex, rows.recoveryApprovalPreimageHash)
    }

    func testIndependentStatementsFormAChainAndVerify() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let file = try load()
        let card = try DeviceCard(bytes: file.signer.card)
        let joiner = try DeviceCard(bytes: file.joiner.card)
        XCTAssertEqual(file.statements.count, Self.chain.count)
        let statements = try Self.chain.map { name -> SyncStatement in
            let vector = try XCTUnwrap(file.statements[name])
            let statement = try SyncStatement(bytes: vector.bytes)
            let signed = statement.signedBytes
            XCTAssertEqual(statement.digest.rawValue.hex, vector.digest, name)
            XCTAssertEqual(Data(SHA256.hash(data: SyncStatement.messageLabel + signed)).hex, vector.preimageHash, name)
            XCTAssertEqual(vector.approvalPreimageHash, statement.body.requiresApproval
                           ? Data(SHA256.hash(data: SyncStatement.approvalLabel + signed)).hex : nil, name)
            XCTAssertTrue(statement.hasValidSignatures(from: card), name)
            XCTAssertFalse(statement.hasValidSignatures(from: joiner), name)
            let pairs = statement.bytes.dropFirst(signed.count)
            for offset in stride(from: 0, to: pairs.count, by: HybridSignature.byteCount) {
                XCTAssertTrue(SyncSignature.hasLowS(Data(pairs.dropFirst(offset).prefix(HybridSignature.byteCount))), name)
            }
            return statement
        }
        XCTAssertEqual(statements.map(\.kind), [.found, .add, .recovery, .remove, .rotate, .leave])
        let found = statements[0]
        for (index, (previous, next)) in zip(statements, statements.dropFirst()).enumerated() {
            XCTAssertEqual(next.position, UInt32(index + 1))
            XCTAssertEqual(next.predecessor, previous.digest)
            XCTAssertEqual(next.signer, found.digest)
        }
        XCTAssertEqual(found.body, .found(.init(card: card, headID: T.id("head"), displayName: "Studio Mac")))
        guard case .add(let member, _, 5) = statements[1].body else { return XCTFail("not the Add") }
        XCTAssertEqual(member, .init(card: joiner, headID: T.id("joiner head"), displayName: "Travel Mac"))
        let recovery = try T.recoveryKey()
        XCTAssertEqual(statements[2].body, .recovery(.set(recovery.publicKeys)))
        XCTAssertTrue(recovery.anchors(statements[2], foundDigest: found.digest))
        guard case .remove(let target, .replacedOrReset, 2, let departed, .keep) = statements[3].body else {
            return XCTFail("not the Remove")
        }
        XCTAssertEqual(target, statements[1].digest)
        XCTAssertEqual(departed.map(\.writerAdmission), [statements[1].digest, statements[1].digest])
        XCTAssertEqual(statements[3].recoveryEnvelope, T.digest("remove recovery envelope"))
        XCTAssertEqual(statements[4].body, .rotate(leaves: [], newEpoch: 3, departed: [], recoveryKey: .keep))
        let head = try XCTUnwrap(SyncDigest(rawValue: T.bytes(hex: file.head.digest)))
        XCTAssertEqual(statements[5].body, .leave(.leaveSync, finalHead: .init(counter: 5, digest: head)))
    }

    func testIndependentEnvelopeOpensForTheJoinerAtItsAdd() throws {
        let file = try load()
        let (joiner, _) = try softwareIdentity(file.joiner)
        let card = try DeviceCard(bytes: file.signer.card)
        let envelope = try SyncEnvelope(bytes: file.envelope.bytes)
        XCTAssertEqual(envelope.digest.rawValue.hex, file.envelope.digest)
        let found = try SyncStatement(bytes: XCTUnwrap(file.statements["found"]).bytes)
        let add = try SyncStatement(bytes: XCTUnwrap(file.statements["add"]).bytes)
        XCTAssertEqual(add.envelopes, [.init(recipient: .zero, digest: envelope.digest)])
        let transcript = try XCTUnwrap(SyncDigest(rawValue: T.bytes(hex: file.envelope.transcript)))
        // The generator's HPKE parameters, from CryptoKit's decapsulation as the joiner.
        let encapsulation = file.envelope.bytes.subdata(in: 1..<1_089)
        let (info, psk) = SyncEnvelope.parameters(
            header: SyncEnvelope.header(purpose: .member, recipient: joiner.deviceID.rawValue, transcript: transcript),
            libraryID: T.library, curve: joiner.agreementPublicKey.compressedRepresentation,
            lattice: try XCTUnwrap(joiner.latticeKeys).recipient, encapsulation: encapsulation,
            secret: try joiner.decapsulate(encapsulation))
        XCTAssertEqual(Data(SHA256.hash(data: info)).hex, file.envelope.infoHash)
        XCTAssertEqual(psk.key.hex, file.envelope.psk)
        let opened = try envelope.open(identity: joiner, purpose: .member, transcript: transcript, libraryID: T.library)
        XCTAssertEqual(opened.position, file.envelope.position)
        XCTAssertEqual(opened.predecessor.rawValue.hex, file.envelope.predecessor)
        XCTAssertEqual(opened.predecessor, found.digest)
        // Membership key 32 × K gives the table's membership record key.
        XCTAssertEqual(opened.membershipRecordKey.hex, file.rows.membershipRecordKey)
        let keys = try opened.accept(add, signerCard: card)
        XCTAssertEqual(keys.membershipKey.hex, Data(repeating: 75, count: 32).hex)
        XCTAssertEqual(keys.epochKeys.mapValues(\.hex), [1: Data(repeating: 69, count: 32).hex])
        T.assertRefused(try opened.accept(found, signerCard: card), .wrongBinding)
        T.assertRefused(try envelope.open(identity: joiner, purpose: .member, transcript: nil, libraryID: T.library), .doesNotOpen)
    }

    /// `U` does not depend on who signs, so a random Mac rebuilds every fixture's bytes and its fresh
    /// pairs verify under its own card. Fresh pairs are not checked under the generator's card: its
    /// approval scalar is 9, and CryptoKit on macOS 26 refuses some valid ECDSA signatures under the
    /// public key 9·G (#450). The generator's own pairs verify in `testIndependentStatementsFormAChainAndVerify`.
    func testSwiftWritersRebuildTheStatements() async throws {
        let file = try load()
        let (identity, card) = try T.signer()
        let fixtures = try Self.chain.map { try SyncStatement(bytes: XCTUnwrap(file.statements[$0]).bytes) }
        let recovery = try T.recoveryKey()
        for fixture in fixtures {
            let statement = try await SyncStatement.make(
                libraryID: fixture.libraryID, position: fixture.position, predecessor: fixture.predecessor, signer: fixture.signer,
                createdAt: fixture.createdAt, body: fixture.body, envelopes: fixture.envelopes,
                recoveryEnvelope: fixture.recoveryEnvelope, recoveryKey: recovery, foundDigest: fixtures[0].digest,
                identity: identity, approvalReason: "sign")
            XCTAssertEqual(statement.signedBytes, fixture.signedBytes, "\(fixture.kind)")
            XCTAssertEqual(statement.digest, fixture.digest)
            let pairs = statement.bytes.dropFirst(statement.signedBytes.count)
            XCTAssertEqual(pairs.count, HybridSignature.byteCount * (fixture.body.requiresApproval ? 2 : 1), "\(fixture.kind)")
            for offset in stride(from: 0, to: pairs.count, by: HybridSignature.byteCount) {
                XCTAssertTrue(SyncSignature.hasLowS(Data(pairs.dropFirst(offset).prefix(HybridSignature.byteCount))), "\(fixture.kind)")
            }
            // A Found verifies only under the card it carries, which is the generator's.
            XCTAssertEqual(statement.hasValidSignatures(from: card), fixture.kind != .found, "\(fixture.kind)")
        }
    }
}

private extension SymmetricKey {
    var hex: String { withUnsafeBytes { Data($0).hex } }
}
