@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CryptoKit
import XCTest

/// Builders for the sync codec tests. The raw layouts are written here from the specification,
/// independently of the codec, with an all-zero signature pair for structural checks.
enum SyncTestData {
    static func id(_ name: String) -> SyncID { SyncID(rawValue: PairingVectorTests.id(name))! }
    static func device(_ name: String) -> DeviceID { DeviceID(rawValue: PairingVectorTests.id(name))! }
    static func digest(_ name: String) -> SyncDigest { SyncDigest(rawValue: Data(SHA256.hash(data: Data(name.utf8))))! }
    static let library = id("library")
    static let key = SymmetricKey(data: Data(repeating: 69, count: 32))

    static func be<Value: FixedWidthInteger>(_ value: Value) -> Data { withUnsafeBytes(of: value.bigEndian) { Data($0) } }

    static func bytes(hex: String) -> Data {
        Data(stride(from: 0, to: hex.count, by: 2).map {
            UInt8(hex.dropFirst($0).prefix(2), radix: 16)!
        })
    }

    static func vector(_ entries: [(DeviceID, UInt64)]) -> Data {
        be(UInt16(entries.count)) + Data(entries.map { $0.0.rawValue + be($0.1) }.joined())
    }

    struct Item {
        var format: UInt8 = 1
        var kind: UInt8 = 1
        var library = SyncTestData.library
        var itemID = id("item")
        var originID = Data(count: 16)
        var writer = device("M")
        var firstEpoch: UInt32 = 1
        /// ID("M") sorts before ID("J").
        var vector: [(DeviceID, UInt64)] = [(device("M"), 1), (device("J"), 2)]
        var resolves: [SyncDigest] = []
        var resolvesCount: UInt8?
        var contentFormat: UInt16 = 1
        var content = Data(#"{"name":"Work","present":true}"#.utf8)
        var trailing = Data()

        var bytes: Data {
            let parts: [Data] = [
                Data([format, kind]), self.library.rawValue, itemID.rawValue, originID, writer.rawValue,
                digest("found").rawValue, be(firstEpoch), be(UInt64(1_800_000_000)), SyncTestData.vector(vector),
                Data([resolvesCount ?? UInt8(resolves.count)]), Data(resolves.map(\.rawValue).joined()),
                be(contentFormat), be(UInt32(content.count)), content, Data(count: HybridSignature.byteCount), trailing,
            ]
            return Data(parts.joined())
        }

        func parsed() throws -> SyncItemVersion { try SyncItemVersion(bytes: bytes) }
    }

    struct Head {
        var format: UInt8 = 1
        var library = SyncTestData.library
        var headID = id("head")
        var counter: UInt64 = 5
        var epoch: UInt32 = 1
        /// ID("item") sorts before ID("branch").
        var versions: [(SyncID, [(DeviceID, UInt64)], SyncDigest)] = [
            (id("item"), [(device("M"), 3)], digest("item")), (id("branch"), [(device("M"), 4)], digest("branch")),
        ]
        var versionCount: UInt32?
        var branches: [(SyncID, SyncID)] = [(id("item"), id("branch"))]
        var trailing = Data()

        var bytes: Data {
            let entries: [Data] = versions.map { [$0.0.rawValue, SyncTestData.vector($0.1), $0.2.rawValue].reduce(Data(), +) }
            let parts: [Data] = [
                Data([format]), self.library.rawValue, headID.rawValue, device("M").rawValue, digest("found").rawValue,
                be(counter), be(epoch), be(UInt32(0)), digest("found").rawValue, be(UInt64(1_800_000_060)),
                be(versionCount ?? UInt32(versions.count)), Data(entries.joined()), be(UInt16(branches.count)),
                Data(branches.map { $0.0.rawValue + $0.1.rawValue }.joined()), Data(count: HybridSignature.byteCount), trailing,
            ]
            return Data(parts.joined())
        }

        func parsed() throws -> SyncHead { try SyncHead(bytes: bytes) }
    }

    /// A software Mac with a frozen hybrid card.
    static func signer() throws -> (SoftwareDeviceIdentity, DeviceCard) {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid signatures require macOS 26") }
        let identity = SoftwareDeviceIdentity()
        try identity.freeze(platform: .macOS)
        return (identity, try XCTUnwrap(identity.frozenCard))
    }

    static func signedItem(_ identity: SoftwareDeviceIdentity, itemID: SyncID = id("item"),
                           content: Data = Data("{}".utf8)) throws -> SyncItemVersion {
        try SyncItemVersion.make(kind: .credential, libraryID: library, itemID: itemID, originID: nil,
                                 writerAdmission: digest("found"), firstEpoch: 1, writtenAt: UnixTime.date(1_800_000_000),
                                 vector: SyncVersionVector([identity.deviceID: 1]), resolves: [], contentFormat: 1,
                                 content: content, identity: identity)
    }

    static func signedHead(_ identity: SoftwareDeviceIdentity, versions: [SyncHead.Version] = []) throws -> SyncHead {
        try SyncHead.make(libraryID: library, headID: id("head"), memberAdmission: digest("found"), counter: 1, epoch: 1,
                          chainPosition: 0, chainDigest: digest("found"), writtenAt: UnixTime.date(1_800_000_060),
                          versions: versions, branches: [], identity: identity)
    }

    static func assertRefused<Value>(_ expression: @autoclosure () throws -> Value, _ error: SyncRecordError = .malformed,
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try expression(), file: file, line: line) {
            XCTAssertEqual($0 as? SyncRecordError, error, file: file, line: line)
        }
    }
}
