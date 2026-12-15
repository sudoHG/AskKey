import AskKeyBroker
import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// Credentials to Change (credential-sync spec → Removal; Exposure, Correction C2). A member library ("Here")
/// with A and B; B departs. Synthetic values only.
final class SyncExposureTests: SyncConflictTestCase {
    func testCredentialsToChangeListWhatARemovedMacCouldReadUntilMarkedRevoked() async throws {
        let (library, macs) = try await makeMember()
        let shared = Macs.id("shared"), own = Macs.id("own"), later = Macs.id("later")
        let before = try macs.item("A", shared, ["A": 1], content: Macs.credential("SYNTHETIC-SHARED", value: "synthetic-old"))
        let written = try macs.item("B", own, ["B": 1], content: Macs.credential("SYNTHETIC-OWN"))
        XCTAssertEqual(try receive(library, macs, before, written), [.applied, .applied])
        try await macs.remove("B", by: "A", listing: [written.version])
        let exposures = try macs.state.exposures
        let exposure = try XCTUnwrap(exposures.first)
        XCTAssertEqual(exposure.lastEpoch, 1)
        let after = try macs.item("A", later, ["A": 2], content: Macs.credential("SYNTHETIC-LATER"), firstEpoch: 2, wrapEpoch: 2)
        XCTAssertEqual(try receive(library, macs, after), [.applied])

        try library.vault.recordSyncExposures(exposures)
        try library.vault.recordSyncExposures(exposures)
        let departure = try XCTUnwrap(try library.vault.syncCredentialsToChange().first)
        XCTAssertEqual(departure.admission, exposure.admission)
        XCTAssertEqual(departure.answer, .lostOrOutOfControl)
        XCTAssertEqual(departure.entries.map(\.name).sorted(), ["SYNTHETIC-OWN", "SYNTHETIC-SHARED"],
                       "first written at or below L, or its own; a credential first written above L is not listed")
        XCTAssertEqual(departure.entries.first { $0.itemID == shared }?.credentialID, try credentialID(library, shared))
        XCTAssertEqual(departure.entries.map(\.replacementSaved), [false, false])

        let unchanged = try macs.item("A", shared, ["A": 3], content: Macs.credential("SYNTHETIC-SHARED", value: "synthetic-old"),
                                      firstEpoch: 2, wrapEpoch: 2)
        XCTAssertEqual(try receive(library, macs, unchanged), [.applied])
        XCTAssertEqual(try entry(library, shared)?.replacementSaved, false, "a later version that keeps the value")
        let replaced = try macs.item("A", shared, ["A": 4], content: Macs.credential("SYNTHETIC-SHARED", value: "synthetic-new"),
                                     firstEpoch: 2, wrapEpoch: 2)
        XCTAssertEqual(try receive(library, macs, replaced), [.applied])
        XCTAssertEqual(try entry(library, shared)?.replacementSaved, true)
        XCTAssertEqual(try entry(library, shared)?.component, "VALUE")

        try library.vault.markSyncExposureRevoked(admission: exposure.admission, itemID: shared, component: "VALUE")
        try library.vault.recordSyncExposures(exposures)
        XCTAssertNil(try entry(library, shared), "cleared only when marked revoked, and for good")
        XCTAssertNotNil(try entry(library, own))
        XCTAssertEqual(try library.row(try credentialID(library, own)), .ask, "it forces nothing")
    }

    func testALeaveAsksTheLostOrNotQuestionHere() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("left")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 1], content: Macs.credential("SYNTHETIC-LEFT"))),
                       [.applied])
        try await macs.leave("B")
        let exposures = try macs.state.exposures
        try library.vault.recordSyncExposures(exposures)
        let admission = try XCTUnwrap(exposures.first).admission
        XCTAssertNil(try XCTUnwrap(try library.vault.syncCredentialsToChange().first).answer)
        XCTAssertEqual(try library.vault.syncCredentialsToChange().first?.entries.map(\.name), ["SYNTHETIC-LEFT"])

        try library.vault.answerSyncDeparture(admission: admission, exposure: .replacedOrReset)
        try library.vault.recordSyncExposures(exposures)
        XCTAssertEqual(try library.vault.syncCredentialsToChange().first?.answer, .replacedOrReset, "the answer stays")
        XCTAssertThrowsError(try library.vault.answerSyncDeparture(admission: SyncApplyMacs.digest("unknown"),
                                                                   exposure: .lostOrOutOfControl))
    }

    private func entry(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws -> SyncExposureEntry? {
        try library.vault.syncCredentialsToChange().first?.entries.first { $0.itemID == itemID }
    }
}
