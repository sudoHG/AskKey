@testable import AskKeyDevices
import XCTest

final class SyncVersionVectorTests: XCTestCase {
    private typealias T = SyncTestData
    private let m = T.device("M")
    private let j = T.device("J")
    private let p = T.device("P")

    func testVectorsAreSortedUniqueAndBounded() throws {
        let vector = try SyncVersionVector([j: 2, m: 1])
        XCTAssertEqual(vector.entries.map(\.device), [m, j])
        XCTAssertEqual(vector.counter(for: j), 2)
        XCTAssertEqual(vector.counter(for: p), 0)
        T.assertRefused(try SyncVersionVector([:]))
        T.assertRefused(try SyncVersionVector([m: 0]))
        let devices = (0...1_024).map { DeviceID(rawValue: Data(count: 14) + T.be(UInt16($0)))! }
        let full = try SyncVersionVector(Dictionary(uniqueKeysWithValues: devices.dropLast().map { ($0, UInt64(1)) }))
        XCTAssertEqual(full.entries.count, 1_024)
        T.assertRefused(try SyncVersionVector(Dictionary(uniqueKeysWithValues: devices.map { ($0, UInt64(1)) })))
        T.assertRefused(try full.setting(devices[1_024], to: 1))
        T.assertRefused(try full.merged(with: SyncVersionVector([devices[1_024]: 1])))
    }

    func testEncodingIsStrict() throws {
        let vector = try SyncVersionVector([j: 2, m: UInt64.max])
        var writer = ByteWriter()
        vector.write(to: &writer)
        XCTAssertEqual(writer.data, T.vector([(m, .max), (j, 2)]))
        var reader = ByteReader(writer.data)
        XCTAssertEqual(try SyncVersionVector(reading: &reader), vector)
        for bad in [T.vector([]), T.vector([(j, 2), (m, 1)]), T.vector([(m, 1), (m, 2)]), T.vector([(m, 0)]),
                    T.vector([(m, 1)]).dropLast(), T.be(UInt16(1_025)) + Data(count: 1_025 * 24),
                    T.be(UInt16.max) + T.vector([(m, 1)]).dropFirst(2)] {
            var reader = ByteReader(Data(bad))
            T.assertRefused(try SyncVersionVector(reading: &reader))
        }
    }

    func testListsSortByRawBytesNotBase32Text() throws {
        // 0x00… is "aaa…" and 0xf8… is "7aa…": raw order puts the first first, ASCII text order the second.
        let low = DeviceID(rawValue: Data(count: 16))!
        let high = DeviceID(rawValue: Data([0xF8]) + Data(count: 15))!
        XCTAssertTrue(high.text < low.text)
        XCTAssertEqual(try SyncVersionVector([high: 1, low: 2]).entries.map(\.device), [low, high])
        var reader = ByteReader(T.vector([(low, 2), (high, 1)]))
        XCTAssertNoThrow(try SyncVersionVector(reading: &reader))
        reader = ByteReader(T.vector([(high, 1), (low, 2)]))
        T.assertRefused(try SyncVersionVector(reading: &reader))
        var head = T.Head()
        head.versions = [(SyncID(rawValue: low.rawValue)!, [(low, 1)], T.digest("a")),
                         (SyncID(rawValue: high.rawValue)!, [(low, 1)], T.digest("b"))]
        head.branches = []
        XCTAssertNoThrow(try head.parsed())
        head.versions.reverse()
        T.assertRefused(try head.parsed())
    }

    func testComparisonCountsMissingEntriesAsZero() throws {
        let base = try SyncVersionVector([m: 2, j: 1])
        let cases: [([DeviceID: UInt64], SyncVectorOrder)] = [
            ([m: 2, j: 1], .equal), ([m: 3, j: 1], .dominates), ([m: 2, j: 1, p: 1], .dominates), ([m: 2], .dominated),
            ([m: 1, j: 1], .dominated), ([m: 3], .concurrent), ([m: 1, j: 2], .concurrent), ([p: 1], .concurrent),
        ]
        for (counters, order) in cases {
            let vector = try SyncVersionVector(counters)
            XCTAssertEqual(vector.compare(base), order, "\(counters)")
            let reversed: SyncVectorOrder = switch order {
            case .dominates: .dominated
            case .dominated: .dominates
            default: order
            }
            XCTAssertEqual(base.compare(vector), reversed, "\(counters)")
        }
    }

    func testArrivalRule() throws {
        let newest = try SyncVersionVector([m: 2, j: 1])
        let (a, b) = (T.digest("a"), T.digest("b"))
        func arrival(_ counters: [DeviceID: UInt64], _ digest: SyncDigest) throws -> SyncArrival {
            SyncVersionVector.arrival(try SyncVersionVector(counters), digest: digest, against: newest, digest: a)
        }
        XCTAssertEqual(try arrival([m: 2, j: 2], b), .apply)
        XCTAssertEqual(try arrival([m: 1, j: 1], b), .ignore)
        XCTAssertEqual(try arrival([m: 2, j: 1], a), .ignore)
        XCTAssertEqual(try arrival([m: 2, j: 1], b), .conflict)
        XCTAssertEqual(try arrival([m: 1, j: 2], b), .conflict)
    }

    func testMergeAndSetting() throws {
        let left = try SyncVersionVector([m: 3, j: 1])
        let right = try SyncVersionVector([m: 2, j: 4, p: 1])
        let merged = try left.merged(with: right)
        XCTAssertEqual(merged, try SyncVersionVector([m: 3, j: 4, p: 1]))
        XCTAssertEqual(merged.compare(left), .dominates)
        XCTAssertEqual(merged.compare(right), .dominates)
        let fresh = try merged.setting(m, to: 9)
        XCTAssertEqual(fresh, try SyncVersionVector([m: 9, j: 4, p: 1]))
        T.assertRefused(try merged.setting(m, to: 0))
    }
}
