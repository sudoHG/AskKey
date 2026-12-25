import SwiftUI

/// The buttons that `SyncLibraryPresentation` gives a row or a question, each after its spinner while its action runs.
struct SyncGroupButtons: View {
    let buttons: [SyncGroupButton]
    let perform: (SyncGroupAction) -> Void

    var body: some View {
        ForEach(buttons, id: \.identifier) { button in
            if button.hasSpinner { ProgressView().controlSize(.small) }
            Button(button.title, role: button.role == .plain ? nil : .destructive) { perform(button.action) }
                .buttonStyle(SyncGroupButtonStyle(role: button.role))
                .fixedSize()
                .dimmedAndDisabled(!button.isEnabled)
                .accessibilityIdentifier("settings-sync-\(button.identifier)")
        }
    }
}

private struct SyncGroupButtonStyle: ButtonStyle {
    let role: SyncGroupButton.Role

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        switch role {
        case .plain: SecondaryButtonStyle().makeBody(configuration: configuration)
        case .irreversible: SecondaryButtonStyle(irreversible: true).makeBody(configuration: configuration)
        case .danger: FrozenDangerButtonStyle().makeBody(configuration: configuration)
        }
    }
}
