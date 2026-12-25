import AskKeyDevices
import SwiftUI

/// **Add a Mac to Sync** (credential-sync spec → Founding and adding a Mac): the link, the code of the joining Mac, the
/// consent, this Mac's code, and the Add. Until the joining Mac has confirmed, **Cancel** ends the pairing; from then on the
/// sheet can only be closed, and the group in Settings shows how the Add goes on.
struct SyncAddSheet: View {
    let values: SyncAddValues
    let actions: SyncAddActions
    @State private var entry: String
    /// On at first, and kept while an authentication is tried again.
    @State private var usesAllowRemote = true

    init(values: SyncAddValues, actions: SyncAddActions, entry: String = "") {
        (self.values, self.actions, _entry) = (values, actions, State(initialValue: entry))
    }

    var body: some View {
        let _ = AppLanguage.store.resolved
        Group {
            if case .pairing(.showingLink) = values.stage {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    screen(SyncSheetPresentation(values, now: context.date), now: context.date)
                }
            } else {
                screen(SyncSheetPresentation(values, now: .now), now: .now)
            }
        }
        // A code never waits in the field for another screen.
        .onChange(of: values.stage) { entry = "" }
    }

    private func screen(_ sheet: SyncSheetPresentation, now: Date) -> some View {
        SyncSheetFrame(sheet: sheet) {
            switch sheet.content {
            case .link(let link):
                Text(appLocalizedFormat("Expires in %@", FrozenCountdown.format(deadline: link.qrExpiry, now: now)))
                    .font(Theme.Fonts.secondary.monospacedDigit())
                    .foregroundStyle(Theme.textSecondary)
            case .waiting(let mac):
                SyncWait(mac: mac)
            case .progress(let upload):
                ProgressView(value: Double(upload.confirmed), total: Double(upload.total))
                    .tint(Theme.accent)
                    .accessibilityLabel(sheet.message ?? "")
            case .codeEntry(let mac):
                SyncCodeField(entry: $entry, mac: mac, submit: enter)
            case .code(let code):
                SyncCode(code: code)
            case .consent(asksAllowRemote: true):
                SyncAllowRemoteControl(note: SyncAllowRemotePresentation(.on).note, isOn: $usesAllowRemote)
                    .disabled(sheet.isBusy)
            case .none, .linkExpired, .consent, .linkEntry, .codeThenEntry, .confirmation, .plan:
                EmptyView()
            }
        } actions: {
            Spacer(minLength: 0)
            ForEach(Array(sheet.buttons.enumerated()), id: \.offset) { _, button in
                self.button(button, isBusy: sheet.isBusy)
            }
        }
    }

    @ViewBuilder
    private func button(_ button: SyncSheetPresentation.Button, isBusy: Bool) -> some View {
        switch button {
        case .cancel: SyncSheetButton(title: "Cancel", identifier: "cancel", role: .cancel, action: actions.cancel)
        case .close: SyncSheetButton(title: "Close", identifier: "close", role: .cancel, action: actions.close)
        case .done: SyncSheetButton(title: "Done", identifier: "done", role: .primary, action: actions.close)
        case .copyLink(let link):
            SyncSheetButton(title: "Copy Link", identifier: "copy-link", role: .primary) { actions.copy(link) }
        case .renewLink: SyncSheetButton(title: "New Link", identifier: "new-link", role: .primary, action: actions.renew)
        case .enter:
            SyncSheetButton(title: "Confirm", identifier: "confirm", role: .primary, action: enter)
                .disabled(isBusy || !SyncSheetPresentation.isCode(entry))
        case .add:
            SyncSheetButton(title: "Add", identifier: "add", role: .primary) {
                actions.add(values.founds ? usesAllowRemote : nil)
            }
            .disabled(isBusy)
        case .open, .confirm, .merge: EmptyView()
        }
    }

    /// Return and the button may both arrive for one entry, which must not count twice.
    private func enter() {
        guard SyncSheetPresentation.isCode(entry), values.feedback != .authenticating else { return }
        let typed = entry
        entry = ""
        actions.enter(typed)
    }
}
