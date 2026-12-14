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
        }

        struct Signer: Decodable { let card, messageSeed, recipientSeed, approvalSeed: Data; let scalars: [UInt8] }
        struct Signed: Decodable { let bytes: Data; let digest, preimageHash: String }
        struct Sealed: Decodable { let name: String; let epoch: Int64; let body: Data }

        let rows: Rows
        let signer: Signer
        let items: [String: Signed]
        let head: Signed
        let sealedItem, sealedHead: Sealed
    }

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

    func testCryptoKitDerivesTheGeneratorsKeys() throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let file = try load()
        let card = try DeviceCard(bytes: file.signer.card)
        let scalars = try file.signer.scalars.map { Data(count: 31) + [$0] }
        let identity = try SoftwareDeviceIdentity(messageKey: .init(rawRepresentation: scalars[0]),
                                                  agreementKey: .init(rawRepresentation: scalars[1]),
                                                  approvalKey: .init(rawRepresentation: scalars[2]))
        XCTAssertEqual(identity.messagePublicKey.compressedRepresentation + identity.agreementPublicKey.compressedRepresentation
                       + identity.approvalPublicKey.compressedRepresentation, card.curveKeys)
        // `restoreHybrid` throws unless CryptoKit's lattice keys from these seeds are the card's.
        try identity.restoreHybrid(DeviceIdentityKeyBlobs(
            message: Data(), agreement: Data(), approval: Data(),
            hybrid: HybridDeviceKeyBlobs(message: file.signer.messageSeed, recipient: file.signer.recipientSeed,
                                         approval: file.signer.approvalSeed, card: card)))
        XCTAssertEqual(identity.deviceID, card.deviceID)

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
}

private extension SymmetricKey {
    var hex: String { withUnsafeBytes { Data($0).hex } }
}
