@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

/// Sync records, errors, pushes and the schema file, without a network (credential-sync spec →
/// Testing Decisions → Seam 4).
final class CloudKitSyncMappingTests: XCTestCase {
    private let types: [SyncRecordType] = [.item, .head, .member]

    private func file(byteCount: Int) throws -> URL {
        let directory = syncTestDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("asset")
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: nil))
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(byteCount))
        try file.close()
        return url
    }

    func testTheSchemaFileDeclaresTheThreeTypesAndTheirFields() throws {
        let schema = try SchemaFile.load()
        let common = ["body": "BYTES", "bodyAsset": "ASSET", "epoch": "INT64", "formatVersion": "INT64"]
        XCTAssertEqual(schema.recordTypes["SyncItem"], common)
        XCTAssertEqual(schema.recordTypes["SyncHead"], common)
        XCTAssertEqual(schema.recordTypes["SyncMember"], common.merging(["enrollmentTag": "BYTES", "envelopes": "BYTES"]) { $1 })
        // What a save writes, cleared fields included, exists in the schema.
        for name in [SyncSample.items[0], .head(SyncID(rawValue: Data(repeating: 2, count: 16))!), SyncSample.statement, .tip, SyncSample.envelope] {
            let record = SyncRecordMapping.record(for: SyncSample.outbound(name), in: SyncSample.zone, asset: nil)
            XCTAssertEqual(Set(record.changedKeys()), Set(try XCTUnwrap(schema.recordTypes[record.recordType]).keys), name.text)
        }
    }

    func testARecordMapsToCloudKitAndBack() throws {
        let sent = SyncOutboundRecord(name: SyncSample.statement, epoch: 0, body: Data([1, 2]), envelopes: Data([3]),
                                      enrollmentTag: Data([4]), systemFields: nil)
        let record = SyncRecordMapping.record(for: sent, in: SyncSample.zone, asset: nil)
        XCTAssertEqual(record.recordID.zoneID.zoneName, SyncSample.library.zoneName)
        XCTAssertEqual(record.recordID.zoneID.ownerName, CKCurrentUserDefaultName)
        let fetched = try SyncRecordMapping.fetched(record)
        XCTAssertEqual(fetched, SyncFetchedRecord(type: .member, name: sent.name.text, formatVersion: 1, epoch: 0, body: Data([1, 2]),
                                                  envelopes: Data([3]), enrollmentTag: Data([4]), systemFields: fetched.systemFields))
        XCTAssertEqual(fetched.recordName, SyncSample.statement)

        let envelope = try SyncRecordMapping.fetched(
            SyncRecordMapping.record(for: SyncSample.outbound(SyncSample.envelope), in: SyncSample.zone, asset: nil))
        XCTAssertEqual([envelope.formatVersion, envelope.epoch], [1, 0], "what the seam says of a recovery envelope")
        let item = SyncRecordMapping.record(for: SyncSample.outbound(SyncSample.items[0]), in: SyncSample.zone, asset: nil)
        XCTAssertEqual(try SyncRecordMapping.fetched(item).epoch, 3)
    }

    /// CloudKit keeps every field that a save does not mention.
    func testASaveOverARecordClearsWhatTheNewVersionDoesNotHave() throws {
        let fields = SyncRecordMapping.systemFields(of: SyncSample.record(SyncSample.items[0]))
        let small = SyncRecordMapping.record(for: SyncSample.outbound(SyncSample.items[0], over: fields), in: SyncSample.zone, asset: nil)
        XCTAssertTrue(small.changedKeys().contains("bodyAsset"))
        XCTAssertNil(small["bodyAsset"])
        let url = try file(byteCount: 3)
        let large = SyncRecordMapping.record(for: SyncSample.outbound(SyncSample.items[0], over: fields), in: SyncSample.zone, asset: url)
        XCTAssertTrue(large.changedKeys().contains("body"))
        XCTAssertNil(large["body"])
        XCTAssertEqual((large["bodyAsset"] as? CKAsset)?.fileURL, url)
    }

    /// The change tag says which version the save replaces.
    func testASaveOverARecordKeepsItsChangeTag() throws {
        let fields = SyncSample.systemFields(SyncSample.items[0], changeTag: "tag 7")
        let record = SyncRecordMapping.record(for: SyncSample.outbound(SyncSample.items[0], over: fields), in: SyncSample.zone, asset: nil)
        XCTAssertEqual(record.recordChangeTag, "tag 7")
        let again = SyncOutboundRecord(name: SyncSample.items[0], epoch: 3, body: Data([1]), systemFields: try SyncRecordMapping.fetched(record).systemFields)
        XCTAssertEqual(SyncRecordMapping.record(for: again, in: SyncSample.zone, asset: nil).recordChangeTag, "tag 7", "through a fetch")
    }

    /// The save then creates, which the server refuses if the record exists.
    func testSystemFieldsOfAnotherRecordAreNotUsed() {
        let name = SyncSample.items[0]
        let foreign = CKRecord(recordType: "SyncItem", recordID: CKRecord.ID(recordName: name.text, zoneID: SyncSample.otherZone))
        let wrongType = CKRecord(recordType: "SyncHead", recordID: SyncSample.id(name))
        for fields in [SyncRecordMapping.systemFields(of: SyncSample.record(SyncSample.items[1])),
                       SyncRecordMapping.systemFields(of: foreign), SyncRecordMapping.systemFields(of: wrongType), Data([1, 2, 3])] {
            let record = SyncRecordMapping.record(for: SyncSample.outbound(name, over: fields), in: SyncSample.zone, asset: nil)
            XCTAssertEqual(record.recordID, SyncSample.id(name))
            XCTAssertEqual(record.recordType, "SyncItem")
        }
    }

    func testWhatTheServerClaimsIsPassedOnAndNeverTrusted() throws {
        let bare = try SyncRecordMapping.fetched(CKRecord(recordType: "SyncMember", recordID: SyncSample.id(.tip)))
        XCTAssertEqual(bare.formatVersion, 0, "refused by every reader")
        XCTAssertEqual(bare.epoch, -1, "0 would be right for a member record")
        XCTAssertNil(bare.body)

        let both = try SyncRecordMapping.fetched(SyncSample.record(SyncSample.items[0], asset: file(byteCount: 3)))
        XCTAssertNil(both.body, "a body and an asset")

        let misnamed = CKRecord(recordType: "SyncHead", recordID: SyncSample.id(SyncSample.items[0]))
        XCTAssertNil(try SyncRecordMapping.fetched(misnamed).recordName)
        for name in ["i_" + SyncSample.library.text, "tip", "anything"] {
            let unknown = CKRecord(recordType: "SyncFuture", recordID: CKRecord.ID(recordName: name, zoneID: SyncSample.zone))
            unknown["body"] = Data([1])
            unknown["formatVersion"] = Int64(2)
            let fetched = try SyncRecordMapping.fetched(unknown)
            XCTAssertEqual(fetched.name, name)
            XCTAssertEqual(fetched.formatVersion, 2)
            XCTAssertNil(fetched.recordName, "an unknown type is no record of a known one")
            XCTAssertNil(fetched.body)
        }
    }

    func testAnAssetIsReadOnlyWithinTheLimitOfItsType() throws {
        for type in types {
            let limit = SyncSealing.maximumSealedCount(for: type)
            for (count, isRead) in [(limit, true), (limit + 1, false)] {
                let record = CKRecord(recordType: type.cloudKitName, recordID: SyncSample.id(.tip))
                record["bodyAsset"] = CKAsset(fileURL: try file(byteCount: count))
                XCTAssertEqual(try SyncRecordMapping.fetched(record).body?.count, isRead ? count : nil, "\(type) \(count)")
            }
        }
        let gone = SyncSample.record(SyncSample.items[0], body: nil, asset: syncTestDirectory())
        XCTAssertThrowsError(try SyncRecordMapping.fetched(gone), "not the same as a record without a body")
    }

    func testErrorsSayWhatTheCoordinatorActsOn() {
        let retryAfter = [CKErrorRetryAfterKey: 12.0]
        let limited = NSError(domain: CKErrorDomain, code: CKError.requestRateLimited.rawValue, userInfo: retryAfter)
        let unavailable = NSError(domain: CKErrorDomain, code: CKError.serviceUnavailable.rawValue, userInfo: retryAfter)
        let expected: [(any Error, SyncTransportError)] = [
            (CKError(.networkFailure), .networkUnavailable), (CKError(.serverResponseLost), .networkUnavailable),
            (URLError(.notConnectedToInternet), .networkUnavailable), (CKError(.quotaExceeded), .quotaExceeded),
            (limited, .rateLimited(retryAfter: 12)), (unavailable, .rateLimited(retryAfter: 12)), (CKError(.serviceUnavailable), .other),
            (CKError(.zoneNotFound), .zoneMissing), (CKError(.userDeletedZone), .zoneMissing), (CKError(.unknownItem), .recordMissing),
            (CKError(.limitExceeded), .tooLarge), (CKError(.batchRequestFailed), .other),
            (CKError(.partialFailure, items: ["one": CKError(.quotaExceeded)]), .quotaExceeded),
            (CKError(.partialFailure, items: ["one": CKError(.quotaExceeded), "two": CKError(.batchRequestFailed)]), .other),
            (SyncTransportError.timedOut, .timedOut), (CocoaError(.fileNoSuchFile), .other),
            (CKError(.notAuthenticated), .accountUnavailable), (CKError(.accountTemporarilyUnavailable), .accountUnavailable),
            (CKError(.partialFailure, items: ["one": CKError(.notAuthenticated), "two": CKError(.batchRequestFailed)]), .accountUnavailable),
        ]
        for (error, mapped) in expected {
            XCTAssertEqual(SyncErrorMapping.transportError(for: error), mapped, "\(error)")
        }
    }

    func testASyncPushIsToldApartFromAnInboxPush() throws {
        let device = SoftwareDeviceIdentity().deviceID
        func push(_ body: [String: Any]) throws -> CKNotification {
            try XCTUnwrap(CKNotification(fromRemoteNotificationDictionary: ["ck": body.merging(["nid": "n", "cid": "synthetic"]) { $1 }]))
        }
        let sync = try push(["met": ["dbs": 1, "sid": "askkey_sync"]])
        XCTAssertTrue(SyncSubscription.isPush(sync))
        XCTAssertFalse(CloudKitInboxLayout.isPush(sync, for: device))
        XCTAssertFalse(SyncSubscription.isPush(try push(["met": ["dbs": 1, "sid": "another"]])))

        let zone = CloudKitInboxLayout.zoneName(for: device)
        let inbox = try push(["qry": ["dbs": 1, "sid": zone + "_quiet", "zid": zone, "zoid": CKCurrentUserDefaultName, "rid": "r", "fo": 1]])
        XCTAssertTrue(CloudKitInboxLayout.isPush(inbox, for: device))
        XCTAssertFalse(SyncSubscription.isPush(inbox))
        XCTAssertFalse(SyncSubscription.isPush(try push(["qry": ["dbs": 1, "sid": "askkey_sync", "zid": zone, "rid": "r", "fo": 1]])),
                       "a query notification under the sync ID")
    }
}
