import AppKit
import SwiftUI
import AskKeyBroker
import AskKeyVault

/// What replacing an existing credential from an import keeps and changes,
/// shown before the system authentication that confirms it.
struct FrozenImportReplacementPresentation: Equatable {
    static var keepsHelp: String {
        appLocalized("Replacing keeps the current permission, expiry and delivery. You can change them on the credential page.")
    }
    static var allowWarning: String { appLocalized("Agents can use the new items without asking you.") }

    let permission: CredentialPermission
    let expiryText: String?
    let changes: [CredentialImportReplacement.Change]
    /// A new item an Allow credential hands to agents without asking.
    let callsOutAllow: Bool

    init(existing: ManagedTextCredential, imported: [CredentialComponentInput]) {
        permission = existing.permission
        expiryText = existing.expiresAt.map(FrozenEditorMoreSettingsPresentation.expiryText)
        changes = CredentialImportReplacement.changes(imported, replacing: existing)
        callsOutAllow = existing.permission == .allowed
            && changes.contains { $0.isNew && $0.delivery != .none }
    }

    static func line(for change: CredentialImportReplacement.Change) -> ApprovalLine {
        ApprovalLine(format: "%@", code: [change.name]) + ApprovalLine(" · ") + ApprovalCopy.delivery(change.delivery)
    }

    static func tag(for change: CredentialImportReplacement.Change) -> ApprovalTag {
        change.isNew ? .new : .changed
    }
}

/// The existing credential's permission and expiry, read-only: replacing keeps them.
struct FrozenImportReplacementPolicy: View {
    let presentation: FrozenImportReplacementPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            CredentialFormField(appLocalized("Agent Permission")) {
                CredentialPermissionPicker(permission: .constant(presentation.permission))
                    .disabled(true)
            }
            if let expiryText = presentation.expiryText {
                CredentialFormField(appLocalized("Expires")) {
                    TextField(appLocalized("Expires"), text: .constant(expiryText))
                        .textFieldStyle(.roundedBorder)
                        .labelsHidden()
                        .frame(width: 160)
                        .disabled(true)
                        .accessibilityIdentifier("credential-import-replacement-expiry")
                }
            }
            Text(FrozenImportReplacementPresentation.keepsHelp)
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
        }
    }
}

/// New items and items delivered differently after the replacement.
struct FrozenImportReplacementChanges: View {
    let presentation: FrozenImportReplacementPresentation

    var body: some View {
        if !presentation.changes.isEmpty {
            CredentialFormField(appLocalized("Delivery")) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(presentation.changes.enumerated()), id: \.offset) { index, change in
                        ApprovalLineText(
                            line: FrozenImportReplacementPresentation.line(for: change),
                            tag: FrozenImportReplacementPresentation.tag(for: change)
                        )
                        .font(Theme.Fonts.secondary)
                        .padding(.horizontal, Theme.Spacing.lg)
                        .padding(.vertical, Theme.Spacing.md)
                        .overlay(alignment: .top) {
                            if index > 0 { Rectangle().fill(Theme.separator).frame(height: 1) }
                        }
                    }
                }
                .credentialGroupedListStyle()
                if presentation.callsOutAllow {
                    HStack(alignment: .top, spacing: 10) {
                        Text("⚠︎").foregroundStyle(Theme.warning)
                        Text(FrozenImportReplacementPresentation.allowWarning)
                            .font(Theme.Fonts.secondary)
                            .foregroundStyle(Theme.text)
                    }
                    .padding(Theme.Spacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.warningSubtle, in: .rect(cornerRadius: 9))
                }
            }
        }
    }
}
