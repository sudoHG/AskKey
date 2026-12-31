import AppKit
import AskKeyBroker
import AskKeyVault

@MainActor
final class InstallLaunch: NSObject, NSApplicationDelegate {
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
                    validSignature: InstallSignature.isValid, quit: Self.quit, open: Self.open
                )
                await offer.run { alert in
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

    private static func running(at url: URL) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: OfficialInstallTopology.productionBundleIdentifier)
            .filter {
                !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                    && $0.bundleURL?.standardizedFileURL.path == url.path
            }
    }

    private static func quit(_ url: URL, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        for app in running(at: url) { app.terminate() }
        while !running(at: url).isEmpty {
            let remaining = ContinuousClock.now.duration(to: deadline)
            guard remaining > .zero else { return false }
            do { try await Task.sleep(for: min(.milliseconds(100), remaining)) }
            catch { return false }
        }
        return true
    }

    private static func open(_ url: URL) async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        // Do not let Launch Services reopen this process with the same bundle ID.
        configuration.allowsRunningApplicationSubstitution = false
        configuration.promptsUserIfNeeded = false
        let opened = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        guard opened.bundleURL?.standardizedFileURL.path == url.path else {
            throw CocoaError(.fileReadUnknown)
        }
    }
}

extension InstallOffer.Alert {
    @MainActor func makeAlert() -> NSAlert {
        let alert = NSAlert()
        switch self {
        case .install:
            alert.messageText = appLocalized("Install Ask Key in Applications?")
            alert.addButton(withTitle: appLocalized("Install"))
        case .update:
            alert.messageText = appLocalized("Update Ask Key in Applications?")
            alert.addButton(withTitle: appLocalized("Update"))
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
