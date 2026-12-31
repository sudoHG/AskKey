import AppKit
import AskKeyBroker
import AskKeyVault

@MainActor
final class InstallLaunch: NSObject, NSApplicationDelegate {
    nonisolated static let argument = "--opened-by-installer"

    static func handleIfNeeded() -> Bool {
        let topology = OfficialInstallTopology.decide(
            bundleURL: Bundle.main.bundleURL, isDevelopmentBuild: VaultConfiguration.isDevelopmentBuild
        )
        guard handles(topology, info: Bundle.main.infoDictionary ?? [:],
                      authenticating: ManagementAuthenticationSubprocess.isActive) else { return false }

        // The login item event is only current in applicationDidFinishLaunching.
        // This process never constructs the SwiftUI app or its delegate.
        let application = NSApplication.shared
        let delegate = InstallLaunch()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
        return true
    }

    static func handles(_ topology: OfficialInstallDecision, info: [String: Any], authenticating: Bool) -> Bool {
        topology == .relocatedOrRenamed && !authenticating
            && info["CFBundleIdentifier"] as? String == OfficialInstallTopology.productionBundleIdentifier
            && info["AskKeyLocalTesting"] == nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let source = AppLaunchSource(event: NSAppleEventManager.shared().currentAppleEvent,
                                     arguments: CommandLine.arguments)
        Task { @MainActor in
            await Self.handle(source) {
                let destination = URL(fileURLWithPath: OfficialInstallTopology.canonicalAppPath, isDirectory: true)
                let offer = InstallOffer(
                    applications: destination.deletingLastPathComponent(),
                    runningBundle: Bundle.main.bundleURL,
                    runningVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                    validSignature: InstallSignature.isValid, isRunning: { !Self.running().isEmpty },
                    quit: Self.quit, open: { try await Self.open($0) }
                )
                let openedByInstaller = CommandLine.arguments.dropFirst().contains(Self.argument)
                await offer.run(openedByInstaller: openedByInstaller) { alert in
                    NSApp.activate(ignoringOtherApps: true)
                    return alert.makeAlert().runModal() == .alertFirstButtonReturn
                }
            }
            NSApp.terminate(nil)
        }
    }

    static func handle(_ source: AppLaunchSource, offer: () async -> Void) async {
        if source == .active { await offer() }
    }

    static func running(
        excluding ownPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        applications: (String) -> [NSRunningApplication] = NSRunningApplication.runningApplications(withBundleIdentifier:)
    ) -> [NSRunningApplication] {
        // Translocated copies have different paths but share the library lock.
        applications(OfficialInstallTopology.productionBundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier != ownPID }
    }

    private static func quit(timeout: Duration) async -> InstallOffer.QuitResult {
        let copies = running()
        guard !copies.isEmpty else { return .notRunning }
        let deadline = ContinuousClock.now + timeout
        for app in copies { app.terminate() }
        while copies.contains(where: { !$0.isTerminated }) {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return .stillRunning }
            do { try await Task.sleep(for: min(.milliseconds(100), remaining)) }
            catch { return .stillRunning }
        }
        return .quit
    }

    static func open(
        _ url: URL,
        launch: (URL, NSWorkspace.OpenConfiguration) async throws -> NSRunningApplication = {
            try await NSWorkspace.shared.openApplication(at: $0, configuration: $1)
        }
    ) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        // Do not let Launch Services reopen this process with the same bundle ID.
        configuration.allowsRunningApplicationSubstitution = false
        configuration.arguments = [argument]
        _ = try await launch(url, configuration)
    }
}

extension InstallOffer.Alert {
    @MainActor func makeAlert() -> NSAlert {
        let alert = NSAlert()
        switch self {
        case .install:
            alert.messageText = appLocalized("Install Ask Key in Applications?")
            alert.addButton(withTitle: appLocalized("Install"))
        case .update, .updateRunning:
            alert.messageText = appLocalized("Update Ask Key in Applications?")
            if self == .updateRunning {
                alert.informativeText = appLocalized("Ask Key will quit first. Requests in progress will end.")
            }
            alert.addButton(withTitle: appLocalized("Update"))
        case .openFromApplications:
            alert.messageText = appLocalized("Open Ask Key from Applications.")
        case .differentApp:
            alert.messageText = appLocalized("\"Ask Key.app\" in Applications is a different app. Move it away, then try again.")
        case .stillRunning:
            alert.messageText = appLocalized("Quit Ask Key, then try again.")
        case .failed:
            alert.messageText = appLocalized("Ask Key could not be installed. Drag it to Applications instead.")
        }
        let quit = alert.addButton(withTitle: appLocalized("Quit"))
        if alert.buttons.count > 1 { quit.keyEquivalent = "\u{1b}" }
        return alert
    }
}
