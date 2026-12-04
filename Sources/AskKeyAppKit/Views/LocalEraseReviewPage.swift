import SwiftUI

/// Shown in place of management while an erase journal the App could not
/// verify exists. Nothing is deleted until the owner chooses Erase and passes
/// system authentication; Keep removes the journal and keeps the library.
struct LocalEraseReviewPage: View {
    @Environment(VaultViewModel.self) private var vault
    @State private var isErasing = false

    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(Theme.Icon.lockedState)
                .foregroundStyle(Theme.warning)
                .accessibilityHidden(true)
            Text(appLocalized("Ask Key Can't Verify an Erase Request"))
                .font(Theme.Fonts.headline)
                .foregroundStyle(Theme.text)
                .multilineTextAlignment(.center)
            Text(appLocalized("Agent access stays off until you choose."))
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            HStack(spacing: Theme.Spacing.sm) {
                Button(appLocalized("Keep Library")) { vault.keepLibraryAfterUnverifiedErase() }
                    .buttonStyle(.secondaryAction)
                    .accessibilityIdentifier("erase-review-keep")
                Button(appLocalized("Authenticate and Erase"), role: .destructive) {
                    isErasing = true
                    Task {
                        await vault.confirmUnverifiedLocalErase()
                        isErasing = false
                    }
                }
                .buttonStyle(FrozenDangerButtonStyle())
                .accessibilityIdentifier("erase-review-erase")
            }
            .disabled(isErasing)
            .padding(.top, Theme.Spacing.xs)
        }
        .padding(Theme.Spacing.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityIdentifier("erase-review")
    }
}
