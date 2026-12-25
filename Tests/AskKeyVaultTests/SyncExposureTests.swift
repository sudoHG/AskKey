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

        try library.vault.markSyncExposuresRevoked(admission: exposure.admission, [try XCTUnwrap(try entry(library, shared))])
        try library.vault.recordSyncExposures(exposures)
        XCTAssertNil(try entry(library, shared), "cleared only when marked revoked, and for good")
        XCTAssertNotNil(try entry(library, own))
        XCTAssertEqual(try library.row(try credentialID(library, own)), .ask, "it forces nothing")
    }

    func testMarkAsRevokedTakesSeveralEntriesAndSkipsOneThatIsGone() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let one = Macs.id("one"), two = Macs.id("two"), three = Macs.id("three")
        XCTAssertEqual(try receive(library, macs, try macs.item("B", one, ["B": 1], content: Macs.credential("SYNTHETIC-ONE")),
                                   try macs.item("B", two, ["B": 2], content: Macs.credential("SYNTHETIC-TWO")),
                                   try macs.item("B", three, ["B": 3], content: Macs.credential("SYNTHETIC-THREE"))),
                       [.applied, .applied, .applied])
        try await macs.remove("B", by: "A")
        try await macs.remove("C", by: "A")
        try library.vault.recordSyncExposures(try macs.state.exposures)
        let b = try XCTUnwrap(macs.admissions["B"]), c = try XCTUnwrap(macs.admissions["C"])
        func names(_ admission: SyncDigest) throws -> [String] {
            try library.vault.syncCredentialsToChange().first { $0.admission == admission }?.entries.map(\.name).sorted() ?? []
        }
        let listed = try XCTUnwrap(try library.vault.syncCredentialsToChange().first { $0.admission == b }).entries
        XCTAssertEqual(try names(b), ["SYNTHETIC-ONE", "SYNTHETIC-THREE", "SYNTHETIC-TWO"])

        // The list on the screen still has the first one, which was marked meanwhile.
        try library.vault.markSyncExposuresRevoked(admission: b, listed.filter { $0.itemID == one })
        try library.vault.markSyncExposuresRevoked(admission: b, listed.filter { $0.itemID != three })
        XCTAssertEqual(try names(b), ["SYNTHETIC-THREE"])
        XCTAssertEqual(try names(c), ["SYNTHETIC-ONE", "SYNTHETIC-THREE", "SYNTHETIC-TWO"], "the other Mac could read them too")
        XCTAssertNoThrow(try library.vault.markSyncExposuresRevoked(admission: SyncApplyMacs.digest("gone"), listed))
        XCTAssertEqual(try names(b), ["SYNTHETIC-THREE"])
    }

    /// A value that turns up between the list and the mark is one the person has not seen, so its entry stays. The others are
    /// marked.
    func testMarkAsRevokedLeavesAnEntryWithAnotherValueSince() async throws {
        let (library, macs) = try await makeMember(), one = Macs.id("one"), two = Macs.id("two")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", one, ["A": 1], content: Macs.credential("SYNTHETIC-ONE")),
                                   try macs.item("A", two, ["A": 2], content: Macs.credential("SYNTHETIC-TWO"))), [.applied, .applied])
        try await macs.remove("B", by: "A")
        try library.vault.recordSyncExposures(try macs.state.exposures)
        let admission = try XCTUnwrap(macs.admissions["B"])
        func listed() throws -> [SyncExposureEntry] { try XCTUnwrap(try library.vault.syncCredentialsToChange().first).entries }
        let seen = try listed()
        XCTAssertEqual(seen.map(\.name).sorted(), ["SYNTHETIC-ONE", "SYNTHETIC-TWO"])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", one, ["B": 3], content: Macs.credential("SYNTHETIC-ONE", value: "synthetic-late"))),
                       [.held])
        try library.vault.markSyncExposuresRevoked(admission: admission, seen)
        XCTAssertEqual(try listed().map(\.name), ["SYNTHETIC-ONE"])
        try library.vault.markSyncExposuresRevoked(admission: admission, listed())
        XCTAssertEqual(try listed(), [])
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

    /// F R1-5, A R1-10, F R1-9: recorded at the chain step, before the fetch's items apply, the version current at
    /// the departure counts even when a later version replaces it in the same fetch; the name follows the
    /// credential; a value newly found readable reopens a revoked entry; a Remove's signed answer stays.
    func testExposuresAreRecordedAtTheChainStepAndReopenForANewValue() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("asleep")
        XCTAssertEqual(try receive(library, macs, try macs.item("A", item, ["A": 1], content: Macs.credential(
            "SYNTHETIC-ASLEEP", value: "synthetic-old"))), [.applied])
        try await macs.remove("B", by: "A")
        let admission = try XCTUnwrap(try macs.state.exposures.first).admission
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(),
                                                                     here: "Here"))
        let renamed = try macs.item("A", item, ["A": 2], content: Macs.credential("SYNTHETIC-AWAKE", value: "synthetic-old"),
                                    firstEpoch: 2, wrapEpoch: 2)
        XCTAssertEqual(try receive(library, macs, renamed), [.applied])
        try library.vault.recordSyncExposures(try macs.state.exposures)
        XCTAssertEqual(try entry(library, item)?.name, "SYNTHETIC-AWAKE")
        XCTAssertEqual(try entry(library, item)?.replacementSaved, false)

        try library.vault.markSyncExposuresRevoked(admission: admission, [try XCTUnwrap(try entry(library, item))])
        XCTAssertNil(try entry(library, item))
        let late = try macs.item("B", item, ["B": 3], content: Macs.credential("SYNTHETIC-AWAKE", value: "synthetic-late"))
        XCTAssertEqual(try receive(library, macs, late), [.held])
        try library.vault.recordSyncExposures(try macs.state.exposures)
        XCTAssertNotNil(try entry(library, item), "a value newly found readable reopens it")
        XCTAssertThrowsError(try library.vault.answerSyncDeparture(admission: admission, exposure: .replacedOrReset)) {
            XCTAssertEqual($0 as? SyncResolutionError, .choiceNotOffered)
        }
        XCTAssertEqual(try library.vault.syncCredentialsToChange().first?.answer, .lostOrOutOfControl)
    }

    /// R1-11: the documented receiver sequence, the chain step then the fetch's items, lists a value first seen in
    /// the fetch that carries the departure, with no later scan.
    func testAValueFirstSeenInTheDepartingFetchIsListedAtOnce() async throws {
        let (library, macs) = try await makeMember()
        let item = Macs.id("first seen late")
        try await macs.remove("B", by: "A")
        try library.vault.withdrawSyncVersions(context: macs.context(excluded: try library.vault.syncHeldDigests(),
                                                                     here: "Here"))
        XCTAssertEqual(try library.vault.syncCredentialsToChange().first?.entries, [])
        XCTAssertEqual(try receive(library, macs, try macs.item("B", item, ["B": 2], content: Macs.credential(
            "SYNTHETIC-FIRST-SEEN", value: "synthetic-b"))), [.held])
        XCTAssertEqual(try entry(library, item)?.name, "SYNTHETIC-FIRST-SEEN")
    }

    private func entry(_ library: SyncPermissionLibrary, _ itemID: SyncID) throws -> SyncExposureEntry? {
        try library.vault.syncCredentialsToChange().first?.entries.first { $0.itemID == itemID }
    }
}
