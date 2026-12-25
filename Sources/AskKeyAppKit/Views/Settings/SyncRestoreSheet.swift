import SwiftUI

/// **Restore from iCloud…** (credential-sync spec → Recovery key, rotation and restore): the key, the library that it opens,
/// what a restore would do, and the restore. Until it replaces something, **Cancel** ends it; from then on the sheet can only
/// be closed.
struct SyncRestoreSheet: View {
    let values: SyncRestoreValues
    let actions: SyncRestoreActions
    @State private var key: String

    init(values: SyncRestoreValues, actions: SyncRestoreActions, key: String = "") {
        (self.values, self.actions, _key) = (values, actions, State(initialValue: key))
    }

    var body: some View {
        let _ = AppLanguage.store.resolved
        Group {
            if case .recoveryKey(let stage) = values.stage {
                SyncRecoveryKeySheet(stage: stage, afterRestore: true, actions: actions.recoveryKey)
            } else {
                let sheet = SyncRecoverySheetPresentation(values)
                SyncRecoverySheetFrame(sheet: sheet, perform: perform, isReady: !typedKey.isEmpty) { content(sheet) }
            }
        }
        // The key stays in the field only until it has opened something.
        .onChange(of: values.stage) { if !isBeforeTheLibrary { key = "" } }
    }

    @ViewBuilder
    private func content(_ sheet: SyncRecoverySheetPresentation) -> some View {
        switch sheet.content {
        case .keyEntry: RecoveryKeyField(entry: entry, submit: open)
        case .working: SyncWait(mac: nil)
        case .library(let library): libraryDetails(library)
        case .preview(let preview, let library):
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                if let library {
                    BackupNotice(text: SyncRecoverySheetPresentation.changedText, isWarning: false)
                        .accessibilityIdentifier("sync-restore-changed")
                    libraryDetails(library)
                }
                GroupedList {
                    BackupCountRow(title: appLocalized("Will be added"), value: preview.added, isEmpty: preview.addsNothing)
                }
                if !preview.lines.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        ForEach(preview.lines, id: \.self) { line($0) }
                    }
                }
            }
        case .none, .newKey, .removal: EmptyView()
        }
    }

    private func libraryDetails(_ library: SyncRecoverySheetPresentation.Library) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            BackupNameLists(lists: library.macs, hugsContent: true)
            line(library.lastActive)
        }
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// The actions get what the person types, and not that the field is cleared.
    private var entry: Binding<String> {
        Binding(get: { key }, set: { text in
            guard text != key else { return }
            key = text
            actions.type(text)
        })
    }

    private var typedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var isBeforeTheLibrary: Bool {
        switch values.stage {
        case .key, .reading: true
        case .library, .preview, .replacing, .foundingStopped, .recoveryKey: false
        }
    }

    private func open() {
        guard !typedKey.isEmpty else { return }
        actions.open(typedKey)
    }

    private func perform(_ button: SyncRecoverySheetPresentation.Button) {
        switch button {
        case .open: open()
        case .review: actions.review()
        case .exportBackup: actions.exportBackup()
        case .restore: actions.restore()
        case .cancel: actions.cancel()
        case .close: actions.close()
        case .back, .later, .lost, .notLost, .remove, .create, .tryAgain, .done: break
        }
    }
}
