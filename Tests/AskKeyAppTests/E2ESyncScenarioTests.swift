import AppKit
import AskKeyDevicesTestSupport
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyTestSupport
@testable import AskKeyVault

/// The sync scenario of the E2E App without its App: a coordinator on the scenario's backend stands for the App, and the test
/// plays its person. The commands go through files, as the runner sends them. No window opens, and every value is synthetic.
@MainActor
final class E2ESyncScenarioTests: XCTestCase {
    private static let interval: TimeInterval = 0.05

    private var folder: URL!
    private var pasteboard: NSPasteboard!
    private var library: AgentAccessPolicyTestLibrary!
    private var app: DeviceCoordinator!
    /// What no file may hold.
    private var links: [SyncEnrollmentLink] = []
    private var codes: [String] = []

    private var control: URL { folder.appendingPathComponent("control", isDirectory: true) }
    private var secondMacFolder: URL { folder.appendingPathComponent("second-mac", isDirectory: true) }
    private var mac: E2ESecondMac { get throws { try XCTUnwrap(E2EDeviceScenario.sync?.mac) } }

    override func setUp() async throws {
        guard #available(macOS 26, *) else { throw XCTSkip("Hybrid device cards require macOS 26") }
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("AskKeyE2ESync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: control, withIntermediateDirectories: true)
        pasteboard = .withUniqueName()
        library = try AgentAccessPolicyTestLibrary()
        try library.vault.beginManagementSession(using: .allow)
        try E2ESyncScenario.createCredentials(in: library.vault, isSecondMac: false)
    }

    override func tearDown() async throws {
        guard library != nil else { return }
        let macs = [E2EDeviceScenario.sync?.mac?.devices, app]
        E2EDeviceScenario.stop()
        app?.stop()
        for mac in macs { await mac?.sync?.ended() }
        (app, links, codes) = (nil, [], [])
        pasteboard.releaseGlobally()
        try library.close()
        try FileManager.default.removeItem(at: folder)
    }

    // MARK: The flows

    func testTheSecondMacJoinsTheLibraryThatTheAppFounds() async throws {
        try await addTheSecondMac()

        guard case .added(let added)? = app.enrollment?.state else { return XCTFail("\(String(describing: app.enrollment?.state))") }
        XCTAssertEqual(added.name, "Synthetic Mac")
        try assertBothHaveTheSame()
        try await editOnBothSides()
        try assertNothingIsTold()
        // The second Mac accepts its plan as soon as it is there, which can be before the transitions look.
        try assertTheTransitionsTell([
            "app: .*pairing=showingLink", "app: .*pairing=enteringJoinerCode", "app: .*pairing=showingMemberCode", "app: .*adding=added",
            "app: sync=running", "second-mac: sync=noLibrary", "second-mac: .*pairing=showingJoinerCode", "second-mac: .*pairing=confirmed",
            "second-mac: .*joining=waiting", "second-mac: .*joining=merging", "second-mac: .*joining=joined", "second-mac: sync=running",
        ])
    }

    func testTheAppJoinsTheLibraryThatTheSecondMacFounds() async throws {
        try await start()
        try await play("mac-offer")
        try await joinWithTheLink()
        try await play("mac-accept")
        try await confirm()
        try await play("mac-add")

        XCTAssertEqual(app.syncJoin?.state?.memberName, "Synthetic Mac")
        guard case .plan(let plan, isChanged: false)? = app.syncJoin?.state?.step else { return XCTFail("the App has no plan") }
        XCTAssertEqual([plan.same, plan.addedHere, plan.joining], [2, 2, 2])
        XCTAssertEqual(plan.renamed.map(\.from), ["Backup Storage"])
        XCTAssertEqual(plan.differing, [.init(name: "Deploy Token", settings: [.permission(here: .ask, library: .hidden)])])
        try await app.syncJoin?.merge(allowRemote: true)
        XCTAssertEqual(app.syncJoin?.state?.step, .joined)
        try await until("the second Mac has what the App brings") {
            try mac.devices.screenDidUnlockOrWake()
            return try credentials(of: mac.vault) == credentials(of: library.vault)
        }
        try assertBothHaveTheSame()
        try await editOnBothSides()
        try assertNothingIsTold()
        try assertTheTransitionsTell([
            "second-mac: .*pairing=showingLink", "second-mac: .*pairing=showingMemberCode", "second-mac: sync=running",
            "second-mac: .*adding=added", "app: .*pairing=showingJoinerCode", "app: .*joining=plan", "app: .*joining=joined", "app: sync=running",
        ])
    }

    func testAnEditOnBothSidesIsAConflictOnBoth() async throws {
        try await addTheSecondMac()
        XCTAssertEqual(try library.vault.syncConflicts(), [])

        try edit("Staging API", to: "Staging API (App)", in: library.vault)
        try await play("mac-edit")
        try await until("the App shows the conflict") { try library.vault.syncConflicts().map(\.kind) == [.edit] }
        try await until("the second Mac shows it") {
            try mac.devices.screenDidUnlockOrWake()
            return try mac.vault.syncConflicts().map(\.kind) == [.edit]
        }
    }

    /// As long as the second Mac has not sent it, the command has no report, however often the App fetches.
    func testACommandWaitsForWhatTheSecondMacSends() async throws {
        let made = OSAllocatedUnfairLock<[InMemorySyncTransport]>(initialState: [])
        try await addTheSecondMac {
            let backend = try mac.backend, make = try XCTUnwrap(backend.syncTransport)
            backend.syncTransport = { state in
                let transport = make(state)
                if let transport = transport as? InMemorySyncTransport { made.withLock { $0.append(transport) } }
                return transport
            }
        }
        let second = try mac, sync = try XCTUnwrap(second.devices.sync)
        try await until("the second Mac has nothing left to send") {
            await sync.running?.schedule?.isResting == true && status(of: second.devices)?.waitingCount == 0
        }
        E2EDeviceScenario.sync?.settings.limit = 120
        let hold = try XCTUnwrap(made.withLock { $0.last }).holdNext(.send, at: .request), isHeld = OSAllocatedUnfairLock(initialState: false)
        Task {
            await hold.reached()
            isHeld.withLock { $0 = true }
        }
        let report = try request("mac-edit")
        try await until("the second Mac's change waits") {
            try isHeld.withLock { $0 } && credentials(of: second.vault)["Staging API 2"] != nil && (status(of: second.devices)?.waitingCount ?? 0) > 0
        }
        for _ in 0..<6 {
            let last = status(of: app)?.lastSync
            app.screenDidUnlockOrWake()
            try await until("the App has fetched") { status(of: app)?.lastSync != last }
            // The command looks this often.
            try await Task.sleep(for: .seconds(2 * Self.interval))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.path))
        XCTAssertNil(try credentials(of: library.vault)["Staging API 2"])
        await hold.release()
        let told = try await self.report(of: "mac-edit")
        XCTAssertEqual(told["ok"] as? Bool, true, "\(told)")
        XCTAssertNotNil(try credentials(of: library.vault)["Staging API 2"])
    }

    /// Two Macs are two installations, so the second one keeps what it stores in a folder of its own.
    func testTheSecondMacSharesNothingOnDisk() async throws {
        try await start()
        try await play("mac-offer")
        for file in ["library/credentials-v2.db", "library/device-inbox.json", "deliveries"] {
            try await until("\(file) is there") { FileManager.default.fileExists(atPath: secondMacFolder.appendingPathComponent(file).path) }
        }
        XCTAssertEqual(try mac.vault.libraryDirectory.path, secondMacFolder.appendingPathComponent("library").path)
        XCTAssertEqual(try Set(mac.vault.listTextCredentials().map(\.name)), ["Staging API", "Deploy Token", "Backup Storage", "Office Printer"])
        XCTAssertEqual(try Set(library.vault.listTextCredentials().map(\.name)), ["Staging API", "Deploy Token", "Backup Storage", "Analytics Key"])
    }

    /// What the scenario keeps is static.
    func testAStopLeavesNothingToTheNextTest() async throws {
        try await start()
        try await play("mac-offer")
        let devices = try mac.devices
        XCTAssertTrue(devices.hasIdentity)
        XCTAssertEqual(pasteboard.types?.contains(.init("org.nspasteboard.ConcealedType")), true)
        E2EDeviceScenario.stop()
        XCTAssertFalse(devices.hasIdentity)
        XCTAssertNotEqual(pasteboard.types?.contains(.string), true)
        await devices.sync?.ended()
        E2EDeviceScenario.start(control: control, sync: .init(folder: secondMacFolder, pasteboard: pasteboard))
        XCTAssertNil(E2EDeviceScenario.sync)
    }

    func testAStopLeavesWhatSomebodyElseHasCopied() async throws {
        try await start()
        try await play("mac-offer")
        pasteboard.clearContents()
        pasteboard.setString("somebody else's", forType: .string)
        E2EDeviceScenario.stop()
        XCTAssertEqual(pasteboard.string(forType: .string), "somebody else's")
    }

    // MARK: What may go wrong

    /// The link is shown and nobody has copied it. The pasteboard still has one of an earlier session.
    func testACommandThatFailsNamesItsStepAndWorksLater() async throws {
        try await start()
        E2EDeviceScenario.sync?.settings.limit = 0.5
        let link = try await showALink(), old = SyncEnrollmentLink(pairing: link.pairing, libraryID: .random())
        links.insert(old, at: 0)
        for left in [nil, old] {
            pasteboard.clearContents()
            if let left { pasteboard.setString(left.text, forType: .string) }
            let began = ContinuousClock.now, report = try await send("mac-join")
            XCTAssertEqual(report["ok"] as? Bool, false)
            XCTAssertEqual(report["error"] as? String, "timedOut")
            XCTAssertEqual(report["step"] as? String, "the App's link on the pasteboard")
            // It took its own time, so this is no report of the command before.
            XCTAssertGreaterThan(ContinuousClock.now - began, .seconds(0.5))
            XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
        }
        try assertNothingIsTold()

        E2EDeviceScenario.sync?.settings.limit = 30
        copyTheLink()
        try await play("mac-join")
        _ = try pastedCode()

        // **Cancel**. Neither Mac has a pairing any more, and the transitions still say how it ended.
        await app.syncPairing?.cancel()
        try await until("both Macs tell how it ended") {
            try isTold("app: .*pairing=ended\\(cancelled\\)") && isTold("second-mac: .*pairing=ended\\(cancelledByPeer\\)")
        }
        XCTAssertNil(app.syncPairing)
        XCTAssertNil(try mac.devices.syncPairing)
        try assertNothingIsTold()
    }

    /// The time is over during a call that does not notice it. The step after it has not begun.
    func testAFailureNamesTheStepThatTookTheTime() async throws {
        try await start()
        let scenario = try XCTUnwrap(E2EDeviceScenario.sync)
        scenario.settings.limit = 0.2
        do {
            try await scenario.run { scenario, _, _ in
                try scenario.begin("the long one")
                try? await Task.sleep(for: .seconds(20))
                try scenario.begin("the next one")
            }
            XCTFail("the command had the time")
        } catch let failure as E2ESyncFailure {
            XCTAssertEqual(failure.step, "the long one")
            XCTAssertEqual(failure.description, "timedOut")
        }
    }

    func testAnAppWithoutSyncIsNamedAtOnce() async throws {
        try await start()
        let vault = library.vault
        installHost(DeviceCoordinator(environment: DeviceCoordinatorEnvironment(
            vault: vault, backend: nil, inboxState: VaultDeviceInboxStateStore(vault: vault),
            authenticate: { _, _ in .authenticated(.allow) }, isManagementSessionActive: { true })))
        let began = Date(), report = try await send("mac-offer")
        XCTAssertEqual(report["error"] as? String, "noSync")
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }

    /// Before the App syncs, an edit would only be a part of the merge.
    func testAnEditWaitsForTheApp() async throws {
        try await start()
        E2EDeviceScenario.sync?.settings.limit = 0.5
        let report = try await send("mac-edit")
        XCTAssertEqual(report["step"] as? String, "the App syncs")
        XCTAssertNotNil(try credentials(of: mac.vault)["Staging API"])
    }

    /// An error can hold a link, so a report says its name alone.
    func testAFailureTellsNothingThatItsErrorHolds() {
        enum Failure: Error { case refused(String, reason: PairingEndReason?), other }
        struct Text: Error { let link = "synthetic-link" }
        func told(_ error: any Error) -> String { E2ESyncFailure(step: "", error).description }
        XCTAssertEqual(told(Failure.refused("synthetic-link", reason: .expired)), "refused(expired)")
        XCTAssertEqual(told(Failure.refused("synthetic-link", reason: nil)), "refused")
        XCTAssertEqual(told(Failure.other), "other")
        XCTAssertEqual(told(Text()), "Text")
    }

    func testNoOtherScenarioSyncs() throws {
        // It leaves the next one no server, also if nobody has stopped it.
        let make = try XCTUnwrap(E2EDeviceScenario.makeBackend(for: "screenshots-devices-sync").syncTransport)
        XCTAssertEqual((make(nil) as? InMemorySyncTransport)?.leavesOutOwnSaves, true)
        for scenario in ["screenshots-devices", "screenshots-devices-other", "connected"] {
            XCTAssertNil(E2EDeviceScenario.makeBackend(for: scenario).syncTransport, scenario)
            E2EDeviceScenario.start(control: control, sync: .init(folder: secondMacFolder, pasteboard: pasteboard))
            XCTAssertNil(E2EDeviceScenario.sync, scenario)
            E2EDeviceScenario.stop()
        }
        XCTAssertTrue(E2EDeviceScenario.isRequested("screenshots-devices-sync"))
    }

    // MARK: The person at the App

    private func start() async throws {
        let backend = E2EDeviceScenario.makeBackend(for: E2ESyncScenario.name), vault = library.vault
        app = DeviceCoordinator(environment: DeviceCoordinatorEnvironment(
            vault: vault, backend: backend, inboxState: VaultDeviceInboxStateStore(vault: vault),
            authenticate: { _, _ in .authenticated(.allow) }, isManagementSessionActive: { true }, displayName: { "Synthetic App" },
            sleep: { _ in try await Task.sleep(for: .seconds(Self.interval)) }))
        installHost(app)
        E2EDeviceScenario.start(control: control, sync: .init(folder: secondMacFolder, pasteboard: pasteboard, interval: Self.interval))
        app.start()
        try await until("the App's device services are open") { app.availability == .ready }
    }

    /// The App adds the second Mac, which is there at `meanwhile` and does not sync yet.
    private func addTheSecondMac(_ meanwhile: () throws -> Void = {}) async throws {
        try await start()
        try await showALink()
        copyTheLink()
        try await play("mac-join")
        try meanwhile()
        try await consent()
        try await play("mac-confirm")
    }

    /// **Add a Mac to Sync…**
    @discardableResult
    private func showALink() async throws -> SyncEnrollmentLink {
        await app.enrollment?.start()
        guard case .showingLink(let link)? = app.syncPairing?.phase else { throw DeviceMessengerError.sessionEnded }
        links.append(link)
        return link
    }

    /// **Copy Link**
    private func copyTheLink() {
        pasteboard.clearContents()
        pasteboard.setString(links.last!.text, forType: .string)
    }

    /// The code is pasted, then **Confirm** and **Add**.
    private func consent() async throws {
        try await app.syncPairing?.enterCode(pastedCode())
        try await app.enrollment?.consent(allowRemote: true)
        guard case .showingMemberCode(let code, _)? = app.syncPairing?.phase else { return XCTFail("the App shows no code") }
        codes.append(code.formatted)
    }

    /// **Join a Synced Library…**, the link is pasted, then **Continue**.
    private func joinWithTheLink() async throws {
        let link = try SyncEnrollmentLink(text: XCTUnwrap(pasteboard.string(forType: .string)))
        links.append(link)
        try await app.syncJoin?.join(linkText: link.text)
        try await until("the App shows its code") {
            guard case .showingJoinerCode(let code, _, _)? = app.syncPairing?.phase else { return false }
            codes.append(code.formatted)
            return true
        }
    }

    /// The code is pasted, then **Confirm**.
    private func confirm() async throws {
        try await app.syncJoin?.enterCode(pastedCode())
        try await app.syncJoin?.confirm()
    }

    private func pastedCode() throws -> String {
        let code = try XCTUnwrap(pasteboard.string(forType: .string))
        XCTAssertNotNil(code.range(of: "^[0-9]{3} [0-9]{3}$", options: .regularExpression))
        codes.append(code)
        return code
    }

    /// Right after the command that ends with it: "Analytics Key" of the App arrives there, and "Office Printer" here.
    private func assertBothHaveTheSame(line: UInt = #line) throws {
        let here = try credentials(of: library.vault), there = try credentials(of: mac.vault)
        XCTAssertEqual(here, there, line: line)
        XCTAssertEqual(here.count, 6, "\(here.keys)", line: line)
        XCTAssertEqual(here["Office Printer"], "synthetic-office-printer-value", line: line)
        XCTAssertEqual(there["Analytics Key"], "synthetic-analytics-value", line: line)
        // The stricter permission of the two.
        XCTAssertEqual(try [library.vault, mac.vault].map { try permission(of: "Deploy Token", in: $0) }, [.hidden, .hidden], line: line)
    }

    /// The one of the second Mac is on the App when its command ends.
    private func editOnBothSides(line: UInt = #line) async throws {
        try await play("mac-edit", line: line)
        let names = try credentials(of: library.vault)
        XCTAssertEqual(names["Staging API 2"], "synthetic-staging-api-value-2", line: line)
        XCTAssertNil(names["Staging API"], line: line)

        try edit("Office Printer", to: "Office Printer 2", in: library.vault)
        try await until("the edit is on the second Mac", line: line) {
            app.screenDidUnlockOrWake()
            try mac.devices.screenDidUnlockOrWake()
            return try credentials(of: mac.vault) == credentials(of: library.vault)
        }
        XCTAssertEqual(try library.vault.syncConflicts(), [], line: line)
        XCTAssertEqual(try mac.vault.syncConflicts(), [], line: line)
    }

    private func status(of devices: DeviceCoordinator) -> SyncStatus? {
        if case .running(let status)? = devices.sync?.state { status } else { nil }
    }

    private func edit(_ name: String, to other: String, in vault: Vault) throws {
        let credential = try XCTUnwrap(vault.listTextCredentials().first { $0.name == name })
        _ = try vault.updateTextCredential(id: credential.id, expectedTag: credential.rowTag, .init(
            name: other, value: "synthetic-value-edited-in-the-app", environmentVariable: credential.environmentVariable,
            permission: credential.permission), using: .allow)
    }

    private func permission(of name: String, in vault: Vault) throws -> CredentialPermission? {
        try vault.listTextCredentials().first { $0.name == name }?.permission
    }

    /// Each value by its name.
    private func credentials(of vault: Vault) throws -> [String: String] {
        var values: [String: String] = [:]
        for credential in try vault.listTextCredentials() {
            values[credential.name] = try vault.revealTextCredential(id: credential.id, using: .allow).value
        }
        return values
    }

    // MARK: The commands

    private func play(_ command: String, line: UInt = #line) async throws {
        let report = try await send(command, line: line)
        XCTAssertEqual(report["ok"] as? Bool, true, "\(report)", line: line)
        if report["ok"] as? Bool != true { throw E2EDeviceScenarioError.timedOut }
    }

    private func send(_ command: String, line: UInt = #line) async throws -> [String: Any] {
        try request(command)
        return try await report(of: command, line: line)
    }

    /// Returns where its report will be.
    @discardableResult
    private func request(_ command: String) throws -> URL {
        try Data("requested\n".utf8).write(to: control.appendingPathComponent("command-\(command).txt"), options: .atomic)
        return control.appendingPathComponent("device-\(command).json")
    }

    private func report(of command: String, line: UInt = #line) async throws -> [String: Any] {
        let file = control.appendingPathComponent("device-\(command).json"), request = control.appendingPathComponent("command-\(command).txt")
        try await until("\(command) has a report", line: line) {
            // Once the command is taken up, a report is its own.
            !FileManager.default.fileExists(atPath: request.path) && FileManager.default.fileExists(atPath: file.path)
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any], line: line)
    }

    private func until(_ what: String, line: UInt = #line, _ holds: () async throws -> Bool) async throws {
        let end = Date().addingTimeInterval(40)
        while try await !holds() {
            guard Date() < end else {
                XCTFail("timed out: \(what)", line: line)
                throw E2EDeviceScenarioError.timedOut
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: The files

    /// No file of the runner's directory has a link, its secret or a code, however it is written.
    private func assertNothingIsTold(line: UInt = #line) throws {
        XCTAssertFalse(links.isEmpty, line: line)
        let files = try FileManager.default.contentsOfDirectory(at: control, includingPropertiesForKeys: nil)
        XCTAssertGreaterThan(files.count, 1, line: line)
        for file in files {
            let text = try String(decoding: Data(contentsOf: file), as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
            for link in links {
                let secret = link.pairing.secret
                for told in [link.text, String(link.text.suffix(163)), Base64URL.encode(secret), secret.base64EncodedString(),
                             secret.map { String(format: "%02x", $0) }.joined()] {
                    XCTAssertFalse(text.contains(told), file.lastPathComponent, line: line)
                }
            }
            for code in codes {
                // Not as a part of a time.
                let pattern = "(?<![0-9.])" + code.replacingOccurrences(of: " ", with: " ?") + "(?![0-9])"
                XCTAssertNil(text.range(of: pattern, options: .regularExpression), file.lastPathComponent, line: line)
            }
        }
    }

    /// Each of these is in some line of the transitions.
    private func assertTheTransitionsTell(_ patterns: [String], line: UInt = #line) throws {
        let notes = try transitions()
        for pattern in patterns { XCTAssertTrue(try isTold(pattern + "\\b"), "\(pattern) in \(notes)", line: line) }
    }

    private func isTold(_ pattern: String) throws -> Bool {
        try transitions().contains { $0.range(of: pattern, options: .regularExpression) != nil }
    }

    private func transitions() throws -> [String] {
        let data = try Data(contentsOf: control.appendingPathComponent("device-transitions.json"))
        return try XCTUnwrap((JSONSerialization.jsonObject(with: data) as? [String: [String]])?["transitions"])
    }
}
