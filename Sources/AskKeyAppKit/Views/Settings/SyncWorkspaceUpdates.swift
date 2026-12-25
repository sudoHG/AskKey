import AskKeyVault
import SwiftUI

/// Keeps the management window up to date with what sync and agents change, and shows the sheet of a decision. It belongs to
/// the whole window: a page can go away while the sheet that was opened there is still needed.
struct SyncWorkspaceUpdates: ViewModifier {
    @Environment(VaultViewModel.self) private var vault
    let route: CredentialWorkspaceRoute
    @State private var reload = SyncWorkspaceReload()
    private static let changes = NotificationCenter.default.publisher(for: .askKeyCredentialSnapshotDidChange)
        .receive(on: DispatchQueue.main)

    func body(content: Content) -> some View {
        content
            .onReceive(Self.changes) { _ in
                vault.syncDecisions.refresh()
                reload.request()
            }
            .onChange(of: DeviceServicesHost.coordinator?.sync?.state) { _, _ in vault.syncDecisions.refresh() }
            .onChange(of: route, initial: true) { _, route in follow(route) }
            .sheet(isPresented: Binding { vault.syncDecisions.sheet != nil } set: { if !$0 { vault.syncDecisions.close() } }) {
                SyncDecisionSheetView(model: vault.syncDecisions).environment(\.locale, vault.appLocale)
            }
    }

    private func follow(_ route: CredentialWorkspaceRoute) {
        reload.load = { [weak vault] isWelcome in await vault?.reloadChangedCredentials(ifStill: isWelcome) }
        reload.isHeld = route.takesInput
        vault.syncDecisions.refresh()
    }
}

/// Reloads the window's lists after a change, at most once a second.
@MainActor
final class SyncWorkspaceReload {
    /// While an editor or an import is open nothing reloads: a credential that another Mac has deleted would take what was
    /// typed with it.
    var isHeld = false {
        didSet { run() }
    }
    var load: (_ isWelcome: @escaping () -> Bool) async -> Void = { _ in }
    private let interval: Duration
    private var isWanted = false
    private var isRunning = false

    init(interval: Duration = .seconds(1)) {
        self.interval = interval
    }

    func request() {
        isWanted = true
        run()
    }

    private func run() {
        guard isWanted, !isHeld, !isRunning else { return }
        (isWanted, isRunning) = (false, true)
        Task {
            await load { [self] in
                // An editor has opened meanwhile, so the change shows once it closes.
                if isHeld { isWanted = true }
                return !isHeld
            }
            try? await Task.sleep(for: interval)
            isRunning = false
            run()
        }
    }
}

extension CredentialWorkspaceRoute {
    fileprivate var takesInput: Bool {
        switch self {
        case .editor, .fileImport: true
        case .library, .pendingRequests, .accessRecords, .agentAccess, .recycleBin, .templateChooser, .credentialDetail, .settings:
            false
        }
    }
}
