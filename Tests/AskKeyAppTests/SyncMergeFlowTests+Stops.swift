import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What ends a Merge before its commit, and a stop of the App anywhere from the plan to the member's first send.
extension SyncMergeFlowTests {
    // MARK: The session

    /// The scan may take longer than the time after which an idle session ends. The Merge keeps it open for as long as it runs.
    func testAScanLongerThanTheIdleLimit() async throws {
        try await beginPlanning()
        let policy = SessionPolicy()
        var isExpired = false
        let (merge, hold) = await beginMerge()
        XCTAssertTrue(SessionPolicy.isIdleExpiryHeld)
        policy.renew(timeout: 0.01) {
            isExpired = true
            self.b.mac.vault.endManagementSession()
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(isExpired)
        await hold.release()
        try await merge.value
        assertItHasJoined()
        try await until("the limit counts again") { isExpired }
    }

    /// The Vault has a limit of its own, which the Merge moves once a second.
    func testAScanLongerThanTheVaultsIdleLimit() async throws {
        try await beginPlanning()
        await b.quit()
        await b.launch(automaticPolling: true)
        try await rest()
        let (merge, hold) = await beginMerge()
        for _ in 0..<2 {
            b.mac.vaultLead.withLock { $0 += Vault.managementSessionIdleLimit - 30 }
            let looks = looks
            // The first wait that ends may have begun after an earlier look, and the second one follows the next.
            try await until("the Merge has looked at the session") {
                b.script.pollSleep.pass()
                return self.looks >= looks + 2
            }
        }
        await hold.release()
        try await merge.value
        assertItHasJoined()
    }

    /// How often the Merge has waited for its next look at the session.
    private var looks: Int { b.script.pollSleep.elapsed.count { $0 == DeviceCoordinator.pairingPollInterval } }

    /// The person locks the management session or closes its window during the scan. Nothing is written, and the plan waits for
    /// the next Merge.
    func testASessionThatEndsDuringTheScan() async throws {
        for isLocked in [true, false] {
            try await beginPlanning()
            await b.quit()
            await b.launch(automaticPolling: true)
            try await rest()
            try assertItIsPlanned()
            let hold = b.hold(.scanZone), merge = Task { try await self.join.merge(allowRemote: true) }
            await hold.reached()
            b.script.managementActive = false
            if isLocked { b.mac.vault.endManagementSession() }
            // Once a second.
            try await until("the Merge has ended") {
                b.script.pollSleep.pass()
                return join.state?.step != .merging
            }
            try await merge.value
            try assertItIsPlanned(nil, "locked: \(isLocked)")
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
            b.script.managementActive = true
            if isLocked { try manage() }
            try await self.merge("locked: \(isLocked)")
        }
    }

    // MARK: Stops

    /// Where the App ends, from the prompt to the member's first send.
    private enum Stop: CaseIterable {
        case prompt, scanRequest, scanReply, commit, fetchRequest, fetchReply, sendRequest, sendReply

        var hold: (InMemorySyncTransport.Call, InMemorySyncTransport.Hold.Point)? {
            switch self {
            case .prompt, .commit: nil
            case .scanRequest: (.scanZone, .request)
            case .scanReply: (.scanZone, .reply)
            case .fetchRequest: (.fetch, .request)
            case .fetchReply: (.fetch, .reply)
            case .sendRequest: (.send, .request)
            case .sendReply: (.send, .reply)
            }
        }
        var isBeforeTheCommit: Bool { [.prompt, .scanRequest, .scanReply].contains(self) }
    }

    /// After a relaunch either nothing has changed, and the same plan is there without a remark, or B is a member. Then every
    /// credential arrives once.
    func testAStopAnywhere() async throws {
        for stop in Stop.allCases {
            let name = "\(stop)"
            try await beginPlanning()
            let plan = join.plan, hold = stop.hold.map { b.hold($0, at: $1) }
            if stop == .prompt { b.script.duringAuthentication = { await self.quit() } }
            let merge = Task { try await self.join.merge(allowRemote: true) }
            if let hold {
                await hold.reached()
                await quit()
            }
            _ = await merge.result
            if stop == .commit { await quit() }
            b.script.duringAuthentication = nil
            XCTAssertEqual(try b.mac.vault.syncBinding()?.isMember, !stop.isBeforeTheCommit, name)

            await b.launch()
            if stop.isBeforeTheCommit {
                try await rest()
                try assertItIsPlanned(nil, name)
                XCTAssertEqual(join.plan, plan, name)
            }
            try manage()
            if stop.isBeforeTheCommit { try await self.merge(name) }
            assertItIsMember(name)
            try await until("it syncs: \(name)") { b.isRunning }
            try await assertBothShow(Self.shows("SYNTHETIC-A"), name)
            XCTAssertEqual(server.records(in: Mac.libraryID).count { $0.name.hasPrefix("i_") }, 3, name)
        }
    }

    /// The person learns that it has joined also if the device services close meanwhile.
    func testTheServicesCloseAfterTheMerge() async throws {
        try await beginPlanning()
        try await merge()
        b.devices.stopServices()
        try await rest()
        assertItHasJoined()
        join.dismiss()
        XCTAssertNil(join.state)
    }

    // MARK: Cancel

    /// While it merges, a cancel takes back the Merge and nothing else. Nobody is asked, and the plan is there again.
    func testACancelOfTheMerge() async throws {
        for isAsking in [true, false] {
            try await beginPlanning()
            let plan = join.plan
            if isAsking {
                var cancel: Task<Void, any Error>?
                defer { b.script.duringAuthentication = nil }
                b.script.duringAuthentication = {
                    cancel = Task { try await self.join.cancel() }
                    try? await Task.sleep(for: .seconds(2))
                    XCTAssertTrue(Task.isCancelled, "the system prompt closes too")
                }
                try await join.merge(allowRemote: true)
                try await cancel?.value
            } else {
                let (merge, _) = await beginMerge()
                try await join.cancel()
                try await merge.value
            }
            XCTAssertEqual(join.state?.step, plan.map { .plan($0, isChanged: false) })
            try await pass(Self.hour)
            try assertItIsPlanned()
            XCTAssertEqual(join.plan, plan)
            XCTAssertEqual(b.script.authenticationReasons, ["join a synced library", "merge this Mac's credentials"])
            XCTAssertNil(try stored?.consentEnds)
            XCTAssertFalse(SessionPolicy.isIdleExpiryHeld)
            try await merge()
            try await assertBothShow(Self.shows("SYNTHETIC-A"))
        }
    }

    /// Cancellation counts both when the permit is made and when the transaction is about to begin.
    func testACancelBeforeTheMergeCommitIsChecked() async throws {
        try await beginPlanning()
        let plan = try XCTUnwrap(join.plan), coordinator = try XCTUnwrap(b.sync.running?.coordinator)
        let keys = b.mac.library.keys
        for duringMerge in [false, true] {
            let session = try b.mac.vault.authorizeSyncMerge(using: .accepted), saved = Flag()
            defer { keys.afterDeviceSave = nil }
            // Allow from other Macs is saved between the two checks.
            keys.afterDeviceSave = { if $0 == .syncAllowRemote { _ = saved.raise() } }
            await assertThrows(SyncTransportError.stalePermit) {
                try await coordinator.merge(plan, allowRemote: true, in: session) { duringMerge && !saved.isRaised }
            }
            XCTAssertEqual(saved.isRaised, duringMerge)
            try assertItIsPlanned()
            XCTAssertEqual(try stored?.enrollment.state, .pendingMerge)
            XCTAssertEqual(join.plan, plan)
        }
    }

    /// The commit has begun, and nothing takes it back.
    func testACancelAfterTheCommitHasBegun() async throws {
        try await beginPlanning()
        let (merge, hold) = await beginMerge(), running = try XCTUnwrap(join.merging)
        let begins = expectation(description: "the transaction has changed a credential")
        let hook = SyncMergeHook {
            running.isOver.withLock { $0 = true }
            begins.fulfill()
        }
        try b.mac.vault.store.db.add(transactionObserver: hook, extent: .databaseLifetime)
        await hold.release()
        try await merge.value
        await fulfillment(of: [begins], timeout: 0)
        assertItHasJoined()
    }

    /// While the library is read, a cancel is that of the join, and so it is on the plan (`testACancelOfAnAddThatIsThere`).
    /// It leaves no plan behind.
    func testACancelWhileTheLibraryIsRead() async throws {
        for isPlanned in [false, true] {
            try await beginByHand()
            let add = try await addByHand()
            if isPlanned { insert(try await headOfA()) }
            try await pass(5 * 60)
            if isPlanned { try assertItIsPlanned() } else { try assertItIs(.reading) }
            b.mac.transport.failNext(.fetchRecords, with: .networkUnavailable)
            try await join.cancel()
            try await rest()
            try assertItIs(.leaving, .failed(.networkUnavailable))
            XCTAssertNil(try b.mac.vault.syncMergeDigests())
            let count = scans
            insert(try await headOfA(Self.headCounter + 1))
            try await pass(5 * 60)
            XCTAssertEqual(scans, count + 1, "the Leave's own")
            try await assertItEnded(.left)
            try await a.mac.coordinator.refresh()
            let isListed = try await a.mac.pass.chain.state.isMember(add.digest)
            XCTAssertFalse(isListed)
        }
    }
}
