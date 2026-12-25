import AppKit
import AskKeyDevicesTestSupport
import AskKeyTestSupport
import GRDB
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Settings → Devices → Sync on one Mac, over its real services: the page's window, and a pasteboard of its own.
@MainActor
final class SyncTestPage {
    let mac: SyncServicesMac
    let window: VaultViewModel
    let model: SyncSettingsViewModel
    let pasteboard = NSPasteboard(name: .init("AskKeyTests.\(UUID().uuidString)"))
    /// The answers to the window's own prompts, in order. Afterwards each one succeeds.
    var answers: [ManagementAuthenticationResult] = []
    private(set) var reasons: [String] = []
    var duringPrompt: (() async -> Void)?

    init(_ mac: SyncServicesMac) throws {
        self.mac = mac
        let vault = mac.mac.vault, defaults = try XCTUnwrap(UserDefaults(suiteName: "AskKeyTests.\(UUID().uuidString)"))
        var prompt: (String) async -> ManagementAuthenticationResult = { _ in .cancelled }
        window = VaultViewModel(
            runtimeFileCleanupFailures: { false }, accessRecords: .empty, eraseLocalLibrary: { _, _, _ in },
            authenticateDeviceOwner: { await prompt($0.reasonKey) }, preferences: AppPreferences(defaults: defaults),
            loginItem: LoginItemController(isEnabled: { true }, setEnabled: { _ in }),
            agentAccessPolicyOperations: AgentAccessPolicyTestState().operations,
            credentialMutations: .readOnly { (try vault.listTextCredentials(), try vault.listRecycledTextCredentials(), [], false) })
        (window.isLocked, window.hasManagementSession) = (false, true)
        model = try XCTUnwrap(SyncSettingsViewModel(DevicesSettingsModel(coordinator: mac.devices),
                                                    clipboard: ClipboardController(pasteboard: pasteboard)))
        prompt = { [weak self] in await self?.answer($0) ?? .cancelled }
        window.reloadCredentials()
        // The window's preferences have chosen the system's.
        AppLanguage.current = "en"
    }

    private func answer(_ reason: String) async -> ManagementAuthenticationResult {
        reasons.append(reason)
        await duringPrompt?()
        return answers.isEmpty ? .authenticated(.allow) : answers.removeFirst()
    }

    var values: SyncSettingsValues { model.values(in: window) }
    var rows: [SyncSettingsPresentation.Row] { SyncSettingsPresentation(values).rows }
    var add: SyncAddValues? { model.addValues }
    var phase: SyncEnrollmentPhase? { if case .pairing(let phase)? = add?.stage { phase } else { nil } }
    var clipboard: String? { pasteboard.string(forType: .string) }
    var names: [String] { values.admissions.map(\.name) }
}

/// The model behind the sync group and **Add a Mac to Sync** (credential-sync spec → Mac App and copy). Synthetic values only.
final class SyncSettingsViewModelTests: SyncEnrollmentMemberTestCase {
    private let previousLanguage = AppLanguage.current
    private var pages: [SyncTestPage] = []

    override func tearDown() async throws {
        for page in pages { page.model.pageClosed() }
        pages = []
        try await super.tearDown()
        AppLanguage.current = previousLanguage
    }

    /// Opens the page, and waits for its first read.
    private func open(_ a: SyncServicesMac, line: UInt = #line) async throws -> SyncTestPage {
        let page = try SyncTestPage(a)
        pages.append(page)
        page.model.pageOpened(in: page.window)
        try await until("the page has read", line: line) { page.values.state != .undetermined }
        return page
    }

    /// The sheet shows a link, from its button on.
    private func showLink(_ page: SyncTestPage, line: UInt = #line) async throws -> SyncEnrollmentLink {
        page.model.actions.addMac()
        try await until("the link is there", line: line) { if case .showingLink = page.phase { true } else { false } }
        guard case .showingLink(let link)? = page.phase else { throw CancellationError() }
        return link
    }

    /// B confirms with the code that A shows by now.
    private func confirm(_ pairing: SyncTestEnrollment, _ page: SyncTestPage) async throws -> SyncEnrollmentResult {
        guard case .showingMemberCode(let code, _)? = page.phase else { throw DeviceMessengerError.notAwaitingConfirmation }
        return try await pairing.finish(with: code)
    }

    // MARK: The whole way

    func testAMacIsAddedFromTheButtonToTheEnd() async throws {
        for side in Side.allCases {
            let (a, b) = try await pair(side), page = try await open(a), name = side.rawValue, founds = side == .founder
            XCTAssertNil(page.add, name)
            XCTAssertEqual(page.names, founds ? [] : ["A"], name)
            page.model.actions.addMac()
            let link = try await showLink(page)
            XCTAssertEqual(page.add, SyncAddValues(stage: .pairing(.showingLink(link)), founds: founds), "a second press did nothing: \(name)")
            XCTAssertTrue(page.values.isPairing, name)

            page.model.copy(link)
            XCTAssertEqual(page.clipboard, link.text, name)
            let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing)), code = try await pairing.exchangeToCodes()
            try await until("the link is gone, and its copy: \(name)") { page.clipboard == nil }
            guard case .enteringJoinerCode(let peer, _)? = page.phase else { return XCTFail(name) }
            XCTAssertEqual(peer.displayName, "B", name)
            await page.model.enter("12")
            XCTAssertEqual(page.add?.feedback, .pairing(.invalidCodeFormat), name)
            await page.model.enter(code.value == 0 ? "000001" : "000000")
            XCTAssertEqual(page.add?.feedback, .pairing(.wrongCode(attemptsRemaining: 2)), name)
            await page.model.enter(code.formatted)
            XCTAssertEqual(page.add, SyncAddValues(stage: .pairing(.consent(peer: peer)), founds: founds), name)

            a.script.authenticationResults = [.cancelled, .failed]
            a.script.duringAuthentication = {
                XCTAssertEqual(page.add?.feedback, .authenticating, name)
                await page.model.consent(allowRemote: true)
            }
            await page.model.consent(allowRemote: founds ? false : nil)
            XCTAssertEqual(page.add?.feedback, .pairing(.authenticationCancelled), name)
            await page.model.consent(allowRemote: founds ? false : nil)
            XCTAssertEqual(page.add?.feedback, .pairing(.authenticationFailed), name)
            await page.model.consent(allowRemote: founds ? false : nil)
            XCTAssertEqual(a.prompts, 3, "one press, one prompt: \(name)")
            XCTAssertNil(page.add?.feedback, name)

            // What the founder has is still on its way when the Add is there.
            a.log.onSend { $0.hasItem ? .init(error: .other, isSaved: false) : nil }
            let result = try await confirm(pairing, page)
            await a.enrollment.pairing?.tick()
            if founds {
                try await until("the upload waits") { page.add?.stage == .adding(mac: "B", upload: SyncUpload(confirmed: 0, total: 1)) }
                a.log.onSend(nil)
                a.devices.screenDidUnlockOrWake()
            }
            try await until("it says so: \(name)") { page.add?.stage == .added(mac: "B") }
            a.log.onSend(nil)
            // What changes later is no part of it.
            _ = try a.mac.vault.createTextCredential(.init(name: "SYNTHETIC-LATER", value: "synthetic-value"), using: .allow)
            a.devices.screenDidUnlockOrWake()
            await settle(a)
            XCTAssertEqual(page.add?.stage, .added(mac: "B"), name)
            page.model.addActions.close()
            XCTAssertNil(page.add, name)
            XCTAssertEqual(a.enrollment.state, .idle, name)
            try await until("the list has it: \(name)") { page.names == [founds ? "Synthetic Mac" : "A", "B"] && !page.values.isPairing }
            XCTAssertEqual(try a.mac.vault.syncAllowRemote(libraryID: result.libraryID).isOn, !founds, name)
            XCTAssertEqual(page.values.allowRemote?.isOn, !founds, name)
            XCTAssertEqual(page.values.behind.count, 1, name)
        }
    }

    /// Nothing waits for a credential that goes nowhere by itself.
    func testAFounderWithACredentialThatCannotSyncReachesTheEnd() async throws {
        let (a, b) = try await pair(.founder), page = try await open(a)
        _ = try await showLink(page)
        a.log.onSend { $0.hasItem ? .init(error: .tooLarge, isSaved: false) : nil }
        _ = try await confirmTheOpenOne(a, b)
        try await take(a)
        try await until("it is added") { page.add?.stage == .added(mac: "B") }
        page.window.reloadCredentials()
        try await until("the group names it") {
            page.rows.contains { if case .notSynced(let lists) = $0 { lists.map(\.names) == [["SYNTHETIC-A"]] } else { false } }
        }
    }

    // MARK: The sheet

    func testASheetThatIsClosedEndsItsPairing() async throws {
        let (a, _) = try await pair(.member), page = try await open(a)
        let first = try await showLink(page)
        page.model.copy(first)
        page.model.addActions.cancel()
        try await until("it is over") { page.add == nil && a.enrollment.state == .idle }
        XCTAssertNil(page.clipboard)
        XCTAssertNil(a.devices.syncPairing)

        // Another one, in a new sheet and then in the same.
        let second = try await showLink(page)
        XCTAssertNotEqual(second, first)
        page.model.addActions.renew()
        page.model.addActions.renew()
        try await until("there is another link") { page.phase.map { $0 != .showingLink(second) } ?? false }
        XCTAssertNotNil(page.add)
        page.pasteboard.clearContents()
        page.pasteboard.setString("another app's", forType: .string)

        // The management session ends, and so do the sheet and the pairing.
        page.window.hasManagementSession = false
        try await until("the sheet is closed") { page.add == nil && a.devices.syncPairing == nil }
        XCTAssertEqual(page.clipboard, "another app's")
        page.window.hasManagementSession = true
        page.model.pageClosed()
        page.model.pageOpened(in: page.window)
        await settle(a)
        XCTAssertNil(page.add)
        XCTAssertEqual(a.enrollment.state, .idle)

        // So do they with the page.
        _ = try await showLink(page)
        page.model.pageClosed()
        try await until("nothing is open") { a.devices.syncPairing == nil }
        XCTAssertNil(page.add)
    }

    func testAnExpiredLinkOffersAnother() async throws {
        let (a, b) = try await pair(.member), page = try await open(a), link = try await showLink(page)
        a.mac.clock.advance(by: link.qrExpiry.timeIntervalSince(a.mac.clock.now()) + DeviceCoordinator.sessionExtension + 1)
        await a.enrollment.pairing?.tick()
        XCTAssertEqual(page.add?.stage, .linkExpired)
        page.model.addActions.renew()
        try await until("there is another link") { if case .showingLink(let other)? = page.phase { other != link } else { false } }
        await page.model.cancelAdd()

        // Once a Mac has answered, another link would be another pairing.
        b.mac.clock.advance(by: a.mac.clock.now().timeIntervalSince(b.mac.clock.now()))
        _ = try await showLink(page)
        let pairing = try await SyncTestEnrollment(a, b, memberSide: XCTUnwrap(a.enrollment.pairing))
        _ = try await pairing.exchangeToCodes()
        try await until("the code is asked for") { if case .enteringJoinerCode? = page.phase { true } else { false } }
        a.mac.clock.advance(by: 3_600)
        await a.enrollment.pairing?.tick()
        XCTAssertEqual(page.add?.stage, .pairing(.ended(.expired)))
        page.model.addActions.close()

        _ = try await showLink(page)
        a.enrollment.pairing?.abandon()
        XCTAssertEqual(page.add?.stage, .pairing(.ended(.cancelled)))
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle, "what the person has read is done with")
    }

    /// Nothing begins, and the sheet says why. The next one starts anew.
    func testARefusedStart() async throws {
        let (a, _) = try await pair(.member), page = try await open(a)
        a.script.managementActive = false
        page.model.actions.addMac()
        try await until("it is refused") { page.add?.stage == .refused(.device(.managementRequired)) }
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle)
        a.script.managementActive = true
        _ = try await showLink(page)
        await page.model.cancelAdd()
    }

    /// The library has refused the Mac by the time that the person consents.
    func testAConsentThatTheLibraryRefuses() async throws {
        let (a, _) = try await pair(.member, others: ["C"]), page = try await open(a), c = services(on: macs[1])
        await c.launch()
        _ = try await showLink(page)
        let pairing = try await SyncTestEnrollment(a, c, memberSide: XCTUnwrap(a.enrollment.pairing)), code = try await pairing.exchangeToCodes()
        await page.model.enter(code.formatted)
        await page.model.consent(allowRemote: nil)
        XCTAssertEqual(page.add?.stage, .refused(.other), "C is a member already")
        XCTAssertNil(a.devices.syncPairing, "the session is over")
        XCTAssertEqual(a.prompts, 0)
        page.model.addActions.close()
        XCTAssertEqual(a.enrollment.state, .idle)
    }

    // MARK: An Add that has not ended

    func testAnAddGoesOnFromTheGroup() async throws {
        let (a, b, result) = try await stopped(stops[4], .member)
        let page = try await open(a)
        XCTAssertNil(page.add, "nobody opened it")
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B"), stop: .iCloud))
        try await relaunch(a)
        let later = try await open(a)
        try await until("the person has to go on") { later.values.begun == SyncBegun(step: .adding(mac: "B")) }

        // The person cancels at the prompt, which says nothing. The sheet closes, and the group still offers it.
        a.letGo()
        a.script.authenticationResults = [.cancelled]
        await later.model.continueAdd()
        XCTAssertNil(later.add)
        XCTAssertNil(later.window.errorMessage)
        XCTAssertEqual(later.values.begun, SyncBegun(step: .adding(mac: "B")))
        a.script.duringAuthentication = { XCTAssertEqual(later.add?.stage, .adding(mac: "B", upload: nil)) }
        await later.model.continueAdd()
        try await until("it is added") { later.add?.stage == .added(mac: "B") }
        XCTAssertNil(later.values.begun)
        try await assertItIsAdded(a, b, result)
        later.model.closeSheet()
    }

    /// The sheet is closed, and the Add ends without it. Nothing more is said.
    func testAnAddThatEndsWithoutItsSheet() async throws {
        let (a, b) = try await pair(.member), page = try await open(a)
        _ = try await showLink(page)
        _ = try await confirmTheOpenOne(a, b)
        let hold = try await takeAndHoldTheAdd(a, at: .reply)
        try await until("it is on its way") { page.add?.stage == .adding(mac: "B", upload: nil) }
        page.model.closeSheet()
        XCTAssertNil(page.add)
        XCTAssertEqual(page.values.begun, SyncBegun(step: .adding(mac: "B")))
        await hold.release()
        try await until("the list has it") { page.names == ["A", "B"] && a.enrollment.state == .idle }
        XCTAssertNil(page.values.begun)
    }

    func testAnAddThatIsCancelledFromTheGroup() async throws {
        let (a, _, result) = try await stopped(stops[4], .member), page = try await open(a)
        page.model.actions.cancelBegun()
        try await until("nobody knows yet") { page.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
        XCTAssertFalse(page.rows.contains { if case .begun(_, _, let buttons) = $0 { buttons != .none } else { false } }, "a fetch asks again")
        a.letGo()
        a.devices.screenDidUnlockOrWake()
        try await until("it is over") { a.enrollment.state == .idle }
        XCTAssertNil(page.values.begun)
        XCTAssertEqual(adds(in: result.libraryID), [])
    }

    /// The Add was there already. The enrollment forgets it, and the group says it until it is dismissed.
    func testACancelThatComesTooLateIsSaid() async throws {
        let (a, b, result) = try await stopped(stops[5], .member), page = try await open(a)
        page.model.actions.cancelBegun()
        try await until("nobody knows yet") { page.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
        a.letGo()
        a.devices.screenDidUnlockOrWake()
        try await until("the group says so") { a.enrollment.state == .idle && page.values.notices.count == 1 }
        XCTAssertNil(page.values.begun)
        let admission = try XCTUnwrap(page.values.admissions.first { $0.name == "B" }).admission
        XCTAssertEqual(page.values.notices, [.joined(admission)])
        XCTAssertTrue(page.rows.contains(.notice("“B” joined sync.", .notice(.joined(admission)))))
        page.model.pageClosed()
        try await relaunch(a)
        let later = try await open(a)
        XCTAssertEqual(later.values.notices, [.joined(admission)])
        await later.model.dismiss(.notice(.joined(admission)))
        try await until("it is gone") { later.values.notices.isEmpty }
        XCTAssertEqual(adds(in: result.libraryID).count, 1)
        XCTAssertEqual(b.enrollment.state, .idle)
    }

    // MARK: Before this Mac is a member

    /// Nothing asks CloudKit by itself then. A call that failed goes on with **Continue**, under the same consent.
    func testAFoundingGoesOnWithContinue() async throws {
        for stop in stops where stop.stopsTheFounding {
            let (a, b, result) = try await stopped(stop, .founder), page = try await open(a), name = stop.name
            XCTAssertEqual(page.rows.last, .begun(.init(text: "“B” isn't added yet.", isWarning: false),
                                                  stop: .init(text: "Sync is waiting for iCloud.", isWarning: false), .continueAdd(isEnabled: true)), name)
            if stop.isSigned {
                await page.model.continueAdd()
                XCTAssertEqual(page.add, SyncAddValues(stage: .adding(mac: "B", upload: nil), stop: .iCloud), "CloudKit does not answer: \(name)")
                page.model.closeSheet()
            }
            a.letGo()
            await page.model.continueAdd()
            try await until("it is added: \(name)") { page.add?.stage == .added(mac: "B") }
            page.model.closeSheet()
            XCTAssertEqual(a.prompts, 1, name)
            XCTAssertEqual(adds(in: result.libraryID).count, 1, name)
            XCTAssertEqual(b.enrollment.state, .idle, name)
        }
    }

    /// Without the connection nobody knows whether the library is there. The next visit asks, and so does **Cancel**.
    func testACancelledFoundingGetsOutOnceCloudKitAnswers() async throws {
        for asksByHand in [true, false] {
            let (a, _, result) = try await stopped(stops[2], .founder), page = try await open(a), name = "\(asksByHand)"
            page.model.actions.cancelBegun()
            try await until("nobody knows yet: \(name)") { page.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
            page.model.pageClosed()
            try await relaunch(a)
            if !asksByHand { a.letGo() }
            let later = try await open(a)
            if asksByHand {
                try await until("it has asked in vain") { later.values.begun == SyncBegun(step: .cancellingAdd, stop: .iCloud) }
                XCTAssertEqual(later.rows.last, .begun(.init(text: "Cancelling…", isWarning: false),
                                                       stop: .init(text: "Sync is waiting for iCloud.", isWarning: false), .cancelAgain(isEnabled: true)))
                await settle(a)
                XCTAssertNotEqual(a.enrollment.state, .idle, "nothing asks by itself")
                a.letGo()
                await later.model.cancelBegun()
            }
            try await until("it is over: \(name)") { a.enrollment.state == .idle && later.values.begun == nil && later.values.state == .noLibrary }
            XCTAssertEqual(later.rows.last, .start(isEnabled: true), name)
            XCTAssertEqual(later.values.notices, [], "nothing is said: \(name)")
            XCTAssertEqual(a.prompts, 1, name)
            XCTAssertEqual(adds(in: result.libraryID), [], name)
        }
    }

    // MARK: Use Allow from other Macs

    func testTheSwitchShowsWhatIsStored() async throws {
        let (a, _) = try await pair(.member), page = try await open(a), library = Mac.libraryID
        _ = try a.mac.vault.turnOffSyncAllowRemote(libraryID: library)
        page.model.readAgain()
        try await until("it is off") { page.values.allowRemote == .off }
        page.answers = [.cancelled, .failed]
        page.duringPrompt = {
            XCTAssertEqual(page.values.allowRemote, .off)
            XCTAssertTrue(page.values.isSettingAllowRemote)
            await page.model.setAllowRemote(true)
        }
        await page.model.setAllowRemote(true)
        XCTAssertNil(page.window.errorMessage)
        await page.model.setAllowRemote(true)
        XCTAssertEqual(page.window.errorMessage, "System authentication failed.")
        XCTAssertEqual(try a.mac.vault.syncAllowRemote(libraryID: library), .off)
        page.window.errorMessage = nil
        await page.model.setAllowRemote(true)
        try await until("it is on") { page.values.allowRemote == .on }
        XCTAssertEqual(page.reasons, Array(repeating: "use Allow from other Macs", count: 3), "one press, one prompt")

        page.window.credentials = []
        await page.model.setAllowRemote(false)
        try await until("it is off") { page.values.allowRemote == .off }
        XCTAssertEqual(page.reasons.count, 3, "turning it off asks nobody")
        XCTAssertEqual(page.window.credentials.map(\.name), ["SYNTHETIC-A"], "the window reads what agents may do now")

        a.mac.vault.endManagementSession()
        await page.model.setAllowRemote(true)
        XCTAssertEqual(page.window.errorMessage, "That didn't work. Try again.")
        XCTAssertEqual(page.values.allowRemote, .off)
        XCTAssertFalse(page.values.isSettingAllowRemote)
    }

    // MARK: Notices

    func testANoticeIsDismissed() async throws {
        let (a, _) = try await pair(.member), page = try await open(a), binding = try XCTUnwrap(a.mac.vault.syncBinding()?.id)
        try a.mac.vault.writeSync(binding) { tables, binding in try tables.noteRestoredCopy(binding) }
        page.model.readAgain()
        try await until("the notice is there") { page.values.notices == [.restoredFromOlderCopy] }
        a.mac.vault.endManagementSession()
        await page.model.dismiss(.notice(.restoredFromOlderCopy))
        XCTAssertEqual(page.window.errorMessage, "That didn't work. Try again.")
        try a.mac.vault.beginManagementSession(using: .allow)
        page.model.actions.dismiss(.notice(.restoredFromOlderCopy))
        try await until("it is gone") { page.values.notices.isEmpty }
    }

    // MARK: Reading

    /// A pass of the coordinator may hold the database for long. The page shows what it has read, the main actor goes on, and
    /// whatever asks meanwhile is one more read.
    func testThePageReadsWhileThePassHoldsTheDatabase() async throws {
        let (a, _) = try await pair(.member), page = try await open(a), db = try a.mac.vault.store.db, reads = ReadCounter()
        await settle(a)
        try await db.write { db in
            db.trace { if case .statement(let statement) = $0, statement.expandedSQL.contains("'members'") { reads.add() } }
        }
        let release = DispatchSemaphore(value: 0), held = Flag()
        Thread.detachNewThread {
            try? db.write { _ in
                _ = held.raise()
                // Ends by itself, so that a read on the main thread fails this test and does not hang it.
                _ = release.wait(timeout: .now() + 5)
            }
        }
        try await until("the database is held") { held.isRaised }
        let start = ContinuousClock.now, before = page.values
        for _ in 0..<5 {
            page.model.readAgain()
            await Task.yield()
        }
        XCTAssertEqual(page.values, before)
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(2))
        release.signal()
        await settle(a)
        try await until("both reads are over") { reads.count > 1 }
        await settle(a)
        XCTAssertEqual(reads.count, 2)
    }

    func testAPageThatIsClosedReadsNothing() async throws {
        let (a, _) = try await pair(.member), page = try await open(a), before = page.values
        page.model.pageClosed()
        let binding = try XCTUnwrap(a.mac.vault.syncBinding()?.id)
        try a.mac.vault.writeSync(binding) { tables, binding in try tables.noteRestoredCopy(binding) }
        page.model.readAgain()
        a.devices.screenDidUnlockOrWake()
        await settle(a)
        XCTAssertEqual(page.values.notices, before.notices)
        page.model.pageOpened(in: page.window)
        XCTAssertEqual(page.names, ["A"], "what it knew stays until it has read")
        try await until("it has read") { page.values.notices == [.restoredFromOlderCopy] }
    }

    /// The page itself opens and ends the visit, and shows the group below the paired devices.
    func testSettingsHasTheGroupAndFollowsItsVisit() async throws {
        let (a, _) = try await pair(.member), window = try SyncTestPage(a).window
        XCTAssertNil(VaultViewModel.syncSettingsModel, "no device services, no group")
        DeviceServicesHost.install(a.devices)
        defer { DeviceServicesHost.install(nil) }
        let model = try XCTUnwrap(VaultViewModel.syncSettingsModel)
        XCTAssertTrue(VaultViewModel.syncSettingsModel === model, "one model for the App's coordinator")
        let page = NSHostingView(rootView: AnyView(FrozenSettingsPage().environment(window).frame(width: 760, height: 1_600)))
        page.frame = CGRect(x: 0, y: 0, width: 760, height: 1_600)
        // Never shown.
        let offscreen = NSWindow(contentRect: page.frame, styleMask: .borderless, backing: .buffered, defer: true)
        offscreen.isReleasedWhenClosed = false
        offscreen.contentView = page
        page.layoutSubtreeIfNeeded()
        try await until("the page has read") { model.values(in: window).admissions.map(\.name) == ["A"] }
        let texts = SyncSettingsRenderTests.accessibilityTexts(in: page)
        for identifier in ["settings-pair-device", "settings-sync-status", "settings-sync-add", "sync-allow-remote"] {
            XCTAssertTrue(texts.contains(identifier), identifier)
        }

        page.rootView = AnyView(EmptyView())
        page.layoutSubtreeIfNeeded()
        let binding = try XCTUnwrap(a.mac.vault.syncBinding()?.id)
        try a.mac.vault.writeSync(binding) { tables, binding in try tables.noteRestoredCopy(binding) }
        await settle(a)
        model.readAgain()
        await settle(a)
        XCTAssertEqual(model.values(in: window).notices, [], "nobody looks at it")
    }

    // MARK: What goes wrong

    func testWhatKeepsAnAddFromStarting() {
        let cases: [(SyncEnrollmentMember.Obstacle, SyncStartRefusal)] = [
            (.library(.needsNewerVersion), .needsNewerVersion), (.library(.full), .full),
            (.enrollment(.devices(.managementRequired)), .device(.managementRequired)),
            (.enrollment(.devices(.accountUnavailable(.noAccount))), .device(.accountUnavailable(.noAccount))),
            (.identity(.secureEnclaveUnavailable), .device(.secureEnclaveUnavailable)), (.identity(.unusable), .device(.identityUnusable)),
            (.identity(.keyCreationFailed), .device(.keyCreationFailed)), (.identity(.authenticationUnavailable), .device(.storageUnavailable)),
            (.unavailable(.waiting(.accountChanged)), .device(.accountUnavailable(.accountChanged))),
            (.failed(.networkUnavailable), .device(.iCloudUnavailable)), (.failed(.timedOut), .device(.iCloudUnavailable)),
            (.failed(.rateLimited(retryAfter: 3)), .device(.iCloudUnavailable)),
            (.library(.forkOpen), .other), (.library(.frozen), .other), (.library(.leavePending), .other), (.library(.alreadyMember), .other),
            (.library(.keyMissing), .other), (.library(.tooLate), .other), (.enrollment(.enrollmentOpen), .other),
            (.enrollment(.unfinished), .other), (.enrollment(.unreadable), .unreadable), (.unavailable(.unreadable), .other),
            (.failed(.quotaExceeded), .other), (.failed(.notResponding), .other), (.failed(.other), .other), (.needsConsent, .other),
        ]
        for (obstacle, refusal) in cases { XCTAssertEqual(SyncStartRefusal(obstacle), refusal, "\(obstacle)") }
    }

    func testWhatStopsAnAddThatHasBegun() {
        let cases: [(SyncEnrollmentMember.Obstacle, SyncStop?)] = [
            (.unavailable(.waiting(.accountChanged)), .otherAccount), (.library(.needsNewerVersion), .needsNewerVersion),
            (.failed(.notResponding), .notResponding), (.identity(.unusable), .identityUnusable),
            (.unavailable(.waiting(.noAccount)), .iCloud), (.unavailable(.unreadable), .iCloud), (.failed(.networkUnavailable), .iCloud),
            (.failed(.other), .iCloud), (.failed(.quotaExceeded), .storageFull), (.failed(.zoneMissing), .libraryGone), (.library(.full), .full),
            (.library(.leavePending), nil), (.enrollment(.unfinished), nil),
            (.identity(.authenticationUnavailable), nil), (.needsConsent, nil),
        ]
        for (obstacle, stop) in cases { XCTAssertEqual(SyncStop(obstacle), stop, "\(obstacle)") }
    }
}

private extension SyncOutboundBatch {
    var hasItem: Bool { saves.contains { $0.name.text.hasPrefix("i_") } }
}

private final class ReadCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var reads = 0

    var count: Int { lock.withLock { reads } }

    func add() { lock.withLock { reads += 1 } }
}
