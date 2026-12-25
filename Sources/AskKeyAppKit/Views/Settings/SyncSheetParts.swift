import AskKeyDevices
import SwiftUI

/// The frame of both sheets: the backup sheets' own, with the screen's feedback in a line of its own that is there from the
/// start, so that nothing moves when it is said. The short steps are equally tall, so that the sheet stays as it is from one
/// to the next.
struct SyncSheetFrame<Content: View, Actions: View>: View {
    let sheet: SyncSheetPresentation
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        BackupSheetLayout(title: sheet.title, message: sheet.message) {
            if sheet.content != .none {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    content
                    if sheet.keepsFeedbackLine || sheet.feedback != nil { SyncFeedbackLine(feedback: sheet.feedback) }
                }
                .frame(maxWidth: .infinity, minHeight: SyncSheetMetrics.stepHeight, alignment: .topLeading)
            }
        } actions: {
            actions
        }
        .controlSize(.large)
        .interactiveDismissDisabled()
    }
}

/// What the last action came to. Nil keeps the line's place.
struct SyncFeedbackLine: View {
    let feedback: DevicesPresentation.Notice?

    var body: some View {
        Text(feedback?.text ?? " ")
            .font(Theme.Fonts.secondary)
            .foregroundStyle(feedback?.isWarning == true ? Theme.warning : Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(feedback == nil)
            .accessibilityIdentifier("sync-feedback")
    }
}

enum SyncSheetMetrics {
    /// The camera of the other Mac reads it, from farther away than an iPhone is held.
    static let qrSize: CGFloat = 320
    /// What the tallest of the short steps takes, a founder's consent with the switch and the feedback.
    static let stepHeight: CGFloat = 60
    /// A spinner's, which leaves the feedback its line below it.
    static let waitHeight: CGFloat = 32
}

extension SyncSheetPresentation {
    /// The screens on which the person does something that can fail or takes a while.
    fileprivate var keepsFeedbackLine: Bool {
        switch content {
        case .linkEntry, .codeEntry, .codeThenEntry, .consent, .confirmation, .plan: true
        case .none, .link, .linkExpired, .waiting, .progress, .code: false
        }
    }
}

/// A code to read out. VoiceOver reads the sentence above it, which names the Mac where it belongs, and never the digits.
struct SyncCode: View {
    let code: PairingCode

    var body: some View {
        Text(code.formatted)
            .font(Theme.Fonts.title.monospacedDigit())
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity)
            .padding(Theme.Spacing.lg)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).stroke(Theme.separator))
            .accessibilityHidden(true)
    }
}

/// The field for a code, as in the phone's pairing sheet: no one-time-code field, no autofill and no completion, and never
/// cut short. VoiceOver hears which Mac shows the code, and what is typed is no accessibility value.
struct SyncCodeField: View {
    @Binding var entry: String
    let mac: String
    let submit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        let _ = AppLanguage.store.resolved
        TextField(appLocalized("6 digits"), text: $entry)
            .textFieldStyle(.roundedBorder)
            .font(Theme.Fonts.headline.monospacedDigit())
            .textContentType(nil)
            .autocorrectionDisabled()
            .frame(width: 180)
            .focused($isFocused)
            .onSubmit(submit)
            .onAppear { isFocused = true }
            .accessibilityLabel(SyncSheetPresentation.entryLabel(mac))
            .accessibilityValue("")
            .accessibilityIdentifier("sync-code-entry")
    }
}

/// The other Mac by its name, or the spinner alone while nobody knows it.
struct SyncWait: View {
    let mac: String?

    var body: some View {
        if let mac {
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                Image(systemName: DevicesPresentation.platformSymbol(.macOS))
                    .font(Theme.Icon.inlineStatus)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(mac)
                    .font(Theme.Fonts.body.weight(.semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                ProgressView().controlSize(.small)
            }
            .padding(Theme.Spacing.md)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).stroke(Theme.separator))
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: SyncSheetMetrics.waitHeight)
        }
    }
}

/// **Use Allow from other Macs** with its note.
struct SyncAllowRemoteControl: View {
    let note: DevicesPresentation.Notice
    @Binding var isOn: Bool

    var body: some View {
        let _ = AppLanguage.store.resolved
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text(appLocalized("Use Allow from other Macs"))
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.text)
                Text(note.text)
                    .font(Theme.Fonts.secondary)
                    .foregroundStyle(note.isWarning ? Theme.warning : Theme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Spacing.md)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.regular)
                .tint(Theme.accent)
                .accessibilityLabel(appLocalized("Use Allow from other Macs"))
                .accessibilityIdentifier("sync-allow-remote")
        }
    }
}

/// The buttons of the sheets, each with its place in the keyboard: **Cancel** and **Close** on Escape, the primary action on
/// Return, and a dangerous one on neither.
struct SyncSheetButton: View {
    enum Role {
        case plain, cancel, primary, danger
    }

    let title: String
    let identifier: String
    let role: Role
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let _ = AppLanguage.store.resolved
        let button = Button(appLocalized(title), role: role == .danger ? .destructive : nil, action: action)
            .accessibilityIdentifier("sync-\(identifier)")
        switch role {
        case .plain: button
        case .cancel: button.keyboardShortcut(.cancelAction)
        case .primary: button.buttonStyle(.borderedProminent).tint(Theme.accent).keyboardShortcut(.defaultAction)
        case .danger: button.buttonStyle(FrozenDangerButtonStyle()).opacity(isEnabled ? 1 : 0.45)
        }
    }
}
