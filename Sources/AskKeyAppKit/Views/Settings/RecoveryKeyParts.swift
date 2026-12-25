import SwiftUI

/// A new recovery key, shown once with **Copy**, for a backup and for sync. VoiceOver reads it here and nowhere else: whoever
/// cannot see it has to write it down too.
struct NewRecoveryKeyView: View {
    let key: String
    let copy: () -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        HStack(alignment: .center, spacing: Theme.Spacing.md) {
            Text(key)
                .font(Theme.Fonts.title.monospaced())
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .accessibilityLabel(key)
                .accessibilityIdentifier("backup-recovery-key")
            Spacer(minLength: 0)
            Button(appLocalized("Copy"), action: copy)
                .buttonStyle(.secondaryAction)
                .accessibilityIdentifier("backup-copy-recovery-key")
        }
        .padding(Theme.Spacing.lg)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).stroke(Theme.separator))
    }
}

/// The field for the last group of a new key, which says that the person has saved it.
struct RecoveryKeyLastGroupField: View {
    @Binding var entry: String
    let submit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = AppLanguage.store.resolved
        CredentialFormField(appLocalized("Type the last group of the key to confirm you saved it")) {
            TextField(appLocalized("Last group"), text: $entry)
                .textFieldStyle(.roundedBorder)
                .font(Theme.Fonts.mono)
                .autocorrectionDisabled()
                .frame(width: 120)
                .focused($isFocused)
                .onSubmit(submit)
                .accessibilityIdentifier("backup-confirm-last-group")
        }
        .onAppear { isFocused = true }
    }
}

/// The field for a recovery key that the person has.
struct RecoveryKeyField: View {
    @Binding var entry: String
    let submit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = AppLanguage.store.resolved
        TextField(appLocalized("Recovery key"), text: $entry)
            .textFieldStyle(.roundedBorder)
            .font(Theme.Fonts.mono)
            .autocorrectionDisabled()
            .focused($isFocused)
            .onSubmit(submit)
            .onAppear { isFocused = true }
            .accessibilityIdentifier("backup-import-recovery-key")
    }
}
