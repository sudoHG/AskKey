import AskKeyDevices
import SwiftUI

/// **Join a Synced Library** (credential-sync spec → Joining and the merge plan): the link, both codes, the wait for the
/// library, the merge plan and the merge. Until this Mac has confirmed, **Cancel** ends the pairing; from then on the sheet
/// can only be closed, and the group in Settings shows how the join goes on.
struct SyncJoinSheet: View {
    let values: SyncJoinValues
    let actions: SyncJoinActions
    @State private var link: String
    @State private var entry: String
    /// On at first, and kept while an authentication is tried again or the plan changes.
    @State private var usesAllowRemote = true
    @FocusState private var isLinkFocused: Bool

    init(values: SyncJoinValues, actions: SyncJoinActions, link: String = "", entry: String = "") {
        (self.values, self.actions) = (values, actions)
        (_link, _entry) = (State(initialValue: link), State(initialValue: entry))
    }

    var body: some View {
        let _ = AppLanguage.store.resolved
        let sheet = SyncSheetPresentation(values)
        SyncSheetFrame(sheet: sheet) {
            content(sheet)
        } actions: {
            // Another way to enter the link, so apart from what ends or continues this one.
            if sheet.buttons.contains(.scan) {
                SyncSheetButton(title: "Scan QR Code…", identifier: "scan", role: .plain, action: actions.scan)
            }
            Spacer(minLength: 0)
            ForEach(Array(sheet.buttons.enumerated()), id: \.offset) { _, button in
                self.button(button, isBusy: sheet.isBusy)
            }
        }
        // A code never waits in the field for another screen.
        .onChange(of: values.stage) { entry = "" }
    }

    @ViewBuilder
    private func content(_ sheet: SyncSheetPresentation) -> some View {
        switch sheet.content {
        case .linkEntry:
            TextField(sheet.message ?? "", text: $link, prompt: Text(verbatim: ""))
                .textFieldStyle(.roundedBorder)
                .font(Theme.Fonts.mono)
                .autocorrectionDisabled()
                .focused($isLinkFocused)
                .onSubmit(open)
                .onAppear { isLinkFocused = true }
                .accessibilityIdentifier("sync-link-entry")
        case .waiting(let mac):
            SyncWait(mac: mac)
        case .codeThenEntry(let code, let mac):
            VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
                SyncCode(code: code)
                CredentialFormField(appLocalized("Then enter the code it shows.")) {
                    SyncCodeField(entry: $entry, mac: mac, submit: enter)
                }
            }
        case .plan(let plan, let isChanged):
            SyncMergePlanContent(plan: plan, isChanged: isChanged, usesAllowRemote: $usesAllowRemote)
                .disabled(sheet.isBusy)
        case .none, .confirmation, .link, .linkExpired, .progress, .codeEntry, .code, .consent:
            EmptyView()
        }
    }

    @ViewBuilder
    private func button(_ button: SyncSheetPresentation.Button, isBusy: Bool) -> some View {
        switch button {
        case .cancel: SyncSheetButton(title: "Cancel", identifier: "cancel", role: .cancel, action: actions.cancel)
        case .close: SyncSheetButton(title: "Close", identifier: "close", role: .cancel, action: actions.close)
        case .done: SyncSheetButton(title: "Done", identifier: "done", role: .primary, action: actions.close)
        case .open:
            SyncSheetButton(title: "Continue", identifier: "continue", role: .primary, action: open).disabled(typedLink.isEmpty)
        case .enter:
            SyncSheetButton(title: "Confirm", identifier: "confirm", role: .primary, action: enter)
                .disabled(isBusy || !SyncSheetPresentation.isCode(entry))
        case .confirm:
            SyncSheetButton(title: "Confirm", identifier: "confirm", role: .primary, action: actions.confirm).disabled(isBusy)
        case .merge:
            SyncSheetButton(title: "Merge", identifier: "merge", role: .primary) { actions.merge(usesAllowRemote) }
                .disabled(isBusy)
        case .scan, .copyLink, .add: EmptyView()
        }
    }

    private var typedLink: String { link.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func open() {
        guard !typedLink.isEmpty else { return }
        actions.open(typedLink)
    }

    /// Return and the button may both arrive for one entry, which must not count twice.
    private func enter() {
        guard SyncSheetPresentation.isCode(entry), values.feedback != .authenticating else { return }
        let typed = entry
        entry = ""
        actions.enter(typed)
    }
}
