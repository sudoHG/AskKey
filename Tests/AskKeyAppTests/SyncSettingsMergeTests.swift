import AskKeyBroker
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Review the Merge** and the group from the Add to the Macs (credential-sync spec → Joining and the merge plan).
final class SyncSettingsMergeTests: SyncSettingsJoinTestCase {
    private let ready = SyncJoinStep.planReady(addedBy: "A")
    /// What B calls itself in its own flow.
    private static let nameOfThisMac = nameOfA

    /// B has its plan, and nobody has opened it. A has these credentials.
    private func planned(_ names: [String] = ["SYNTHETIC-A"], line: UInt = #line) async throws -> SyncTestPage {
        try await beginPlanning(names, line: line)
        let page = try await open(line: line)
        try await until("the plan is ready", line: line) { page.join(self.ready) }
        return page
    }

    /// The same, with the sheet.
    private func reviewed(line: UInt = #line) async throws -> SyncTestPage {
        let page = try await planned(line: line)
        page.model.actions.reviewMerge()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .plan(try XCTUnwrap(page.plan, line: line), isChanged: false)), line: line)
        try await until("B looks more often", line: line) { self.join.isWatched }
        return page
    }

    /// The group has both Macs, and nothing of the join.
    private func isMember(_ page: SyncTestPage) -> Bool {
        guard case .running = page.values.state else { return false }
        return page.names == ["A", Self.nameOfThisMac] && page.values.begun == nil
    }

    // MARK: The whole way

    /// The sheet that began with the link ends with "This Mac joined sync."
    func testAMergeFromTheLinkToTheMacs() async throws {
        try await start()
        let page = try await open()
        try a.mac.create("SYNTHETIC-A")
        try await confirm(page)
        a.devices.syncPairing?.finish()
        try await add()
        try await pass(5 * 60)
        try await until("the plan is ready") { page.plan != nil }
        let plan = SyncJoinValues.Stage.plan(SyncMergePlanValues(added: 1, joining: 2), isChanged: false)
        XCTAssertEqual(page.join, SyncJoinValues(stage: plan))
        XCTAssertTrue(page.join(ready))
        XCTAssertEqual(page.rows.last, row("“A” added this Mac.", .reviewMerge))
        XCTAssertTrue(join.isWatched)

        // From the press on it says that it merges, and a second press does nothing.
        let prompts = b.prompts
        b.script.authenticationResults = [.cancelled, .failed]
        var said: [SyncJoinValues?] = []
        b.script.duringAuthentication = {
            await page.merge()
            said.append(page.join)
            XCTAssertEqual(page.rows.last, self.row("Merging…", .cancel))
        }
        for feedback in [PairingFeedback.authenticationCancelled, .authenticationFailed] {
            await page.merge()
            XCTAssertEqual(page.join, SyncJoinValues(stage: plan, feedback: .pairing(feedback)))
        }
        XCTAssertFalse(page.window.credentials.contains { $0.name == "SYNTHETIC-A" })
        page.model.joinActions.merge()
        try await until("this Mac has joined") { page.join == SyncJoinValues(stage: .joined) }
        XCTAssertEqual(said, Array(repeating: SyncJoinValues(stage: .waiting(.merge)), count: 3))
        XCTAssertEqual(Array(b.script.authenticationReasons.dropFirst(prompts)), Array(repeating: "merge this Mac's credentials", count: 3))
        try await until("the window shows what the library has") { page.window.credentials.contains { $0.name == "SYNTHETIC-A" } }
        try await until("the group has the Macs") { self.isMember(page) }
        XCTAssertNil(page.window.errorMessage)

        // The person has seen it.
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil }
        XCTAssertNil(join.state)
        XCTAssertFalse(join.isWatched)
    }

    /// The sheet is closed while it merges, or the page too. The group says it all, and nothing is left to be seen.
    func testAMergeThatNobodyWatches() async throws {
        for closesPage in [false, true] {
            let name = "without the page: \(closesPage)"
            let page = try await reviewed(), hold = b.hold(.scanZone)
            page.model.joinActions.merge()
            await hold.reached()
            XCTAssertEqual(page.join, SyncJoinValues(stage: .waiting(.merge)), name)
            if closesPage { page.model.pageClosed() } else { page.model.joinActions.close() }
            try await until("it is closed: \(name)") { page.join == nil }
            await hold.release()
            try await until("this Mac has joined: \(name)") { self.join.state == nil }
            assertItIsMember(name)
            try await until("the window has read: \(name)") { page.window.credentials.contains { $0.name == "SYNTHETIC-A" } }
            let later = closesPage ? try await open() : page
            try await until("the group has the Macs: \(name)") { self.isMember(later) }
            XCTAssertNil(later.join, name)
        }
    }

    /// Something else closes the sheet that says it. Then too the person has seen it.
    func testASheetThatIsClosedAfterTheMerge() async throws {
        let page = try await reviewed()
        await page.merge()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .joined))
        page.model.pageClosed()
        XCTAssertNil(page.join)
        XCTAssertNil(join.state)
    }

    /// Another window closes the sheet at once, and the join says nothing more. This window still shows what the library has.
    func testAMergeThatIsClosedElsewhere() async throws {
        let page = try await reviewed(), seen = SyncStepRecorder(join) { [join] in if $0 == .joined { join.dismiss() } }
        await page.merge()
        XCTAssertNil(join.state)
        XCTAssertTrue(seen.steps.contains(.joined))
        try await until("the window shows what the library has") { page.window.credentials.contains { $0.name == "SYNTHETIC-A" } }
    }

    /// Only a member's own pass writes the list of the Macs, so right after the commit it is empty. That pass begins at once, not
    /// at the next scheduled time, and also if its fetch fails. Until it has ended, the group says nothing about the Macs.
    func testTheMacsAreReadAtOnce() async throws {
        for fails in [false, true] {
            let page = try await reviewed(), now = b.mac.clock.now(), hold = b.hold(.fetch, at: .request)
            if fails { b.mac.transport.failNext(.fetch, with: .networkUnavailable) }
            await page.merge()
            await hold.reached()
            try await until("the group is a member's") { if case .running(_?) = page.values.state { page.values.allowRemote == .on } else { false } }
            XCTAssertEqual(page.values.admissions, [])
            XCTAssertEqual(Array(page.rows.prefix(2)), [
                .status([.init(text: "2 changes waiting to send", isWarning: false)], add: .init(isEnabled: true)),
                .allowRemote(SyncAllowRemotePresentation(.on)),
            ])
            await hold.release()
            try await until("the group has the Macs, fails: \(fails)") { self.isMember(page) }
            XCTAssertEqual(b.mac.clock.now(), now, "nothing waited for a time")
        }
    }

    // MARK: The sheet at the plan

    func testAPlanIsOpenedOnce() async throws {
        let page = try await planned()
        let group = SyncSettingsRenderTests.host(SyncSettingsSection(values: page.values, actions: page.model.actions).frame(width: 760))
        XCTAssertTrue(SyncSettingsRenderTests.accessibilityTexts(in: group).contains("settings-sync-review-merge"))
        page.model.actions.addMac()
        try await until("the other sheet is open") { page.add != nil }
        page.model.actions.reviewMerge()
        XCTAssertNil(page.join)
        page.model.closeSheet()
        page.model.actions.reviewMerge()
        XCTAssertNotNil(page.plan)
        try await until("B looks more often") { self.join.isWatched }
        let sheet = page.model.joinSheet
        page.model.actions.reviewMerge()
        XCTAssertTrue(page.model.joinSheet === sheet)
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil && !self.join.isWatched }
        XCTAssertTrue(page.join(ready), "closing ends nothing")
        page.model.actions.reviewMerge()
        XCTAssertNotNil(page.plan)
        // The join is taken back from the group of another window, so there is nothing to show.
        await page.model.cancelBegun()
        try await until("it is closed") { page.join == nil && page.model.joinSheet == nil }
    }

    /// What the person chose stays until another join begins.
    func testTheSwitchStaysAsThePersonLeftIt() async throws {
        let page = try await reviewed()
        XCTAssertEqual(page.join?.usesAllowRemote, true)
        page.model.joinActions.setAllowRemote(false)
        XCTAssertEqual(page.join?.usesAllowRemote, false)
        page.model.joinActions.close()
        try await until("it is closed") { page.join == nil }
        // Another plan has taken its place meanwhile.
        try a.mac.create("SYNTHETIC-NEW")
        try await rotate()
        try await until("A has sent it") { await self.a.isIdle }
        try await pass(5 * 60)
        page.model.actions.reviewMerge()
        XCTAssertEqual(page.plan?.added, 2)
        XCTAssertEqual(page.join?.usesAllowRemote, false)

        // Another join begins with it on.
        try await cancelFromTheGroup(page)
        try await confirm(page)
        a.devices.syncPairing?.finish()
        try await add()
        try await pass(5 * 60)
        try await until("the next plan is ready") { page.plan != nil }
        XCTAssertEqual(page.join?.usesAllowRemote, true)
        page.model.joinActions.setAllowRemote(false)
        await page.merge()
        XCTAssertEqual(page.join?.stage, .joined)
        XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), .off)
    }

    private func cancelFromTheGroup(_ page: SyncTestPage) async throws {
        await page.model.cancelBegun()
        try await until("B has left") { page.values.state == .ended(.left) && page.join == nil }
        try await rest()
        // Before that it adds nobody. A wake while A fetches starts no fetch of its own, and here no time passes until the next.
        try await until("A fetches nothing") { await self.a.sync.running?.schedule?.isFetching == false }
        a.devices.screenDidUnlockOrWake()
        try await until("A has ended B's epoch") {
            let state = try await self.a.sync.withCoordinator { await $0.pass?.chain.state }
            return state.map { $0.members.count == 1 && $0.pendingLeaves.isEmpty } == true
        }
    }

    // MARK: Another plan

    /// "Something changed" stands only above a plan that the person was looking at. What was said of that one is gone.
    func testAPlanThatChanges() async throws {
        for isOpen in [false, true] {
            let page = isOpen ? try await reviewed() : try await planned()
            if isOpen {
                b.script.authenticationResults = [.cancelled]
                await page.merge()
                XCTAssertEqual(page.join?.feedback, .pairing(.authenticationCancelled))
            }
            try a.mac.create("SYNTHETIC-NEW")
            try await rotate()
            try await until("A has sent it") { await self.a.isIdle }
            try await pass(5 * 60)
            page.model.actions.reviewMerge()
            let changed = SyncMergePlanValues(added: 2, joining: 2)
            try await until("it is the next plan, open: \(isOpen)") { page.join == SyncJoinValues(stage: .plan(changed, isChanged: isOpen)) }

            // The library changes once more, and only the Merge finds that.
            try a.mac.create("SYNTHETIC-LATE")
            try await until("A has sent that too") { await self.a.isIdle }
            await page.merge()
            XCTAssertEqual(page.join, SyncJoinValues(stage: .plan(SyncMergePlanValues(added: 3, joining: 2), isChanged: true)))
            await page.merge()
            XCTAssertEqual(page.join, SyncJoinValues(stage: .joined))
        }
    }

    /// A scan brings another plan just before the press. That **Merge** was for the plan that was drawn, also if the next one
    /// looks the same, and the switch counts as it stands at the press.
    func testAMergeOfAnEarlierPlan() async throws {
        let page = try await reviewed(), prompts = b.prompts
        let changes: [(looksTheSame: Bool, make: () throws -> Void)] = [
            (false, { try self.a.mac.create("SYNTHETIC-NEW") }),
            (true, { try self.a.mac.change("SYNTHETIC-A", to: "synthetic-other") }),
        ]
        for change in changes {
            let drawn = page.model.joinActions, values = page.join, plan = try XCTUnwrap(page.model.currentPlan)
            try change.make()
            try await rotate()
            try await until("A has sent it") { await self.a.isIdle }
            try await pass(5 * 60)
            try await until("there is another plan") { page.model.currentPlan.map { $0 != plan } == true }
            let next = page.join
            XCTAssertEqual(next == values, change.looksTheSame)
            XCTAssertEqual(next, SyncJoinValues(stage: .plan(SyncMergePlanValues(added: 2, joining: 2), isChanged: true)))
            drawn.merge()
            await settle(b)
            XCTAssertEqual(page.join, next)
            XCTAssertEqual(b.prompts, prompts)
        }

        page.model.joinActions.setAllowRemote(false)
        page.model.joinActions.merge()
        page.model.joinActions.setAllowRemote(true)
        try await until("this Mac has joined") { page.join?.stage == .joined }
        XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), .off)
    }

    // MARK: What goes wrong

    /// The group's **Cancel** takes back the merge and nothing else, and nobody is asked. The sheet has the plan again.
    func testACancelWhileItMerges() async throws {
        for isOpen in [true, false] {
            let page = try await reviewed(), stage = page.join?.stage, hold = b.hold(.scanZone)
            page.model.joinActions.merge()
            await hold.reached()
            if !isOpen { await page.model.closeJoinSheet() }
            XCTAssertEqual(page.rows.last, row("Merging…", .cancel))
            await page.model.cancelBegun()
            try await until("the plan is there again") { page.join(self.ready) }
            XCTAssertEqual(page.join, isOpen ? SyncJoinValues(stage: try XCTUnwrap(stage)) : nil, "nothing went wrong")
            XCTAssertEqual(b.script.authenticationReasons, ["join a synced library", "merge this Mac's credentials"])
            XCTAssertNil(page.window.errorMessage)
            if !isOpen { page.model.actions.reviewMerge() }
            await page.merge()
            XCTAssertEqual(page.join, SyncJoinValues(stage: .joined))
        }
    }

    func testAMergeThatFails() async throws {
        let page = try await reviewed(), stage = try XCTUnwrap(page.join?.stage)
        b.mac.transport.failNext(.scanZone, with: .networkUnavailable)
        await page.merge()
        XCTAssertEqual(page.join?.feedback, .failed)
        XCTAssertEqual(page.join?.stage, stage)
        try await rest()
        XCTAssertEqual(page.join?.stop, .iCloud)
        XCTAssertTrue(page.join(ready, stop: .iCloud))
        try await pass(5 * 60)
        try await until("iCloud answers again") { page.join?.stop == nil }

        // It comes out otherwise than the plan has it. The person can try the next one, also in another sheet.
        var plan = try XCTUnwrap(join.plan)
        plan.arrivals = plan.arrivals.map { .init(item: $0.item, outcomes: [.collision]) }
        join.state = SyncJoinState(memberName: enrolled.memberName, step: .plan(plan, isChanged: false), obstacle: nil)
        await page.merge()
        try await until("there is a plan again") { page.join == SyncJoinValues(stage: stage, feedback: .failed) }
        await page.model.closeJoinSheet()
        XCTAssertTrue(page.join(ready), "it stops nothing")
        page.model.actions.reviewMerge()
        XCTAssertEqual(page.join, SyncJoinValues(stage: stage, feedback: .failed))
        await page.merge()
        XCTAssertEqual(page.join, SyncJoinValues(stage: .joined))
    }

    /// The vault's session can end before the window's. Then the page locks, and the plan waits.
    func testAMergeWithoutASession() async throws {
        let page = try await reviewed(), prompts = b.prompts
        b.mac.vault.endManagementSession()
        await page.merge()
        XCTAssertFalse(page.window.hasManagementSession)
        XCTAssertEqual(b.prompts, prompts)
        try await until("the sheet is closed") { page.join == nil }
        XCTAssertTrue(page.join(ready))
        XCTAssertNil(page.window.errorMessage)
    }

    /// The sheet says nothing of a plan that is gone.
    func testAPlanThatIsGone() async throws {
        let page = try await reviewed()
        b.mac.transport.failNext(.scanZone, with: .networkUnavailable)
        await page.merge()
        XCTAssertEqual(page.join?.feedback, .failed)
        server.deleteZone(Mac.libraryID)
        try await pass(5 * 60)
        try await until("the library is gone") { page.join == SyncJoinValues(stage: .waiting(.library), stop: .libraryGone) }
        XCTAssertTrue(page.join(.waiting(.library), stop: .libraryGone))
    }

    /// The Mac that added this one has not sent everything.
    func testChangesThatAreMissing() async throws {
        try await beginByHand()
        let page = try await open()
        try await addByHand()
        try await passUntil(page, .waiting(.library))
        try await pass(10 * 60)
        try await until("it says whose") { page.join(.waiting(.changes(from: "A"))) }
        XCTAssertEqual(page.rows.last, row("Changes from “A” haven't arrived.", .cancel))
        XCTAssertTrue(join.isWatched)
        insert(try await headOfA())
        try await passUntil(page, ready)
        XCTAssertFalse(join.isWatched)
    }

    // MARK: What the plan says

    private func values(_ change: (inout SyncMergePlan) -> Void) -> SyncMergePlanValues {
        var plan = SyncMergePlan(binding: Data(), digests: SyncMergeDigests(remote: Data(), local: Data()))
        change(&plan)
        return SyncMergePlanValues(plan)
    }

    func testTheValuesOfAPlan() {
        XCTAssertEqual(values { _ in }, SyncMergePlanValues())
        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let values = values {
            ($0.addedHere, $0.joining, $0.same, $0.decisionsEnding) = (5, 4, 3, 2)
            ($0.openConflicts, $0.removedMacChanges, $0.newerRecords) = (7, 8, 9)
            $0.renamed = [.init(from: "Old", to: "New")]
            $0.differing = [
                .init(name: "Both", settings: [.permission(here: .allowed, library: .ask), .expiry(date), .group("Group")]),
                .init(name: "Remote", settings: [.permission(here: .ask, library: .allowed), .group(nil)]),
            ]
            ($0.recycledHere, $0.restoredHere) = (["Both", "Gone"], ["Remote", "Back"])
            $0.notSynced = [.init(name: "Mapped", reason: .invalid, deniedMapping: "PATH"), .init(name: "Large", reason: .tooLarge, deniedMapping: nil)]
        }
        XCTAssertEqual([values.added, values.joining, values.same, values.undecidedCount], [5, 4, 3, 2])
        XCTAssertEqual(values.renamed, [.init(old: "Old", new: "New")])
        XCTAssertEqual(values.changed, [
            .init(name: "Both", settings: [.permission(on: .ask, off: .allowed), .expires(date), .group("Group"), .recycled]),
            .init(name: "Remote", settings: [.permission(on: .ask, off: .ask), .group(nil), .restored]),
            .init(name: "Gone", settings: [.recycled]), .init(name: "Back", settings: [.restored]),
        ], "one entry for each name")
        XCTAssertEqual(values.notSynced, [.init(name: "Mapped", reason: .invalid, deniedMapping: "PATH"), .init(name: "Large", reason: .tooLarge)])
        XCTAssertEqual(values.counts.last, "2 undecided changes will be lost.")
        XCTAssertEqual(SyncMergePlanValues(added: 1, undecidedCount: 1).counts,
                       ["1 credential will be added to this Mac.", "1 undecided change will be lost."])
    }
}
