import AskKeyAppKit
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import Observation

/// The other side of the Devices screenshots (#288): the E2E App's fake
/// device services and a simulated iPhone in the same process, on the
/// factory from #287. The runner clicks the App's real controls and plays
/// the iPhone and the iCloud account through one-shot fixture commands.
/// The iPhone's code never leaves this process: the step that enters it
/// plays the person typing it, and nothing writes it anywhere. Pairing makes
/// the simulated iPhone an approver (#336). `E2ESyncScenario` adds a second Mac
/// to it, and its commands (#509).
@MainActor
enum E2EDeviceScenario {
    static let scenarioPrefix = "screenshots-devices"
    static let phoneName = "Synthetic iPhone"
    static let commands = ["phone-scan", "phone-reveal", "phone-complete", "phone-poll", "account-signed-out"]

    private static var backend: FakeDeviceServicesBackend?
    private static var phone: SimulatedPairingPhone?
    /// iCloud for sync, in the scenario that has a second Mac.
    private static var server: InMemorySyncServer?
    private(set) static var sync: E2ESyncScenario?
    private static var task: Task<Void, Never>?
    /// Where the scenario that runs writes; nil once it has stopped.
    private static var control: URL?
    private static var transitions: [String] = []

    static func isRequested(_ scenario: String) -> Bool {
        scenario.hasPrefix(scenarioPrefix)
    }

    /// The factory the E2E App passes as `makeDeviceServices`.
    static func makeBackend(for scenario: String) -> FakeDeviceServicesBackend {
        let backend = FakeDeviceServicesBackend(account: .available(userRecordName: "_synthetic-e2e-account"))
        self.backend = backend
        server = scenario == E2ESyncScenario.name ? InMemorySyncServer() : nil
        if let server { backend.sync(with: server, as: E2ESecondMac.appDevice) }
        phone = try? SimulatedPairingPhone(transport: backend.transport, clock: backend.clock)
        return backend
    }

    /// Runs each command once when its file appears, then removes the file
    /// and writes `device-<command>.json` with the outcome.
    static func start(control: URL, sync settings: E2ESyncScenario.Settings) {
        self.control = control
        recordPairingTransitions(control: control)
        if let backend, let server {
            sync = E2ESyncScenario(beside: backend, on: server, settings: settings) { note($0, control: control) }
        }
        let commands = commands + (sync == nil ? [] : E2ESyncScenario.commands.keys.sorted())
        task = Task { @MainActor in
            while !Task.isCancelled {
                for command in commands {
                    let file = control.appendingPathComponent("command-\(command).txt")
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    let answer = control.appendingPathComponent("device-\(command).json")
                    // The one of an earlier run goes first, so that none is there for a command that has been taken up.
                    try? FileManager.default.removeItem(at: answer)
                    try? FileManager.default.removeItem(at: file)
                    var report: [String: Any] = ["command": command]
                    do {
                        try await run(command)
                        report["ok"] = true
                    } catch {
                        report["ok"] = false
                        report["error"] = String(describing: error)
                        report["step"] = (error as? E2ESyncFailure)?.step
                    }
                    guard !Task.isCancelled else { return }
                    if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                        try? data.write(to: answer, options: .atomic)
                    }
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    static func stop() {
        task?.cancel()
        sync?.stop()
        (task, control, sync, server, backend, phone, transitions) = (nil, nil, nil, nil, nil, nil, [])
    }

    /// A pairing state by case name; the end and start-failure reasons in
    /// full, which carry no code, QR payload or name.
    private static func describe(_ state: PairingSheetState) -> String {
        switch state {
        case .ended, .failed: return String(describing: state)
        default: return String(String(describing: state).prefix { $0 != "(" })
        }
    }

    /// Writes `device-transitions.json` with the coordinator's state at
    /// launch and after each change the Devices section reads: pairing by
    /// case name only (the QR payload holds the pairing secret),
    /// availability, account, identity and the number of devices. A failed
    /// capture then shows where the session went.
    private static func recordPairingTransitions(control: URL, reason: String = "launch") {
        guard control == self.control else { return }
        guard let coordinator = DeviceServicesHost.coordinator else { return note("no device coordinator", control: control) }
        let state = coordinator.pairing.map(describe) ?? "none"
        note("\(reason): pairing=\(state) availability=\(coordinator.availability) "
            + "account=\(coordinator.account) identity=\(coordinator.hasIdentity) devices=\(coordinator.devices.count)", control: control)
        withObservationTracking {
            _ = (coordinator.pairing, coordinator.availability, coordinator.account, coordinator.hasIdentity,
                 coordinator.devices.count)
        } onChange: {
            Task { @MainActor in recordPairingTransitions(control: control, reason: "change") }
        }
    }

    private static func note(_ line: String, control: URL) {
        transitions.append("\(Date().timeIntervalSince1970) \(line)")
        let report = ["transitions": transitions]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted]) {
            try? data.write(to: control.appendingPathComponent("device-transitions.json"), options: .atomic)
        }
    }

    private static func run(_ command: String) async throws {
        if let sync, let play = E2ESyncScenario.commands[command] { return try await sync.run(play) }
        guard let coordinator = DeviceServicesHost.coordinator, let phone, let backend else {
            throw E2EDeviceScenarioError.notInstalled
        }
        switch command {
        case "phone-scan":
            guard case .showingQRCode(let text, _) = coordinator.pairing else { throw E2EDeviceScenarioError.noQRCode }
            try await phone.scan(text, name: phoneName)
        case "phone-reveal":
            // The Mac's challenge follows its next poll; the reveal follows the challenge.
            try await repeatUntil { try await phone.poll(); return await phone.shownCode() != nil }
        case "phone-complete":
            // The person types the code the iPhone shows and confirms on the
            // Mac (system authentication is simulated), then on the iPhone.
            guard let code = await phone.shownCode() else { throw E2EDeviceScenarioError.noCode }
            await coordinator.enterPairingCode(code)
            await coordinator.confirmPairing()
            try await phone.confirm()
            try await repeatUntil {
                try await phone.poll()
                await coordinator.refresh()
                if case .paired = coordinator.pairing { return true }
                return false
            }
        case "phone-poll":
            // The iPhone app opens and answers the delivery check.
            try await repeatUntil {
                try await phone.poll()
                await coordinator.refresh()
                if case .reached = coordinator.devices.first?.reachability { return true }
                return false
            }
        case "account-signed-out":
            backend.accountState = .noAccount
            backend.signalAccountChange()
        default:
            throw E2EDeviceScenarioError.unknownCommand
        }
    }

    /// Repeats `step` for up to ten seconds until it reports success.
    private static func repeatUntil(_ step: () async throws -> Bool) async throws {
        for _ in 0..<50 {
            if try await step() { return }
            try await Task.sleep(for: .milliseconds(200))
        }
        throw E2EDeviceScenarioError.timedOut
    }
}

enum E2EDeviceScenarioError: Error {
    case notInstalled, noQRCode, noCode, timedOut, unknownCommand, noSync, noPairing, notCopied
}
