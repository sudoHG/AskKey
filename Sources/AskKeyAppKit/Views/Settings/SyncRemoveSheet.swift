import SwiftUI

/// **Remove…** of one Mac (credential-sync spec → Removal): whether it is lost, what becomes of the Macs that it added and of
/// the recovery key, the Remove, and a new key where one is due.
struct SyncRemoveSheet: View {
    let values: SyncRemoveValues
    let actions: SyncRemoveActions

    var body: some View {
        let _ = AppLanguage.store.resolved
        if case .recoveryKey(let stage) = values.stage {
            SyncRecoveryKeySheet(stage: stage, actions: actions.recoveryKey)
        } else {
            let sheet = SyncRecoverySheetPresentation(values)
            SyncRecoverySheetFrame(sheet: sheet, perform: perform) {
                switch sheet.content {
                case .working: SyncWait(mac: nil)
                case .removal(let removal): content(removal).disabled(sheet.isBusy)
                case .none, .newKey, .keyEntry, .library, .preview: EmptyView()
                }
            }
        }
    }

    private func content(_ removal: SyncRecoverySheetPresentation.Removal) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            BackupNameLists(lists: removal.added, hugsContent: true)
            if let sentence = removal.clearedKey { self.sentence(sentence) }
            if let choice = removal.choice {
                CredentialFormField(appLocalized("Recovery key")) {
                    FrozenSegmentedControl(options: removal.choices.map { ($0, title(of: $0)) },
                                           selection: Binding { choice } set: { actions.choose($0) })
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("sync-key-choice")
            }
            if removal.withoutKey != .never {
                // Its place is kept, so that the choice moves nothing.
                sentence(SyncLibraryPresentation.withoutKey)
                    .opacity(removal.withoutKey == .stands ? 1 : 0)
                    .accessibilityHidden(removal.withoutKey != .stands)
            }
        }
    }

    private func title(of choice: SyncRecoveryKeyChoice) -> String {
        switch choice {
        case .keep: appLocalized("Keep")
        case .clear: appLocalized("Clear")
        case .replace: appLocalized("Replace…")
        }
    }

    private func sentence(_ text: String) -> some View {
        Text(text)
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func perform(_ button: SyncRecoverySheetPresentation.Button) {
        switch button {
        case .lost: actions.answer(true)
        case .notLost: actions.answer(false)
        case .back: actions.back()
        case .remove: actions.remove()
        case .cancel: actions.cancel()
        case .close: actions.close()
        case .exportBackup, .later, .create, .tryAgain, .open, .review, .done, .restore: break
        }
    }
}
