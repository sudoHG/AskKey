@testable import AskKeyDevices
import CryptoKit
import XCTest

final class SyncRecordCodecTests: XCTestCase {
    private typealias T = SyncTestData

    func testRecordNamesAndZonesAreCanonical() {
        let item = SyncRecordName.item(T.id("item"))
        XCTAssertEqual(item.text, "i_jiz6vtk7uzpswlriohgrgeugwu")
        let names: [SyncRecordName] = [item, .head(T.id("head")), .statement(T.digest("s")), .recoveryEnvelope(T.digest("r")), .tip]
        XCTAssertEqual(names.map { SyncRecordName(text: $0.text) }, names)
        XCTAssertEqual(names.map(\.text.count), [28, 28, 54, 54, 3])
        XCTAssertEqual(names.map(\.recordType), [.item, .head, .member, .member, .member])
        let body = String(item.text.dropFirst(2))
        for bad in ["I_" + body, "i_" + body.uppercased(), "i_" + body.dropLast(), "i_" + body + "a", "x_" + body, "s_" + body,
                    "h_" + String(names[2].text.dropFirst(2)), "tip ", "TIP", "", "i_"] {
            XCTAssertNil(SyncRecordName(text: bad), bad)
        }
        XCTAssertEqual(T.library.zoneName, "library_w4mpcnkpojdtclwkbbwzuask7y")
        XCTAssertEqual(SyncID(zoneName: T.library.zoneName), T.library)
        for bad in ["Library_" + T.library.text, "library_" + T.library.text.uppercased(), "library_", "library" + T.library.text] {
            XCTAssertNil(SyncID(zoneName: bad), bad)
        }
        XCTAssertNotEqual(SyncID.random(), SyncID.random())
    }

    func testEveryKindFormatAndResolvesCombination() throws {
        let resolves = [T.digest("a"), T.digest("b")].sorted()
        let table: [(kind: UInt8, format: UInt16, resolving: Bool, meaning: SyncItemMeaning?)] = [
            (1, 1, false, .version), (1, 1, true, .resolution), (1, 0, false, .deletion), (1, 0, true, .deletingResolution),
            (2, 1, false, .version), (2, 1, true, .resolution), (2, 0, false, nil), (2, 0, true, nil),
            (3, 1, false, .branch), (3, 1, true, nil), (3, 0, false, .branchFromDeletion), (3, 0, true, .cleanup),
        ]
        for row in table {
            var item = T.Item(kind: row.kind, contentFormat: row.format)
            item.resolves = row.resolving ? resolves : []
            item.content = row.format == 0 ? Data() : item.content
            if row.kind == 3 { item.originID = T.id("origin").rawValue }
            if let meaning = row.meaning {
                XCTAssertEqual(try item.parsed().meaning, meaning, "\(row)")
            } else {
                T.assertRefused(try item.parsed())
            }
            // A newer content format is checked only for structure, so every combination passes.
            item.contentFormat = 2
            XCTAssertEqual(try item.parsed().meaning, .newerContent, "\(row)")
        }
    }

    func testItemStructuralRules() throws {
        let item = try T.Item().parsed()
        XCTAssertEqual(item.kind, .credential)
        XCTAssertNil(item.originID)
        XCTAssertEqual(item.writerDevice, T.device("M"))
        XCTAssertEqual(item.writtenAt, UnixTime.date(1_800_000_000))
        XCTAssertEqual(item.signedBytes, T.Item().bytes.dropLast(HybridSignature.byteCount))
        XCTAssertEqual(item.digest.rawValue, Data(SHA256.hash(data: SyncLabel.v1("item digest") + item.signedBytes)))
        var branch = T.Item(kind: 3)
        branch.originID = T.id("origin").rawValue
        XCTAssertEqual(try branch.parsed().originID, T.id("origin"))

        let refusals: [(String, (inout T.Item) -> Void)] = [
            ("format 0", { $0.format = 0 }), ("format 2 is newer, not an item", { $0.format = 2 }),
            ("kind 0", { $0.kind = 0 }), ("kind 4", { $0.kind = 4 }),
            ("credential with an origin", { $0.originID = T.id("origin").rawValue }),
            ("branch without an origin", { $0.kind = 3 }),
            ("branch of itself", { $0.kind = 3; $0.originID = T.id("item").rawValue }),
            ("one digest", { $0.resolves = [T.digest("a")] }),
            ("three digests", { $0.resolves = [T.digest("a"), T.digest("b"), T.digest("c")].sorted() }),
            ("unsorted digests", { $0.resolves = [T.digest("a"), T.digest("b")].sorted().reversed() }),
            ("equal digests", { $0.resolves = [T.digest("a"), T.digest("a")] }),
            ("a count beyond its digests", { $0.resolvesCount = 2 }),
            ("a tombstone with content", { $0.contentFormat = 0 }),
            ("format 1 without content", { $0.content = Data() }),
            ("first epoch 0", { $0.firstEpoch = 0 }),
            ("a writer outside the vector", { $0.writer = T.device("P") }),
            ("an empty vector", { $0.vector = [] }),
            ("an unsorted vector", { $0.vector.reverse() }),
            ("a repeated device", { $0.vector = [(T.device("M"), 1), (T.device("M"), 2)] }),
            ("a zero counter", { $0.vector[0].1 = 0 }),
            ("a trailing byte", { $0.trailing = Data([0]) }),
        ]
        for (name, change) in refusals {
            var item = T.Item()
            change(&item)
            XCTAssertThrowsError(try item.parsed(), name) { XCTAssertEqual($0 as? SyncRecordError, .malformed, name) }
        }
        T.assertRefused(try SyncItemVersion(bytes: T.Item().bytes.dropLast()))
        T.assertRefused(try SyncItemVersion(bytes: Data()))
    }

    func testHeadEntryRules() throws {
        let head = try T.Head().parsed()
        XCTAssertEqual(head.versions.map(\.itemID), [T.id("item"), T.id("branch")])
        XCTAssertEqual(head.branches, [SyncHead.Branch(originID: T.id("item"), branchID: T.id("branch"))])
        XCTAssertEqual(head.digest.rawValue, Data(SHA256.hash(data: SyncLabel.v1("head digest") + head.signedBytes)))
        var bare = T.Head()
        bare.versions = []
        bare.branches = []
        XCTAssertEqual(try bare.parsed().versions, [])
        // Vectors in a head name no writer.
        var foreign = T.Head()
        foreign.versions[0].1 = [(T.device("J"), 1)]
        XCTAssertNoThrow(try foreign.parsed())

        let refusals: [(String, (inout T.Head) -> Void)] = [
            ("format 0", { $0.format = 0 }), ("counter 0", { $0.counter = 0 }), ("epoch 0", { $0.epoch = 0 }),
            ("unsorted versions", { $0.versions.reverse() }), ("a repeated item", { $0.versions.append($0.versions[1]) }),
            ("an empty vector", { $0.versions[0].1 = [] }), ("a zero counter", { $0.versions[0].1[0].1 = 0 }),
            ("an unsorted vector", { $0.versions[0].1 = [(T.device("J"), 1), (T.device("M"), 1)] }),
            ("a branch it does not list", { $0.branches = [(T.id("item"), T.id("group"))] }),
            ("a repeated branch", { $0.branches.append($0.branches[0]) }),
            ("a branch of itself", { $0.branches = [(T.id("branch"), T.id("branch"))] }),
            ("a branch without an origin", { $0.branches = [(SyncID(rawValue: Data(count: 16))!, T.id("branch"))] }),
            ("a count beyond the bytes left", { $0.versionCount = .max }), ("one entry too many", { $0.versionCount = 3 }),
            ("a trailing byte", { $0.trailing = Data([0]) }),
        ]
        for (name, change) in refusals {
            var head = T.Head()
            change(&head)
            XCTAssertThrowsError(try head.parsed(), name) { XCTAssertEqual($0 as? SyncRecordError, .malformed, name) }
        }
        var unsorted = T.Head()
        unsorted.versions.append((T.id("group"), [(T.device("M"), 1)], T.digest("group")))
        // ID("group") sorts before ID("branch").
        unsorted.branches = [(T.id("item"), T.id("branch")), (T.id("item"), T.id("group"))]
        unsorted.versions.sort { $0.0 < $1.0 }
        T.assertRefused(try unsorted.parsed())
        unsorted.branches.reverse()
        XCTAssertEqual(try unsorted.parsed().branches.count, 2)
    }

    func testSealedHeadsMatchTheirNameAndEpochWithinTheLimit() throws {
        let head = try T.Head().parsed()
        let name = SyncRecordName.head(head.headID)
        func open(_ sealed: Data, _ name: SyncRecordName, epoch: Int64 = 1) throws -> SyncOpened<SyncHead> {
            try SyncHead.open(record: sealed, name: name, libraryID: T.library, formatVersion: 1, epoch: epoch, contentKey: T.key)
        }
        let sealed = try head.sealed(contentKey: T.key)
        XCTAssertEqual(sealed.count, head.bytes.count + SyncSealing.overhead)
        XCTAssertEqual(try open(sealed, name), .current(head))
        T.assertRefused(try open(sealed, .head(T.id("other"))), .doesNotOpen)
        T.assertRefused(try open(sealed, .item(head.headID)), .wrongBinding)
        // Under another head's name, or another epoch than the record's.
        let other = SyncRecordName.head(T.id("other"))
        T.assertRefused(try open(SyncSealing.seal(head.bytes, key: T.key, libraryID: T.library, name: other, epoch: 1), other),
                        .wrongBinding)
        var later = T.Head()
        later.epoch = 2
        T.assertRefused(try open(SyncSealing.seal(later.bytes, key: T.key, libraryID: T.library, name: name, epoch: 1), name),
                        .wrongBinding)
        // A head's epoch must equal the record's, not merely be no later.
        T.assertRefused(try open(SyncSealing.seal(head.bytes, key: T.key, libraryID: T.library, name: name, epoch: 2), name,
                                 epoch: 2), .wrongBinding)
        // A head naming another library, sealed under this one.
        var foreign = T.Head()
        foreign.library = T.id("other library")
        T.assertRefused(try open(SyncSealing.seal(foreign.bytes, key: T.key, libraryID: T.library, name: name, epoch: 1), name),
                        .wrongBinding)
        // Over the limit, refused before opening.
        let limit = SyncSealing.maximumSealedCount(for: .head)
        XCTAssertEqual(limit, (32 << 20) + 28)
        T.assertRefused(try open(Data(count: limit + 1), name))
        T.assertRefused(try open(Data(count: limit), name), .doesNotOpen)
        XCTAssertEqual(try SyncHead.open(record: Data(), name: name, libraryID: T.library, formatVersion: 2, epoch: 1,
                                         contentKey: T.key), .newer)
    }

    func testItemPaddingIsMinimalZeroFilledAndBounded() throws {
        XCTAssertEqual([0, 1, 4_092, 4_093, 32 << 20 - 4].map { SyncSealing.paddedCount(innerCount: $0) },
                       [4_096, 4_096, 4_096, 8_192, 32 << 20])
        XCTAssertNil(SyncSealing.paddedCount(innerCount: 32 << 20 - 3))
        let inner = Data(repeating: 7, count: 10)
        let padded = try SyncSealing.pad(inner)
        XCTAssertEqual(padded.count, 4_096)
        XCTAssertEqual(padded.prefix(14), Data([0, 0, 0, 10]) + inner)
        XCTAssertEqual(try SyncSealing.unpad(padded), inner)
        var dirty = padded
        dirty[4_095] = 1
        let wide = Data([0, 0, 0, 10]) + inner + Data(count: 8_192 - 14)
        let odd = Data([0, 0, 0, 10]) + inner + Data(count: 5_000 - 14)
        let long = Data([0, 0, 0x10, 0]) + Data(count: 4_092)
        for bad in [dirty, wide, odd, long, Data(), Data([0, 0])] {
            T.assertRefused(try SyncSealing.unpad(bad))
        }
    }

    func testAdditionalDataAndAssetThreshold() {
        let name = "i_jiz6vtk7uzpswlriohgrgeugwu"
        let aad = SyncSealing.additionalData(libraryID: T.library, name: .item(T.id("item")), epoch: 1)
        XCTAssertEqual(aad, SyncLabel.v1("record") + T.library.rawValue + [1, 28] + Data(name.utf8) + [0, 1, 0, 0, 0, 1])
        let statement = SyncSealing.additionalData(libraryID: T.library, name: .statement(T.digest("s")), epoch: 0)
        XCTAssertEqual(statement.count, 22 + 16 + 2 + 54 + 6)
        XCTAssertEqual(statement[38], 3)
        XCTAssertFalse(SyncSealing.usesAsset(sealedCount: 900_000))
        XCTAssertTrue(SyncSealing.usesAsset(sealedCount: 900_001))
        // Items of 512 KiB and below use `body`, 1 MiB and above an asset.
        XCTAssertFalse(SyncSealing.usesAsset(sealedCount: (512 << 10) + SyncSealing.overhead))
        XCTAssertTrue(SyncSealing.usesAsset(sealedCount: (1 << 20) + SyncSealing.overhead))
    }

    func testSealedItemsOpenOnlyUnderTheirNameLibraryAndEpoch() throws {
        let item = try T.Item().parsed()
        let name = SyncRecordName.item(item.itemID)
        func open(_ sealed: Data, _ name: SyncRecordName, library: SyncID = T.library, format: Int64 = 1, epoch: Int64 = 2,
                  key: SymmetricKey = T.key) throws -> SyncOpened<SyncItemVersion> {
            try SyncItemVersion.open(record: sealed, name: name, libraryID: library, formatVersion: format, epoch: epoch,
                                     contentKey: key)
        }
        let sealed = try item.sealed(contentKey: T.key, wrapEpoch: 2)
        XCTAssertEqual(sealed.count, 4_096 + 28)
        XCTAssertEqual(try open(sealed, name), .current(item))
        XCTAssertNotEqual(try item.sealed(contentKey: T.key, wrapEpoch: 2).prefix(12), sealed.prefix(12))
        // The AAD binds the record name, library, epoch and type.
        T.assertRefused(try open(sealed, .item(T.id("other"))), .doesNotOpen)
        T.assertRefused(try open(sealed, name, library: T.id("other library")), .doesNotOpen)
        T.assertRefused(try open(sealed, name, epoch: 3), .doesNotOpen)
        T.assertRefused(try open(sealed, name, key: SymmetricKey(size: .bits256)), .doesNotOpen)
        T.assertRefused(try open(sealed, .head(item.itemID)), .wrongBinding)
        // What opens must name the record, the library and an epoch no later than the wrap.
        let other = SyncRecordName.item(T.id("other"))
        T.assertRefused(try open(seal(item.bytes, other), other), .wrongBinding)
        var foreign = T.Item()
        foreign.library = T.id("other library")
        T.assertRefused(try open(seal(foreign.bytes, name), name), .wrongBinding)
        var late = T.Item()
        late.firstEpoch = 3
        T.assertRefused(try late.parsed().sealed(contentKey: T.key, wrapEpoch: 2), .wrongBinding)
        T.assertRefused(try open(seal(late.bytes, name), name), .wrongBinding)
        // Plaintext fields and sizes are checked before opening.
        for epoch in [0, Int64(UInt32.max) + 1] { T.assertRefused(try open(sealed, name, epoch: epoch)) }
        T.assertRefused(try open(sealed, name, format: 0))
        T.assertRefused(try open(Data(count: 27), name))
        let limit = SyncSealing.maximumSealedCount(for: .item)
        XCTAssertEqual(limit, (32 << 20) + 28)
        T.assertRefused(try open(Data(count: limit + 1), name))
        T.assertRefused(try open(Data(count: limit), name), .doesNotOpen)
    }

    func testNewerFormatsAreKeptUnverified() throws {
        let name = SyncRecordName.item(T.id("item"))
        XCTAssertEqual(try SyncItemVersion.open(record: Data(), name: name, libraryID: T.library, formatVersion: 2, epoch: 1,
                                                contentKey: T.key), .newer)
        // An item's format byte is read after its length prefix and padding.
        var newer = T.Item()
        newer.format = 2
        XCTAssertEqual(try SyncItemVersion.open(record: seal(newer.bytes, name, epoch: 1), name: name, libraryID: T.library,
                                                formatVersion: 1, epoch: 1, contentKey: T.key), .newer)
        var padded = try SyncSealing.pad(newer.bytes)
        padded[padded.count - 1] = 1
        let dirty = try SyncSealing.seal(padded, key: T.key, libraryID: T.library, name: name, epoch: 1)
        T.assertRefused(try SyncItemVersion.open(record: dirty, name: name, libraryID: T.library, formatVersion: 1, epoch: 1,
                                                 contentKey: T.key))
        var head = T.Head()
        head.format = 2
        let headName = SyncRecordName.head(head.headID)
        let sealedHead = try SyncSealing.seal(head.bytes, key: T.key, libraryID: T.library, name: headName, epoch: 1)
        XCTAssertEqual(try SyncHead.open(record: sealedHead, name: headName, libraryID: T.library, formatVersion: 1, epoch: 1,
                                         contentKey: T.key), .newer)
        head.format = 0
        T.assertRefused(try SyncHead.open(record: SyncSealing.seal(head.bytes, key: T.key, libraryID: T.library, name: headName,
                                                                   epoch: 1),
                                          name: headName, libraryID: T.library, formatVersion: 1, epoch: 1, contentKey: T.key))
    }

    func testMemberRecordsUseEpochZeroAndRecoveryEnvelopesAreNotSealed() throws {
        let sealed = try SyncSealing.seal(Data([1]), key: T.key, libraryID: T.library, name: .tip, epoch: 0)
        XCTAssertEqual(try SyncSealing.open(sealed, key: T.key, libraryID: T.library, name: .tip, formatVersion: 1, epoch: 0),
                       .current(Data([1])))
        T.assertRefused(try SyncSealing.open(sealed, key: T.key, libraryID: T.library, name: .tip, formatVersion: 1, epoch: 1))
        T.assertRefused(try SyncSealing.seal(Data([1]), key: T.key, libraryID: T.library, name: .statement(T.digest("s")), epoch: 1))
        T.assertRefused(try SyncSealing.seal(Data([1]), key: T.key, libraryID: T.library, name: .recoveryEnvelope(T.digest("r")),
                                             epoch: 0))
        T.assertRefused(try SyncSealing.seal(Data([1]), key: T.key, libraryID: T.library, name: .item(T.id("item")), epoch: 0))

        // Statements and the tip have their own limit, 8 MiB + 64 KiB sealed, in both directions.
        let limit = SyncSealing.maximumSealedCount(for: .member)
        XCTAssertEqual(limit, 8_454_144)
        let largest = Data(repeating: 1, count: limit - SyncSealing.overhead)
        for name in [SyncRecordName.tip, .statement(T.digest("s"))] {
            func open(_ sealed: Data) throws -> SyncOpened<Data> {
                try SyncSealing.open(sealed, key: T.key, libraryID: T.library, name: name, formatVersion: 1, epoch: 0)
            }
            let sealed = try SyncSealing.seal(largest, key: T.key, libraryID: T.library, name: name, epoch: 0)
            XCTAssertEqual(sealed.count, limit)
            XCTAssertEqual(try open(sealed), .current(largest))
            T.assertRefused(try SyncSealing.seal(largest + [1], key: T.key, libraryID: T.library, name: name, epoch: 0))
            T.assertRefused(try open(Data(count: limit + 1)))
            T.assertRefused(try open(Data(count: limit)), .doesNotOpen)
        }
    }

    private func seal(_ inner: Data, _ name: SyncRecordName, epoch: UInt32 = 2) throws -> Data {
        try SyncSealing.seal(SyncSealing.pad(inner), key: T.key, libraryID: T.library, name: name, epoch: epoch)
    }
}
