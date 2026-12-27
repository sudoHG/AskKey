import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What becomes of the sheet for the recovery key when this Mac is removed, what the page knows late, and the words for what
/// went wrong.
extension SyncSettingsViewModelTests {
    /// The key that was on screen is worth nothing then, and the person may have written it down. Whatever had shown none closes.
    func testThisMacIsRemovedUnderTheKey() async throws {
        enum Step: CaseIterable { case question, offer, failed, shown, shownAfterRemoving }
        for step in Step.allCases {
            let (a, page, others) = try await openLibrary(["C", "D"], keyOf: step == .offer ? "C" : "D"), d = others[1], name = "\(step)"
            switch step {
            case .question: page.model.perform(.removeRecoveryKey)
            case .offer, .shownAfterRemoving:
                try await openRemove(page, others[0])
                answer(page, step == .offer ? nil : .replace)
                page.removing.remove()
            case .failed:
                a.log.onSend { $0.hasStatement ? .init(error: .networkUnavailable, isSaved: false) : nil }
                page.model.perform(.replaceRecoveryKey)
            case .shown: page.model.perform(.replaceRecoveryKey)
            }
            try await until("it is open: \(name)") {
                switch step {
                case .question: page.question == Self.removing
                case .offer: page.stage == .offer
                case .failed: page.stage == .failed(Self.offline)
                case .shown, .shownAfterRemoving: page.newKey != nil
                }
            }
            a.log.onSend(nil)
            a.mac.clock.advance(by: SyncTransportWait.standard)
            let flow = a.devices.syncRecoveryKeys?.open, compared = a.sync.onCompare
            defer { a.sync.onCompare = compared }
            if step == .shown {
                page.model.recoveryKeyActions.type(try XCTUnwrap(RecoveryKeyConfirmation.groups(of: page.newKey?.key.groupedText).last))
                XCTAssertEqual(page.newKey?.isConfirmed, true)
                // Done arrives as the removal is learned, before the sheet reacts.
                a.sync.onCompare = {
                    if a.state == .ended(.removed) { await page.model.confirmRecoveryKey() }
                    await compared?()
                }
            }
            try await d.coordinator.refresh()
            try await d.remove(SyncRemovalOrder(target: a.mac.admission, exposure: .replacedOrReset))
            try await wakeAfterFetch(a)
            try await until("A is told: \(name)") { page.values.state == .ended(.removed) }
            XCTAssertNil(a.sync.running, "nobody could say that the key is another one: \(name)")
            try await until("the flow ends: \(name)") { a.devices.syncRecoveryKeys?.open == nil }
            if step == .shown { XCTAssertEqual(flow?.phase, .ended(.closed), "the obsolete key was never confirmed") }
            await settle(a)
            XCTAssertNil(page.question, name)
            XCTAssertNil(page.remove, name)
            if step == .shown || step == .shownAfterRemoving {
                XCTAssertEqual(page.stage, .overtaken, name)
                await page.model.confirmRecoveryKey()
                page.model.joinLibrary()
                XCTAssertEqual(page.stage, .overtaken, "until the person has read it: \(name)")
                XCTAssertNil(page.model.joinValues, name)
                page.model.recoveryKeyActions.close()
            }
            XCTAssertNil(page.stage, name)
            XCTAssertNil(page.model.recoveryKeyStep, name)
            try await until("the group says who did it: \(name)") {
                if case .notice("“D” removed this Mac from sync.", _, _)? = page.rows.first { true } else { false }
            }
            XCTAssertNil(page.window.errorMessage, name)
        }
    }

    /// The Add is there before the page has read that the founding has left an offer. **Done** looks once more.
    func testAnOfferThatThePageHasNotRead() async throws {
        let (a, b) = try await pair(.founder), page = try await open(a), vault = a.mac.vault
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") && page.model.offersRecoveryKey }
        try await quiet(a, "nothing changes any more")
        let id = try XCTUnwrap(vault.syncBinding()?.id)
        func setOffer(_ isOffered: Bool) throws {
            try vault.writeSync(id) { tables, binding in
                var changed = binding
                changed.offersRecoveryKey = isOffered
                try tables.setState(.binding, changed.encoded())
            }
        }
        try setOffer(false)
        await page.model.readToTheEnd()
        XCTAssertFalse(page.model.offersRecoveryKey)
        try setOffer(true)
        page.model.addActions.close()
        page.model.addActions.close()
        XCTAssertNotNil(page.add)
        try await until("the sheet of the Add closes") { page.add == nil }
        XCTAssertEqual(page.stage, .offer)
        await settle(a)
        XCTAssertEqual(page.stage, .offer, "the second press did nothing")
    }

    func testDoneDoesNotReopenAnOfferAfterThePageCloses() async throws {
        let (a, b) = try await pair(.founder), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") && page.model.offersRecoveryKey }
        page.model.addActions.close()
        page.model.pageClosed()
        await settle(a)
        page.model.pageOpened(in: page.window)
        await page.model.readToTheEnd()
        XCTAssertEqual(page.keyRow?.buttons, ["Later", "Create…"])
        XCTAssertNil(page.stage, "only the row offers a key on the next visit")
    }

    /// Everything was fetched, but what is stored of the chain does not open here.
    func testAChainThatDoesNotOpenSaysNothingOfAKey() async throws {
        let (a, page) = try await openWithoutKey()
        page.model.perform(.createRecoveryKey)
        try await save(page)
        page.model.pageClosed()
        try a.mac.execute("UPDATE sync_chain SET sealed = x'00'")
        try await relaunch(a)
        let later = try await open(a)
        try await until("it is fetched") { a.status?.hasFetched == true && a.status?.fetchFailure == nil }
        await settle(a)
        XCTAssertEqual(a.status?.followsChain, false)
        XCTAssertEqual(later.key, .unknown)
        XCTAssertNil(later.keyRow)
    }

    func testWhyAFlowDidNotGetThrough() {
        let offline = Self.offline
        let cases: [(any Error, SyncFailure?)] = [
            (SyncCoordinatorError.needsNewerVersion, .stopped(.needsNewerVersion)), (SyncRecoveryKeyRefusal.needsNewerVersion, .stopped(.needsNewerVersion)),
            (SyncTransportError.notResponding, .stopped(.notResponding)), (SyncTransportError.quotaExceeded, .stopped(.storageFull)),
            (SyncTransportError.zoneMissing, .stopped(.libraryGone)), (SyncUnavailable(state: .waiting(.accountChanged)), .stopped(.otherAccount)),
            (SyncUnavailable(state: .waiting(.noAccount)), .refused(.device(.accountUnavailable(.noAccount)))),
            (SyncUnavailable(state: .waiting(.restricted)), .refused(.device(.accountUnavailable(.restricted)))),
            (SyncTransportError.networkUnavailable, offline), (SyncTransportError.timedOut, offline),
            (SyncTransportError.rateLimited(retryAfter: 3), offline), (SyncTransportError.accountUnavailable, offline),
            (SyncCoordinatorError.notApplied, .stopped(.iCloud)), (SyncCounterError.noCompleteFetch, .stopped(.iCloud)),
            (SyncUnavailable(state: .unreadable), .refused(.unreadable)), (SyncStorageError.writerMarkRegression, .refused(.unreadable)),
            (SyncStorageError.rowRefused(table: "sync_chain"), .refused(.unreadable)), (SyncStorageError.keychainValueRefused, .refused(.unreadable)),
            (DeviceIdentityError.authenticationCancelled, .authenticationCancelled), (DeviceIdentityError.authenticationFailed, .authenticationFailed),
            (SyncCoordinatorError.forkOpen, nil), (SyncRecoveryKeyRefusal.frozen, nil),
            (SyncRecoveryKeyRefusal.envelopeMissing, .other), (SyncCoordinatorError.changeNoLongerApplies, .other), (SyncTransportError.other, .other),
            (SyncUnavailable(state: .noLibrary), .other), (CocoaError(.fileNoSuchFile), .other), (VaultError.managementAuthenticationRequired, .other),
        ]
        for (error, failure) in cases { XCTAssertEqual(SyncFailure(error), failure, "\(error)") }

        let removals: [(SyncRemovalObstacle, SyncFailure?)] = [
            (.forkOpen, nil), (.notMember, nil), (.needsNewerVersion, .stopped(.needsNewerVersion)),
            (.unavailable(.waiting(.accountChanged)), .stopped(.otherAccount)), (.failed(.quotaExceeded), .stopped(.storageFull)),
            (.failed(.networkUnavailable), offline), (.failed(.other), .other),
        ]
        for (obstacle, failure) in removals { XCTAssertEqual(SyncFailure(obstacle), failure, "\(obstacle)") }

        let leaves: [(SyncLeaveObstacle, SyncFailure?)] = [
            (.forkOpen, nil), (.cannotGoOn(.frozen), nil), (.notFetched, .stopped(.iCloud)), (.cannotGoOn(.otherAccount), .stopped(.otherAccount)),
            (.cannotGoOn(.noAccount), .refused(.device(.accountUnavailable(.noAccount)))), (.cannotGoOn(.storageFull), .stopped(.storageFull)),
            (.cannotGoOn(.needsNewerVersion), .stopped(.needsNewerVersion)), (.cannotGoOn(.libraryGone), .stopped(.libraryGone)),
            (.cannotGoOn(.counterMarkRefused), .refused(.unreadable)), (.cannotGoOn(.unreadable), .refused(.unreadable)),
            (.unavailable(.waiting(.accountChanged)), .stopped(.otherAccount)), (.headNotSaved, .other),
            (.failed(.notResponding), .stopped(.notResponding)), (.failed(.timedOut), offline),
        ]
        for (obstacle, failure) in leaves { XCTAssertEqual(SyncFailure(obstacle), failure, "\(obstacle)") }
    }
}
