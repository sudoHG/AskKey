import AskKeyBroker
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What changes between the plan that the person sees and the commit (credential-sync spec → Joining and the merge plan,
/// *committing*). B commits that plan or nothing, and shows the next one.
extension SyncMergeFlowTests {
    /// An agent's change of B's own credential, which the person has approved.
    private func agentWrite(_ value: String) throws {
        let vault = b.mac.vault
        let request = AgentTextWriteRequest(operationID: UUID().uuidString, action: .modify(name: "SYNTHETIC-OWN", value: value))
        guard case .submitted(let ticket) = try vault.requestAgentTextWrite(request) else { return XCTFail("it is not submitted") }
        _ = try vault.approvalRequests.decide(requestID: ticket.requestID, capability: ticket.capability, decision: .once)
        _ = try vault.commitAgentTextWrite(request, requestID: ticket.requestID, capability: ticket.capability)
    }

    /// The Merge has ended without a commit, and there is another plan, which says so. The next Merge asks again, and joins.
    private func assertItIsPlannedAgain(_ message: String, _ body: () async throws -> Void, line: UInt = #line) async throws {
        let shown = join.plan, prompts = b.prompts, scans = scans
        try await body()
        XCTAssertNotEqual(join.plan, shown, message, line: line)
        try assertItIsPlanned(nil, message, isChanged: true, line: line)
        XCTAssertEqual(self.scans, scans + 1, "\(message): the new plan is of the same scan", line: line)
        try await pass(Self.hour, line: line)
        try assertItIsPlanned(nil, message, isChanged: true, line: line)
        try await merge(message, line: line)
        XCTAssertEqual(b.prompts, prompts + 2, message, line: line)
    }

    // MARK: Here

    /// B's own credentials change after the plan, by the person or an agent, up to the commit.
    func testAChangeHere() async throws {
        let changes: [(String, @MainActor () throws -> Void)] = [
            ("an edit", { try self.b.mac.change("SYNTHETIC-OWN", to: "synthetic-edit") }), ("an agent's", { try self.agentWrite("synthetic-edit") })
        ]
        for (name, change) in changes {
            for isLate in [false, true] {
                let name = "\(name), in the scan: \(isLate)"
                try await beginPlanning()
                try await assertItIsPlannedAgain(name) {
                    if isLate {
                        let (merge, hold) = await beginMerge()
                        try change()
                        await hold.release()
                        try await merge.value
                    } else {
                        try change()
                        try await join.merge(allowRemote: true)
                    }
                    try keepLibrary()
                }
                try await assertBothShow(["SYNTHETIC-A = synthetic-value, ask", "SYNTHETIC-OWN = synthetic-edit, ask",
                                          "SYNTHETIC-RECYCLED = synthetic-value, ask (deleted)"], name)
            }
        }
    }

    // MARK: In the library

    /// What the new scan brings is another library than the one that the person has read about.
    func testAChangeInTheLibrary() async throws {
        let changes: [(name: String, shows: [String], make: @MainActor () async throws -> Void)] = [
            ("a new credential", Self.shows("SYNTHETIC-A", "SYNTHETIC-B", "SYNTHETIC-NEW"), { try self.a.mac.create("SYNTHETIC-NEW") }),
            ("another version", Self.own + ["SYNTHETIC-A = synthetic-edit, ask", "SYNTHETIC-B = synthetic-value, ask"],
             { try self.a.mac.change("SYNTHETIC-A", to: "synthetic-edit") }),
            ("a deletion", Self.shows("SYNTHETIC-B"), { try self.a.mac.delete("SYNTHETIC-A") }),
            ("another member", Self.shows("SYNTHETIC-A", "SYNTHETIC-B"), { _ = try await self.member("C") })
        ]
        for (name, shows, make) in changes {
            try await beginPlanning(["SYNTHETIC-A", "SYNTHETIC-B"])
            try await make()
            try await until("A has sent it: \(name)") { await a.isIdle }
            try await assertItIsPlannedAgain(name) { try await join.merge(allowRemote: true) }
            try await assertBothShow(shows, name)
        }
    }

    /// The final head of a Mac that has left arrives, and what it wrote counts. No record of a credential has changed.
    func testAFinalHeadThatArrives() async throws {
        let c = try await beginByHand(others: ["C"])[0]
        try c.create("SYNTHETIC-C")
        try await sync(c)
        try await addByHand()
        let head = try await headOfA(), final = try await c.coordinator.saveHead(), record = try record(.head(final.headID))
        try await c.leave(naming: final)
        insert(head)
        server.deleteRecord(named: record.name, in: Mac.libraryID)
        try await pass(5 * 60)
        try assertItIsPlanned()
        XCTAssertEqual(join.plan?.addedHere, 1)
        insert(record)
        try await assertItIsPlannedAgain("the final head") {
            try await join.merge(allowRemote: true)
            XCTAssertEqual(join.plan?.addedHere, 2)
        }
    }

    /// While the system asks, B neither scans nor plans, whatever arrives. What it compares is the plan that was on screen
    /// when the person confirmed.
    func testAChangeUnderThePrompt() async throws {
        try await beginPlanning()
        try await assertItIsPlannedAgain("a new version and a new statement") {
            let count = scans, requests = requests
            b.script.duringAuthentication = {
                XCTAssertEqual(self.join.state?.step, .merging)
                do {
                    try self.a.mac.create("SYNTHETIC-NEW")
                    try await self.rotate()
                    try await self.until("A has sent it") { await self.a.isIdle }
                    self.join.isWatched = true
                    try await self.pass(Self.hour)
                } catch { XCTFail("\(error)") }
                XCTAssertEqual([self.scans, self.requests], [count, requests])
            }
            try await join.merge(allowRemote: true)
            b.script.duringAuthentication = nil
            join.isWatched = false
        }
        try await assertBothShow(Self.shows("SYNTHETIC-A", "SYNTHETIC-NEW"))
    }

    /// What comes after that scan is not in the merge. The first fetch of the member brings it.
    func testAChangeAfterTheScan() async throws {
        try await beginPlanning()
        let (merge, hold) = await beginMerge()
        try a.mac.create("SYNTHETIC-NEW")
        try a.mac.change("SYNTHETIC-A", to: "synthetic-edit")
        try await until("A has sent it") { await a.isIdle }
        await hold.release()
        try await merge.value
        assertItHasJoined()
        try await until("the first fetch has brought it") {
            try b.mac.credentials.contains("SYNTHETIC-NEW = synthetic-value, ask") && b.mac.credentials.contains("SYNTHETIC-A = synthetic-edit, ask")
        }
        try await assertBothShow(Self.own + ["SYNTHETIC-A = synthetic-edit, ask", "SYNTHETIC-NEW = synthetic-value, ask"])
    }

    // MARK: While nobody merges

    /// A new statement brings another plan. The person is told only if they were looking at the one before.
    func testAnotherPlanOnScreen() async throws {
        for isWatched in [false, true] {
            try await beginPlanning()
            join.isWatched = isWatched
            let shown = join.plan
            try a.mac.create("SYNTHETIC-NEW")
            try await rotate()
            try await until("A has sent it") { await a.isIdle }
            try await pass(5 * 60)
            XCTAssertNotEqual(join.plan, shown)
            try assertItIsPlanned(nil, "watched: \(isWatched)", isChanged: isWatched)
            join.isWatched = false
            try await relaunch()
            try assertItIsPlanned(nil, "nobody remembers it after a launch")
            try manage()
            try await merge()
        }
    }

    /// An edit on another Mac moves no tip, so B finds it only when it scans. It does if the person opens a plan that is more
    /// than an hour old.
    func testAPlanThatIsOld() async throws {
        for (age, isAnew) in [(Self.hour - 1, false), (Self.hour, true)] {
            try await beginPlanning()
            try a.mac.create("SYNTHETIC-NEW")
            try await until("A has sent it") { await a.isIdle }
            await a.quit()
            let count = scans
            try await pass(age)
            XCTAssertEqual(scans, count, "nobody looks")
            join.isWatched = true
            try await rest()
            XCTAssertEqual(scans, count + (isAnew ? 1 : 0), "\(age)")
            XCTAssertEqual(join.plan?.addedHere, isAnew ? 2 : 1, "\(age)")
            try await pass(Self.hour)
            XCTAssertEqual(scans, count + (isAnew ? 1 : 0), "once each time that it is opened")
            join.isWatched = false
        }
    }

    // MARK: A Merge that fails

    /// Nothing was written, and the same plan is there for another try.
    func testAMergeThatDoesNotGetThrough() async throws {
        try await beginPlanning()
        let plan = join.plan
        b.script.managementActive = false
        await assertThrows(VaultError.managementAuthenticationRequired) { try await self.join.merge(allowRemote: true) }
        b.script.managementActive = true
        b.script.authenticationResults = [.cancelled, .failed]
        await assertThrows(DeviceIdentityError.authenticationCancelled) { try await self.join.merge(allowRemote: true) }
        await assertThrows(DeviceIdentityError.authenticationFailed) { try await self.join.merge(allowRemote: true) }
        b.mac.transport.failNext(.scanZone, with: .networkUnavailable)
        await assertThrows(SyncTransportError.networkUnavailable) { try await self.join.merge(allowRemote: true) }
        try await rest()
        try assertItIsPlanned(.failed(.networkUnavailable))
        XCTAssertEqual(join.plan, plan)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
        b.mac.clock.advance(by: 60)
        let item = try a.mac.item("SYNTHETIC-A")
        try b.mac.fail(item)
        do {
            try await join.merge(allowRemote: true)
            XCTFail("its row cannot be written")
        } catch {}
        try await rest()
        try assertItIsPlanned()
        XCTAssertEqual(join.plan, plan)
        try b.mac.repair(item)
        try await merge()
    }

    /// A record comes out otherwise than the plan has it, which no other try with the same plan gets over. So B plans anew,
    /// and says that it has failed. It does not wait with that, though the scan before has failed too.
    func testAnOutcomeThatIsNotThePlans() async throws {
        try await beginPlanning()
        var tip = try record(.tip)
        tip.body = Data("synthetic".utf8)
        insert(tip)
        b.mac.transport.failNext(.scanZone, with: .other)
        try await pass(5 * 60)
        try assertItIsPlanned(.failed(.other))
        let count = scans
        // Nothing makes the Vault plan it wrong, so the test does.
        var plan = try XCTUnwrap(join.plan)
        plan.arrivals = plan.arrivals.map { .init(item: $0.item, outcomes: [.collision]) }
        join.state = SyncJoinState(memberName: enrolled.memberName, step: .plan(plan, isChanged: false), obstacle: nil)
        try await join.merge(allowRemote: true)
        try await rest()
        XCTAssertEqual(scans, count + 2, "the Merge's scan, and the next plan's")
        try assertItIsPlanned(.mergeFailed)
        try await merge()
        try await assertBothShow(Self.shows("SYNTHETIC-A"))
    }
}
