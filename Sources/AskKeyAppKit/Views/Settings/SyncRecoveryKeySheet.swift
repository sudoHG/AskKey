import SwiftUI

/// **Create…** and **Replace…** of the recovery key (credential-sync spec → Recovery key, rotation and restore). A Remove and
/// a restore end with the same screens.
struct SyncRecoveryKeySheet: View {
    let stage: SyncRecoveryKeyStage
    var afterRestore = false
    let actions: SyncRecoveryKeyActions
    var lastGroup = ""

    var body: some View {
        let _ = AppLanguage.store.resolved
        let sheet = SyncRecoverySheetPresentation(stage, afterRestore: afterRestore)
        SyncRecoverySheetFrame(sheet: sheet, perform: perform) {
            switch sheet.content {
            case .working: SyncWait(mac: nil)
            case .newKey(let new): SyncNewKey(new: new, actions: actions, lastGroup: lastGroup)
            case .none, .removal, .keyEntry, .library, .preview: EmptyView()
            }
        }
    }

    private func perform(_ button: SyncRecoverySheetPresentation.Button) {
        switch button {
        case .create: actions.create()
        case .later: actions.later()
        case .tryAgain: actions.tryAgain()
        case .done: actions.done()
        case .close: actions.close()
        case .back, .exportBackup, .cancel, .lost, .notLost, .remove, .open, .review, .restore: break
        }
    }
}

/// What is typed goes with the key.
private struct SyncNewKey: View {
    let new: SyncShownRecoveryKey
    let actions: SyncRecoveryKeyActions
    @State var lastGroup: String

    var body: some View {
        // A separate view keeps its body across the parent's redraw, so it subscribes to the language itself.
        let _ = AppLanguage.store.resolved
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            NewRecoveryKeyView(key: new.key.groupedText, copy: actions.copy)
            RecoveryKeyLastGroupField(entry: $lastGroup) { if new.isConfirmed { actions.done() } }
        }
        .onChange(of: lastGroup) { actions.type(lastGroup) }
    }
}
