import AskKeyDevices
import XCTest

/// The records and batches of the transport seam, without a transport.
final class SyncTransportRecordTests: XCTestCase {
    func testARecordKeepsANameThatIsNotItsOwn() {
        let item = SyncRecordName.item(SyncID(rawValue: Data(repeating: 1, count: 16))!)
        var fetched = SyncFetchedRecord(type: .item, name: item.text, formatVersion: 1, epoch: 1, body: Data(), systemFields: Data())
        XCTAssertEqual(fetched.recordName, item)
        fetched.type = .head
        XCTAssertNil(fetched.recordName)
        fetched = SyncFetchedRecord(type: .item, name: item.text.uppercased(), formatVersion: 1, epoch: 1, body: nil, systemFields: Data())
        XCTAssertNil(fetched.recordName)
    }

    func testABatchCannotBeBuiltOverItsBounds() {
        func record(_ name: SyncRecordName, _ body: String) -> SyncOutboundRecord {
            SyncOutboundRecord(name: name, epoch: 1, body: Data(body.utf8), systemFields: nil)
        }
        let names = (0..<201).map { SyncRecordName.item(SyncID(rawValue: Data(repeating: 0, count: 15) + [UInt8($0)])!) }
        let small = names.map { record($0, "1") }
        XCTAssertEqual(SyncOutboundBatch.records(from: small).saves, Array(small.prefix(200)))
        XCTAssertEqual(SyncOutboundBatch.records(from: small.suffix(1)).saves, small.suffix(1))
        func sized(_ counts: Int...) -> [SyncOutboundRecord] {
            zip(names, counts).map { record($0, String(repeating: "x", count: $1)) }
        }
        let asset = SyncSealing.assetThreshold + 1
        for (queue, taken) in [(sized(600_000, 400_000, 1), 2), (sized(600_000, 400_001), 1), (sized(1, asset, 1), 1), (sized(asset, 1), 1),
                               (sized(asset - 1, 1), 2), ([], 0)] {
            XCTAssertEqual(SyncOutboundBatch.records(from: queue).saves, Array(queue.prefix(taken)), "\(queue.map(\.body.count))")
        }
        let twice = [small[0], small[1], small[0], small[2]]
        XCTAssertEqual(SyncOutboundBatch.records(from: twice).saves, Array(small.prefix(2)), "each name once")
        let digests = (0..<201).map { SyncDigest(rawValue: Data(repeating: 0, count: 31) + [UInt8($0)])! }
        XCTAssertEqual(SyncOutboundBatch.deletions(from: digests).deletions, digests.prefix(200).map(SyncRecordName.recoveryEnvelope))
        XCTAssertEqual(SyncOutboundBatch.deletions(from: [digests[0], digests[0]]).deletions, [.recoveryEnvelope(digests[0])])
    }
}
