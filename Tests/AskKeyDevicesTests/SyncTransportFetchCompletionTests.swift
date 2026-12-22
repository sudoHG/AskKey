@testable import AskKeyDevices
import XCTest

/// When a fetch or scan was complete (credential-sync spec → Transport seam → Complete fetch).
final class SyncTransportFetchCompletionTests: XCTestCase {
    private func failure(_ read: SyncFetchCompletion.Read, _ order: String, callError: SyncTransportError? = nil) -> SyncTransportError? {
        var completion = SyncFetchCompletion(read)
        for event in order.components(separatedBy: " > ") {
            let error: SyncTransportError? = event.hasSuffix("!") ? .networkUnavailable : nil
            switch event.prefix(while: { $0 != "!" }) {
            case "state": completion.record(.transportState(error))
            case "page": completion.record(.page(error))
            case "didZone": completion.record(.zoneFetched(error))
            case "zoneDeleted": completion.record(.zoneDeleted)
            case "record": completion.record(.recordFailed(.networkUnavailable))
            default: break
            }
        }
        return completion.failure(callError: callError)
    }

    /// T1 recorded the first three orders (#434, P16); `state` is a `stateUpdate`, `page` a
    /// `fetchedRecordZoneChanges` and `didZone` a `didFetchRecordZoneChanges`.
    func testTheRecordedEventOrdersGiveTheRecordedVerdicts() {
        let withChanges = "willFetch > state > dbChanges > state > willZone > state > page > state > didZone > didFetch"
        let orders: [(String, SyncTransportError?)] = [
            ("willFetch > state > state > didFetch", nil),
            (withChanges, nil),
            ("willFetch > state > dbChanges > zoneDeleted > state > state > didFetch", .zoneMissing),
            // The same orders with one thing wrong.
            (withChanges.replacingOccurrences(of: " > didZone", with: ""), .other),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone > page"), .other),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone > page > didZone"), nil),
            (withChanges.replacingOccurrences(of: "didZone", with: "didZone!"), .networkUnavailable),
            (withChanges.replacingOccurrences(of: "page", with: "page!"), .networkUnavailable),
            ("willFetch > state > state! > didFetch", .networkUnavailable),
        ]
        for (order, expected) in orders {
            XCTAssertEqual(failure(.fetch, order), expected, order)
            XCTAssertEqual(failure(.fetch, order, callError: .timedOut), .timedOut, order)
        }
    }

    /// One `page` per operation, and `didZone` for the zone result without `moreComing`.
    func testAScanNeedsItsFinalZoneResult() {
        let orders: [(String, SyncTransportError?)] = [
            ("page > page > didZone", nil),
            ("didZone", nil),
            ("", .other),
            ("page > page", .other),
            ("page > record! > page > didZone", .networkUnavailable),
        ]
        for (order, expected) in orders { XCTAssertEqual(failure(.scan, order), expected, order) }
    }
}
