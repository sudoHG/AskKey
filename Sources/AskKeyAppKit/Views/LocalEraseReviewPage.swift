import SwiftUI

/// Shown in place of management while an erase journal is left. For a
/// journal the App could not verify, nothing is deleted until the owner
/// types the confirmation word and passes system authentication, as in
/// Settings' erase; Keep removes the journal. Once an erase the owner
/// confirmed has begun, only continuing it, after system authentication,
/// is offered.
struct LocalEraseReviewPage: View {
    @Environment(VaultViewModel.self) private var vault
    @State private var isWorking = false
    @State private var eraseWord = FrozenEraseConfirmationPresentation.initialText

    var body: some View {
        let unfinished = vault.localEraseReviewMode == .unfinished
        VStack(spacing: Theme.Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Theme.Icon.lockedState)
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(appLocalized(unfinished ? "The Erase Didn't Finish" : "Ask Key Can't Verify an Erase Request"))
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            Text(appLocalized(unfinished ? "Agent access stays off until the erase finishes."
                                         : "Agent access stays off until you choose."))
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            if !unfinished {
                VStack(spacing: Theme.Spacing.xs) {
                    Text(FrozenEraseConfirmationPresentation.label)
                        .font(Theme.Fonts.secondary)
                        .foregroundStyle(Theme.textSecondary)
                    TextField(FrozenEraseConfirmationPresentation.placeholder, text: $eraseWord)
                        .textFieldStyle(.roundedBorder)
                        .font(Theme.Fonts.mono)
                        .frame(maxWidth: 200)
                        .accessibilityIdentifier("erase-review-confirmation")
                }
                .padding(.top, Theme.Spacing.xs)
            }
            HStack(spacing: Theme.Spacing.sm) {
                if !unfinished {
                    Button(appLocalized("Keep Library")) {
                        run { await vault.keepLibraryAfterUnverifiedErase() }
                    }
                    .buttonStyle(.secondaryAction)
                    .accessibilityIdentifier("erase-review-keep")
                }
                Button(appLocalized("Authenticate and Erase"), role: .destructive) {
                    let word = eraseWord
                    run {
                        if unfinished {
                            await vault.retryUnfinishedLocalErase()
                        } else {
                            await vault.confirmUnverifiedLocalErase(confirmation: word)
                        }
                    }
                }
                .buttonStyle(FrozenDangerButtonStyle())
                .disabled(!unfinished && !FrozenEraseConfirmationPresentation.accepts(eraseWord))
                .accessibilityIdentifier("erase-review-erase")
            }
            .disabled(isWorking)
            .padding(.top, Theme.Spacing.xs)
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("erase-review")
    }

    private func run(_ action: @escaping @MainActor () async -> Void) {
        isWorking = true
        Task {
            await action()
            isWorking = false
        }
    }
}
