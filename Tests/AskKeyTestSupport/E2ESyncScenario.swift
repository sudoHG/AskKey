import AppKit
import AskKeyAppKit
import AskKeyDevices
import AskKeyDevicesTestSupport
import AskKeyVault
import Foundation
import Observation

/// `screenshots-devices-sync`: the Devices scenario with a second Mac to sync with (#509). The runner clicks and pastes in
/// the App. The second Mac does its part when a command asks for it, by the flows that the App's sheets call too. Between the
/// two goes what a person carries: links over the pasteboard, a code of the second Mac's the same way, and one of the App's
/// read off its coordinator, because the runner cannot see it. No link and no code goes into a file or a log.
@MainActor
final class E2ESyncScenario {
    nonisolated static let name = "screenshots-devices-sync"

    /// What is another one in a test than in the E2E App.
    struct Settings {
        /// The second Mac's own.
        let folder: URL
        var pasteboard = NSPasteboard.general
        /// Between two looks of a command, which also wake the Macs that it waits for, and between two fetches of the second
        /// Mac's inbox while a pairing is open. The App's own is a second.
        var interval: TimeInterval = 1
        /// For a whole command.
        var limit: TimeInterval = 30
    }

    typealias Command = @MainActor @Sendable (E2ESyncScenario, _ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws -> Void

    /// One entry and one function each.
    static let commands: [String: Command] = [
        "mac-join": { try await $0.join($1, $2) },
        "mac-confirm": { try await $0.confirm($1, $2) },
        "mac-offer": { try await $0.offer($1, $2) },
        "mac-accept": { try await $0.accept($1, $2) },
        "mac-add": { try await $0.add($1, $2) },
        "mac-edit": { try await $0.edit($1, $2) },
    ]

    /// For a command that plays iCloud, or somebody else who writes to it.
    let server: InMemorySyncServer
    /// Made by the first command.
    private(set) var mac: E2ESecondMac?
    private let backend: FakeDeviceServicesBackend
    var settings: Settings
    private let note: (String) -> Void
    private var watches: [E2ESyncWatch] = []
    /// What the command that runs waits for.
    private var step = ""
    /// The change count of the pasteboard after the last copy of this scenario.
    private var copied: Int?

    /// `backend` is the App's, and `note` takes what the transitions say.
    init(beside backend: FakeDeviceServicesBackend, on server: InMemorySyncServer, settings: Settings, note: @escaping (String) -> Void) {
        (self.backend, self.server, self.settings, self.note) = (backend, server, settings, note)
        if let app = DeviceServicesHost.coordinator { watch(app, as: E2ESecondMac.appDevice) }
    }

    func stop() {
        watches = []
        // A link or a code. What somebody else has copied since stays.
        if copied == settings.pasteboard.changeCount { settings.pasteboard.clearContents() }
        copied = nil
        mac?.devices.stop()
        mac = nil
    }

    // MARK: Commands

    /// Runs one command, all of it within the limit. What it throws says where it stood.
    func run(_ command: @escaping Command) async throws {
        do {
            step = "the App's device services"
            guard let app = DeviceServicesHost.coordinator else { throw E2EDeviceScenarioError.notInstalled }
            guard app.sync != nil else { throw E2EDeviceScenarioError.noSync }
            step = "the second Mac's library"
            let mac = try secondMac(), limit = settings.limit
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await command(self, app, mac) }
                group.addTask {
                    try await Task.sleep(for: .seconds(limit))
                    throw E2EDeviceScenarioError.timedOut
                }
                _ = try await group.next()
                group.cancelAll()
            }
        } catch { throw E2ESyncFailure(step: step, error) }
    }

    private func secondMac() throws -> E2ESecondMac {
        if let mac {
            try mac.openManagement()
            return mac
        }
        let mac = try E2ESecondMac(beside: backend, on: server, in: settings.folder, interval: settings.interval)
        self.mac = mac
        watch(mac.devices, as: E2ESecondMac.device)
        return mac
    }

    /// The App shows its link, and the person has copied it. Ends when the App asks for the code that the second Mac shows.
    private func join(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        let link = try await find("the App's link on the pasteboard") {
            // Not one that is left there from an earlier session.
            app.syncPairing?.phase?.link.flatMap { $0.text == self.settings.pasteboard.string(forType: .string) ? $0.text : nil }
        }
        try await ready(mac)
        try await take("the second Mac's request to join") { try await mac.join.join(linkText: link) }
        try copy(await find("the second Mac's code") { mac.devices.syncPairing?.phase?.code })
        try await wait("the App asks for the second Mac's code") { app.syncPairing?.phase?.asksForCode == true }
    }

    /// The person has typed that code in the App, and consented. The second Mac takes the App's code, confirms, merges with
    /// the App's library once it has been added, and sends what it brings.
    private func confirm(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        let code = try await find("the App's code") { app.syncPairing?.phase?.code }
        try await take("the second Mac's confirmation") {
            try await mac.join.enterCode(code)
            try await mac.join.confirm()
        }
        try await wait("the second Mac's merge plan", waking: mac.devices) { mac.devices.syncJoin?.state?.step.isPlan == true }
        // As the sheet has Use Allow from other Macs at first.
        try await take("the second Mac's merge") { try await mac.join.merge(allowRemote: true) }
        try await wait("the second Mac has joined") { mac.devices.syncJoin?.state?.step == .joined }
        try await arrive(at: app, from: mac)
    }

    /// The second Mac shows its link, and founds the library once somebody has joined with it.
    private func offer(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        try await ready(mac)
        try await take("the second Mac begins to add a Mac") { try await mac.enrollment.start() }
        try copy(await find("the second Mac's link") { mac.devices.syncPairing?.phase?.link?.text })
    }

    /// The person has pasted that link in the App, which shows its code. The second Mac takes it and consents to add the App.
    private func accept(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        let code = try await find("the App's code") { app.syncPairing?.phase?.code }
        try await wait("the second Mac asks for the App's code") { mac.devices.syncPairing?.phase?.asksForCode == true }
        try await take("the second Mac's consent") {
            try await mac.pairing.enterCode(code)
            // As the sheet has Use Allow from other Macs at first.
            try await mac.enrollment.consent(allowRemote: true)
        }
        try copy(await find("the second Mac's code") { mac.devices.syncPairing?.phase?.code })
    }

    /// The person has typed that code in the App and confirmed. The second Mac founds its library and adds the App by itself.
    private func add(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        try await wait("the second Mac adds the App") { if case .added? = mac.devices.enrollment?.state { true } else { false } }
        // The head that it plans by comes after everything that the second Mac uploads.
        try await wait("the App's merge plan", waking: mac.devices, app) { app.syncJoin?.state?.step.isPlan == true }
    }

    /// Somebody edits a credential on the second Mac. Its library changes before it wakes, and by itself it fetches only five
    /// minutes after its last fetch, so an edit of the same credential in the App just before makes a conflict.
    private func edit(_ app: DeviceCoordinator, _ mac: E2ESecondMac) async throws {
        // What the second Mac has before that is in the merge.
        try await wait("the App syncs") { app.sync?.state.status != nil }
        try await take("\"Staging API\" on the second Mac") {
            let credential = try mac.vault.listTextCredentials().first { $0.name == "Staging API" }
            guard let credential else { throw VaultError.credentialNotFound("Staging API") }
            _ = try mac.vault.updateTextCredential(id: credential.id, expectedTag: credential.rowTag, TextCredentialInput(
                name: "Staging API 2", value: "synthetic-staging-api-value-2", environmentVariable: credential.environmentVariable,
                permission: credential.permission), using: .allow)
        }
        try await arrive(at: app, from: mac)
    }

    // MARK: Steps

    private func ready(_ mac: E2ESecondMac) async throws {
        try await wait("the second Mac's device services") { mac.devices.availability == .ready }
    }

    private func take(_ step: String, _ body: () async throws -> Void) async throws {
        try begin(step)
        try await body()
    }

    /// Once the time is over, the step stays the one that took it.
    func begin(_ step: String) throws {
        try Task.checkCancellation()
        self.step = step
    }

    /// Looks until it holds. By itself a Mac may read something only after minutes, and at once when it wakes, so whatever a
    /// Mac has to read for this is asked for that way.
    private func wait(_ step: String, waking macs: DeviceCoordinator..., until holds: () -> Bool) async throws {
        try begin(step)
        while !holds() {
            for mac in macs { mac.screenDidUnlockOrWake() }
            try await Task.sleep(for: .seconds(settings.interval))
        }
    }

    private func find<T>(_ step: String, _ look: () -> T?) async throws -> T {
        var found: T?
        try await wait(step) {
            found = look()
            return found != nil
        }
        return found!
    }

    /// Everything that the second Mac has changed by now is on the App.
    private func arrive(at app: DeviceCoordinator, from mac: E2ESecondMac) async throws {
        let changed = Date()
        try await wait("the second Mac sends its changes", waking: mac.devices) {
            // An earlier status does not know of the change.
            guard let status = mac.devices.sync?.state.status, let last = status.lastSync else { return false }
            return last > changed && status.waitingCount == 0
        }
        // The first new one may have begun before the second Mac had sent everything.
        var fetches: [Date] = []
        try await wait("the App fetches them", waking: app) {
            if let last = app.sync?.state.status?.lastSync, last != fetches.last { fetches.append(last) }
            return fetches.count > 2
        }
    }

    /// As the App copies: the second type tells clipboard managers not to keep it.
    private func copy(_ text: String) throws {
        try begin("the second Mac's copy")
        let pasteboard = settings.pasteboard
        copied = pasteboard.clearContents()
        guard pasteboard.setString(text, forType: .string),
              pasteboard.setString("", forType: .init("org.nspasteboard.ConcealedType")) else { throw E2EDeviceScenarioError.notCopied }
    }

    private func watch(_ devices: DeviceCoordinator, as name: String) {
        let watch = E2ESyncWatch(devices, name: name, note: note)
        watches.append(watch)
        watch.look()
    }

    // MARK: Credentials

    /// What each library starts with, so that a merge plan has something of every kind: one that is the same on both, one that
    /// differs, one that is renamed, one that comes and one that goes.
    nonisolated static func createCredentials(in vault: Vault, isSecondMac: Bool) throws {
        let own: TextCredentialInput = isSecondMac
            ? .init(name: "Office Printer", value: "synthetic-office-printer-value", environmentVariable: "OFFICE_PRINTER_PIN")
            : .init(name: "Analytics Key", value: "synthetic-analytics-value", environmentVariable: "ANALYTICS_KEY")
        let credentials: [TextCredentialInput] = [
            .init(name: "Staging API", value: "synthetic-staging-api-value", environmentVariable: "STAGING_API_KEY"),
            .init(name: "Deploy Token", value: "synthetic-deploy-token-value", environmentVariable: "DEPLOY_TOKEN",
                  permission: isSecondMac ? .hidden : .ask),
            .init(name: "Backup Storage", value: isSecondMac ? "synthetic-backup-value-of-the-second-mac" : "synthetic-backup-value-of-the-app",
                  environmentVariable: "BACKUP_STORAGE_KEY"),
            own,
        ]
        for credential in credentials { _ = try vault.createTextCredential(credential, using: .allow) }
    }
}

/// Where a command failed, and why by names alone: an error could hold a link.
struct E2ESyncFailure: Error, CustomStringConvertible {
    let step: String
    let description: String

    init(step: String, _ error: any Error) {
        let names = E2ESyncWatch.outline(error)
        (self.step, description) = (step, names.isEmpty ? "\(type(of: error))" : names)
    }
}

/// Notes each change of one Mac's sync: what its services are at, the pairing, and the flow of either side.
@MainActor
final class E2ESyncWatch {
    private let name: String
    private let devices: DeviceCoordinator
    private let note: (String) -> Void
    /// The last one. The coordinator lets go of it when its session ends, and its phase says why it did.
    private var pairing: SyncEnrollmentPairing?
    private var noted = ""

    init(_ devices: DeviceCoordinator, name: String, note: @escaping (String) -> Void) {
        (self.devices, self.name, self.note) = (devices, name, note)
    }

    func look() {
        let line = withObservationTracking { describe() } onChange: { [weak self] in
            Task { @MainActor in self?.look() }
        }
        if line != noted { note("\(name): \(line)") }
        noted = line
    }

    private func describe() -> String {
        pairing = devices.syncPairing ?? pairing
        let join = devices.syncJoin?.state
        let parts: [(String, Any?)] = [("sync", devices.sync?.state), ("pairing", pairing?.phase), ("adding", devices.enrollment?.state),
                                       ("joining", join?.step), ("joining waits for", join?.obstacle)]
        return parts.compactMap { part, value in value.map { "\(part)=\(Self.outline($0))" } }.joined(separator: " ")
    }

    /// The names of the enum cases in a value, and nothing else that they hold: that can be a link, a code or a name.
    nonisolated static func outline(_ value: Any) -> String {
        let mirror = Mirror(reflecting: value)
        switch mirror.displayStyle {
        case .optional: return mirror.children.first.map { outline($0.value) } ?? ""
        case .tuple: return mirror.children.map { outline($0.value) }.filter { !$0.isEmpty }.joined(separator: ", ")
        case .enum:
            guard let payload = mirror.children.first else { return "\(value)" }
            let inner = outline(payload.value)
            return (payload.label ?? "") + (inner.isEmpty ? "" : "(\(inner))")
        default: return ""
        }
    }
}

private extension SyncServicesState {
    var status: SyncStatus? { if case .running(let status) = self { status } else { nil } }
}

private extension SyncJoinState.Step {
    var isPlan: Bool { if case .plan = self { true } else { false } }
}

private extension SyncEnrollmentPhase {
    var link: SyncEnrollmentLink? { if case .showingLink(let link) = self { link } else { nil } }

    /// The code that this Mac shows, as the person reads it.
    var code: String? {
        switch self {
        case .showingJoinerCode(let code, _, _), .showingMemberCode(let code, _): code.formatted
        default: nil
        }
    }

    /// The member asks for the code that the joining Mac shows.
    var asksForCode: Bool { if case .enteringJoinerCode = self { true } else { false } }
}
