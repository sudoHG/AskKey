import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// The sealed payloads T8b adds or extends (credential-sync spec → Local storage), pinned as property lists: rows
/// written before T8b decode with none of its fields, and every new field has the key and shape stored here, so a
/// later change that would strand stored rows fails (Astra R1-12, Fable R1-10). Synthetic values only.
final class SyncHeldEncodingTests: XCTestCase {
    private let digest = Data(repeating: 0xD1, count: 32)
    private let device = Data(repeating: 0xE2, count: 16)
    private let item = Data(repeating: 0x1A, count: 16)

    func testRowsWrittenBeforeT8bDecodeWithNoneOfItsFields() throws {
        let stored: [String: Any] = ["bytes": Data([1, 2, 3]), "wrapEpoch": 1]
        let arrival = try decode(SyncHeldArrival.self, ["version": stored, "decided": true])
        XCTAssertTrue(arrival.decided)
        XCTAssertNil(arrival.decision)
        XCTAssertNil(arrival.covering)

        let built = try decode(SyncBuiltVersion.self, ["bytes": Data([4]), "epoch": 2, "restrictionOnly": false])
        XCTAssertNil(built.waiting)
        XCTAssertNil(built.withoutRevision)
        XCTAssertNil(built.choosesPermission)
        let intent = try decode(SyncIntent.self, ["itemID": item, "kind": 1, "action": 2, "permission": "ask"])
        XCTAssertNil(intent.choosesPermission)
        XCTAssertNil(intent.decision)
        let payload = try SyncOutboundPayload(encoded: try plist(["built": ["bytes": Data([4]), "epoch": 2,
                                                                            "restrictionOnly": true]]))
        XCTAssertNil(payload.held)
        XCTAssertEqual(payload.built?.restrictionOnly, true)
    }

    func testTheNewStoredEncodingsArePinned() throws {
        let reference: [String: Any] = ["digest": digest, "entries": [["device": device, "counter": 7]]]
        var arrival = SyncHeldArrival(version: try decode(SyncStoredVersion.self, ["bytes": Data([9]), "wrapEpoch": 3]),
                                      decided: true)
        arrival.decision = .discard
        arrival.covering = try decode(SyncVersionReference.self, reference)
        try assertPinned(arrival, ["version": ["bytes": Data([9]), "wrapEpoch": 3], "decided": true, "decision": 2,
                                   "covering": reference])

        try assertPinned(SyncSendWait.held(digest: digest), ["held": ["digest": digest]])
        try assertPinned(SyncSendWait.setAside(recordName: "i_name"), ["setAside": ["recordName": "i_name"]])

        let intent: [String: Any] = ["itemID": item, "kind": 1, "credentialID": "credential", "base": reference,
                                     "action": 2, "permission": "ask", "recycledAt": "2026-12-16T00:00:00.000Z"]
        let plan = SyncHeldPlan(originID: item, branchID: device, waiting: try decode(SyncIntent.self, intent))
        try assertPinned(plan, ["originID": item, "branchID": device, "waiting": intent])

        try assertPinned(SyncSetAsideRecord(recordName: "i_name", systemFields: Data([5]), ignored: true),
                         ["recordName": "i_name", "systemFields": Data([5]), "ignored": true])

        let entry = SyncExposurePayload.Entry(itemID: item, credentialID: "credential", name: "SYNTHETIC",
                                              component: "VALUE", values: [digest], revoked: false)
        let exposure = SyncExposurePayload(statement: digest, lastEpoch: 4, answer: 1, localAnswer: nil, entries: [entry])
        try assertPinned(exposure, ["statement": digest, "lastEpoch": 4, "answer": 1,
                                    "entries": [["itemID": item, "credentialID": "credential", "name": "SYNTHETIC",
                                                 "component": "VALUE", "values": [digest], "revoked": false]]])
        let answered = SyncExposurePayload(statement: digest, lastEpoch: 4, answer: nil, localAnswer: 2, entries: [])
        try assertPinned(answered, ["statement": digest, "lastEpoch": 4, "localAnswer": 2, "entries": [] as [Any]])
        // T12c: the departure's library, and what an entry showed when a later membership cleared its item's record.
        var settled = SyncExposurePayload.Entry(itemID: item, credentialID: nil, name: "SYNTHETIC", component: "VALUE",
                                                values: [], revoked: false)
        settled.replaced = true
        let stamped = SyncExposurePayload(statement: digest, lastEpoch: 4, library: item, answer: nil, localAnswer: nil,
                                          entries: [settled])
        try assertPinned(stamped, ["statement": digest, "lastEpoch": 4, "library": item,
                                   "entries": [["itemID": item, "name": "SYNTHETIC", "component": "VALUE",
                                                "values": [] as [Any], "revoked": false, "replaced": true]]])
    }

    func testEveryDecisionAndTheOuterPayloadsArePinned() throws {
        let stored: [String: Any] = ["bytes": Data([9]), "wrapEpoch": 3]
        for (decision, raw) in [(SyncHeldDecision.keep, 1), (.discard, 2), (.covered, 3)] {
            var arrival = SyncHeldArrival(version: try decode(SyncStoredVersion.self, stored), decided: true)
            arrival.decision = decision
            try assertPinned(arrival, ["version": stored, "decided": true, "decision": raw])
        }
        let mark: [String: Any] = ["held": digest, "permission": "hidden", "recycledAt": "2026-12-16T00:00:00.000Z"]
        let intent: [String: Any] = ["itemID": item, "kind": 1, "action": 2, "revision": Data([7]), "decision": mark,
                                     "choosesPermission": true]
        try assertPinned(try decode(SyncIntent.self, intent), intent)
        XCTAssertEqual(try decode(SyncIntent.self, intent).choosesPermission, true)
        var built = try decode(SyncBuiltVersion.self, ["bytes": Data([4]), "epoch": 2, "restrictionOnly": false])
        built.waiting = .held(digest: digest)
        built.decision = SyncIntentDecision(held: digest)
        built.withoutRevision = true
        built.choosesPermission = true
        let builtPlist: [String: Any] = ["bytes": Data([4]), "epoch": 2, "restrictionOnly": false,
                                         "waiting": ["held": ["digest": digest]], "decision": ["held": digest],
                                         "withoutRevision": true, "choosesPermission": true]
        try assertPinned(built, builtPlist)
        let plan = SyncHeldPlan(originID: item, branchID: device, waiting: try decode(SyncIntent.self, intent))
        let outbound = SyncOutboundPayload(held: plan)
        try assertPinned(outbound, ["held": ["originID": item, "branchID": device, "waiting": intent]])
        try assertPinned(SyncOutboundPayload(built: built), ["built": builtPlist])
        // Each flag alone, so swapped keys would fail (Astra R1-7).
        let plain: [String: Any] = ["bytes": Data([4]), "epoch": 2, "restrictionOnly": false]
        var withoutRevision = try decode(SyncBuiltVersion.self, plain)
        withoutRevision.withoutRevision = true
        try assertPinned(withoutRevision, plain.merging(["withoutRevision": true]) { $1 })
        var chosen = try decode(SyncBuiltVersion.self, plain)
        chosen.choosesPermission = true
        try assertPinned(chosen, plain.merging(["choosesPermission": true]) { $1 })
        XCTAssertNil(try decode(SyncBuiltVersion.self, plain.merging(["choosesPermission": true]) { $1 }).withoutRevision)
        XCTAssertNil(try decode(SyncBuiltVersion.self, plain.merging(["withoutRevision": true]) { $1 }).choosesPermission)
        var released = SyncRecordPayload()
        released.republishing = true
        try assertPinned(released, ["republishing": true])
        XCTAssertNil(try decode(SyncRecordPayload.self, [:]).republishing)
    }

    /// T8d's two fields of a `sync_records` payload (#477 Fable R1-3).
    func testTheRecordFieldsT8dAddsArePinned() throws {
        let reference: [String: Any] = ["digest": digest, "entries": [["device": device, "counter": 7]]]
        let server: [String: Any] = ["systemFields": Data([5]), "version": reference, "wrapEpoch": 3]
        var fetched = SyncRecordPayload()
        fetched.server = try decode(SyncServerRecord.self, server)
        try assertPinned(fetched, ["server": server])
        var restricted = SyncRecordPayload()
        restricted.restrictedBy = try decode(SyncVersionReference.self, reference)
        try assertPinned(restricted, ["restrictedBy": reference])
        XCTAssertNil(try decode(SyncRecordPayload.self, [:]).server)
        XCTAssertNil(try decode(SyncRecordPayload.self, [:]).restrictedBy)
    }

    /// What T10b adds to a row of the send queue. A row stored before it counts as this library's, as one that no send has
    /// carried, and as one that CloudKit has not refused.
    func testTheQueueFieldsT10bAddsArePinned() throws {
        let plain: [String: Any] = ["bytes": Data([4]), "epoch": 2, "restrictionOnly": false]
        var built = try decode(SyncBuiltVersion.self, plain)
        XCTAssertNil(built.handedOver)
        XCTAssertNil(built.refused)
        built.handedOver = true
        try assertPinned(built, plain.merging(["handedOver": true]) { $1 })
        (built.handedOver, built.refused) = (nil, true)
        try assertPinned(built, plain.merging(["refused": true]) { $1 })
        var payload = SyncOutboundPayload(built: try decode(SyncBuiltVersion.self, plain))
        payload.library = item
        try assertPinned(payload, ["built": plain, "library": item])
        XCTAssertNil(try SyncOutboundPayload(encoded: try plist(["built": plain])).library)
    }

    // MARK: Helpers

    private func plist(_ object: [String: Any]) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ object: [String: Any]) throws -> T {
        try PropertyListDecoder().decode(type, from: try plist(object))
    }

    /// The value encodes to exactly this property list, and that property list decodes back to the value.
    private func assertPinned<T: Codable & Equatable>(_ value: T, _ expected: [String: Any],
                                                      file: StaticString = #filePath, line: UInt = #line) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let encoded = try PropertyListSerialization.propertyList(from: try encoder.encode(value), format: nil)
        XCTAssertEqual(encoded as? NSDictionary, expected as NSDictionary, file: file, line: line)
        XCTAssertEqual(try decode(T.self, expected), value, file: file, line: line)
    }
}
