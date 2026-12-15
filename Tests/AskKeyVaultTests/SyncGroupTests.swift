import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation
import XCTest
@testable import AskKeyVault

/// Groups from other Macs and their visibility to agents (credential-sync spec → Receiving →
/// Groups; Conflicts → Automatic resolutions): real signed versions applied to a temporary
/// library, checked through the App's group list, the agent catalog and agent organization.
final class SyncGroupTests: SyncApplyTestCase {
    private typealias Macs = SyncApplyMacs
    private let team = SyncApplyMacs.id("team")

    func testAGroupFromAnotherMacReachesAgentsOnlyOnceItHasAVisibleMember() async throws {
        let (library, macs) = try await makeSyncLibrary()
        XCTAssertEqual(try apply(library, macs, try group(macs, "B", team, ["B": 1], "SYNTHETIC-TEAM")), [.applied])
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-TEAM"], "the App shows it")
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), [])
        try library.create("SYNTHETIC-VISIBLE", .ask)
        assertUnavailable(try library.vault.requestAgentTextWrite(organize(.move(credential: "SYNTHETIC-VISIBLE",
                                                                                   group: "SYNTHETIC-TEAM"))))
        assertUnavailable(try library.vault.requestAgentTextWrite(organize(.deleteGroup("SYNTHETIC-TEAM"))))

        let hidden = SyncApplyMacs.id("hidden member")
        try apply(library, macs, try macs.item("B", hidden, ["B": 1], content: Macs.credential(
            "SYNTHETIC-HIDDEN", permission: .hidden, group: "SYNTHETIC-TEAM")))
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), [], "a Hidden member shows nothing")
        let member = SyncApplyMacs.id("member")
        try apply(library, macs, try macs.item("B", member, ["B": 1], content: Macs.credential(
            "SYNTHETIC-MEMBER", group: "SYNTHETIC-TEAM")))
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["SYNTHETIC-TEAM"])

        // A group created here, by the person or flagged on its item, appears while empty.
        try library.vault.createCredentialGroup("SYNTHETIC-LOCAL", using: .allow)
        let here = SyncApplyMacs.id("here")
        try apply(library, macs, try group(macs, "B", here, ["B": 1], "SYNTHETIC-HERE"))
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["SYNTHETIC-LOCAL", "SYNTHETIC-TEAM"])
        try library.store.writeSyncTables { tables in
            var record = try XCTUnwrap(try tables.itemRecord(here))
            record.payload.createdHere = true
            try tables.save(record)
        }
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["SYNTHETIC-HERE", "SYNTHETIC-LOCAL", "SYNTHETIC-TEAM"])
    }

    func testSameNamedGroupsCollapseAndPresentFalseRemovesOnlyTheStoredName() async throws {
        let (library, macs) = try await makeSyncLibrary()
        let twin = SyncApplyMacs.id("twin")
        try apply(library, macs, try group(macs, "B", team, ["B": 1], "SYNTHETIC-TEAM"),
                  try group(macs, "C", twin, ["C": 1], "synthetic-team"))
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-TEAM"])
        let member = SyncApplyMacs.id("member")
        try apply(library, macs, try macs.item("B", member, ["B": 1], content: Macs.credential(
            "SYNTHETIC-MEMBER", group: "SYNTHETIC-TEAM")))
        let id = try credentialID(library, member)

        try apply(library, macs, try group(macs, "B", team, ["B": 2], "SYNTHETIC-TEAM", present: false))
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-TEAM"], "the twin still names it")
        try apply(library, macs, try group(macs, "C", twin, ["C": 2], "synthetic-team", present: false))
        XCTAssertEqual(try storedGroups(library), [])
        XCTAssertEqual(try library.vault.listTextCredentials().first { $0.id == id }?.groupName, "SYNTHETIC-TEAM",
                       "a credential keeps its group until its own version changes it")
        XCTAssertEqual(try library.vault.brokerCredentialGroups(), ["SYNTHETIC-TEAM"], "it has a visible member")
    }

    func testConcurrentGroupVersionsKeepTheGroupUntilAResolutionDecides() async throws {
        let (library, macs) = try await makeSyncLibrary()
        try apply(library, macs, try group(macs, "B", team, ["B": 1], "SYNTHETIC-OLD"))
        let renamed = try group(macs, "B", team, ["B": 2], "SYNTHETIC-NEW")
        XCTAssertEqual(try apply(library, macs, renamed), [.applied])
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-NEW"])

        XCTAssertEqual(try apply(library, macs, try group(macs, "C", team, ["B": 1, "C": 1], "SYNTHETIC-OLD", present: false)),
                       [.conflict])
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-NEW"], "the version that keeps the group")
        let other = try group(macs, "C", team, ["B": 1, "C": 2], "SYNTHETIC-OTHER")
        XCTAssertEqual(try apply(library, macs, other), [.conflict])
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-NEW", "SYNTHETIC-OTHER"])
        XCTAssertEqual(try record(library, team)?.payload.conflicts?.count, 1, "the newer side replaced the older")
        XCTAssertEqual(try apply(library, macs, try group(macs, "C", team, ["B": 1, "C": 1], "SYNTHETIC-OLD", present: false)),
                       [.ignored])

        let waiting = try group(macs, "A", team, ["A": 1, "B": 2, "C": 2], "SYNTHETIC-FROZEN",
                               resolves: [renamed.version.digest, other.version.digest])
        XCTAssertEqual(try apply(library, macs, waiting, frozen: true), [.restricted])
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-NEW", "SYNTHETIC-OTHER"], "content waits for the thaw")
        let resolution = try group(macs, "A", team, ["A": 1, "B": 2, "C": 2], "SYNTHETIC-NEW",
                                   resolves: [renamed.version.digest, other.version.digest])
        XCTAssertEqual(try apply(library, macs, resolution), [.applied])
        XCTAssertEqual(try storedGroups(library), ["SYNTHETIC-NEW"])
        XCTAssertNil(try record(library, team)?.payload.conflicts)
        XCTAssertEqual(try events(library), [], "groups confer no authority and record no event")
    }

    func testNamesThatNormalizeAlikeAreOneGroupInEitherArrivalOrder() async throws {
        for groupFirst in [true, false] {
            let (library, macs) = try await makeSyncLibrary()
            let member = SyncApplyMacs.id("member")
            let group = try group(macs, "B", team, ["B": 1], "SYNTHETIC-TEAM")
            let credential = try macs.item("B", member, ["B": 1], content: Macs.credential(
                "SYNTHETIC-MEMBER", group: "synthetic-team"))
            if groupFirst {
                try apply(library, macs, group)
                try apply(library, macs, credential)
            } else {
                try apply(library, macs, credential)
                try apply(library, macs, group)
            }
            let spelling = groupFirst ? "SYNTHETIC-TEAM" : "synthetic-team"
            XCTAssertEqual(try storedGroups(library), [spelling], "\(groupFirst)")
            XCTAssertEqual(try library.vault.listCredentialGroups(), [spelling], "\(groupFirst)")
            XCTAssertEqual(try library.vault.brokerCredentialGroups(), [spelling], "\(groupFirst)")
            XCTAssertEqual(try library.vault.brokerCredentialCatalog().first?.group, spelling, "\(groupFirst)")
            let id = try credentialID(library, member)
            XCTAssertEqual(try library.vault.listTextCredentials().first { $0.id == id }?.groupName, spelling)

            // A local write keeps the spelling the person chose, as on a Mac in no library.
            let local = try library.vault.createTextCredential(.init(name: "SYNTHETIC-LOCAL", value: "synthetic",
                                                                      groupName: "Synthetic-Team"), using: .allow)
            XCTAssertEqual(try library.vault.listTextCredentials().first { $0.id == local.id }?.groupName,
                           "Synthetic-Team")
        }
    }

    // MARK: Helpers

    private func group(_ macs: SyncApplyMacs, _ writer: String, _ itemID: SyncID, _ counters: [String: UInt64],
                       _ name: String, present: Bool = true, resolves: [SyncDigest] = []) throws -> SyncInboundItem {
        try macs.item(writer, itemID, counters, kind: .group, resolves: resolves,
                      content: Data(#"{"name":"\#(name)","present":\#(present)}"#.utf8))
    }

    private func storedGroups(_ library: SyncPermissionLibrary) throws -> [String] {
        let store = try library.store
        let key = try library.library.key
        return try store.db.read { try CredentialGroupsConfig.read($0, vaultKey: key) }.sorted()
    }

    private func organize(_ operation: BrokerOrganizationOperation) -> AgentTextWriteRequest {
        .init(operationID: UUID().uuidString, action: .organize([operation]), callerName: "Synthetic Agent",
              callerPurpose: "Organize synthetic fixtures")
    }

    private func assertUnavailable(_ action: @autoclosure () throws -> AgentTextWriteRequestOutcome,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), file: file, line: line) { error in
            guard case VaultError.credentialUnavailable = error else {
                return XCTFail("Expected generic unavailable, got \(error)", file: file, line: line)
            }
        }
    }
}
