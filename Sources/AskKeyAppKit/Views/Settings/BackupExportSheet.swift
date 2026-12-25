import SwiftUI

/// The recovery key, shown once before the backup file is written. The person
/// re-enters its last group to continue to the save panel.
struct BackupExportSheet: View {
    @Bindable var flow: BackupExportFlow
    let onClose: () -> Void

    var body: some View {
        BackupSheetLayout(
            title: appLocalized("Save Your Recovery Key"),
            message: appLocalized("This key opens the backup file. Ask Key doesn't keep it and can't recover it. If you lose it, nobody can open this backup, not even you.")
        ) {
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                NewRecoveryKeyView(key: flow.recoveryKey ?? "") { flow.copyRecoveryKey() }
                BackupNotice(text: appLocalized("Store the key in a password manager or on paper, apart from the backup file. Anyone with both can read every credential in it, including Hidden ones and private notes."))
                RecoveryKeyLastGroupField(entry: $flow.confirmation, submit: save)
                if let error = flow.errorMessage {
                    BackupErrorText(text: error)
                }
            }
        } actions: {
            Spacer(minLength: 0)
            Button(appLocalized("Cancel")) {
                flow.cancel()
                onClose()
            }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("backup-export-cancel")
            Button(appLocalized("Save Backup…"), action: save)
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .keyboardShortcut(.defaultAction)
                .disabled(!flow.isConfirmed)
                .accessibilityIdentifier("backup-export-save")
        }
        .controlSize(.large)
        .onChange(of: flow.confirmation) { _, _ in flow.noteActivity() }
    }

    private func save() {
        guard flow.isConfirmed else { return }
        if flow.save() { onClose() }
    }
}
