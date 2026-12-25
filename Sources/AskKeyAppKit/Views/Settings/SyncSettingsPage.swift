import SwiftUI

/// Settings → Devices → Sync on the page, over the model that lives as long as the device coordinator. Nothing where the paired
/// devices are not shown either.
struct SyncSettingsGroup: View {
    @Environment(VaultViewModel.self) private var vault
    /// Opens the page's own dialog, which asks by itself.
    let eraseLocalData: () -> Void

    var body: some View {
        if let model = VaultViewModel.syncSettingsModel {
            SyncSettingsSection(values: model.values(in: vault), actions: actions(of: model))
        }
    }

    private func actions(of model: SyncSettingsViewModel) -> SyncSettingsActions {
        var actions = model.actions
        actions.perform = { if $0 == .eraseLocalData { eraseLocalData() } else { model.perform($0) } }
        return actions
    }
}

/// The visit that the model reads for, and its two sheets. They belong to the page: without rows the group is an empty view,
/// which gets no `onAppear` and would close a sheet. Where the page has no group, nothing reads for it.
struct SyncSettingsVisit: ViewModifier {
    @Environment(VaultViewModel.self) private var vault

    func body(content: Content) -> some View {
        if #available(macOS 26, *) { visited(content) } else { content }
    }

    private func visited(_ content: Content) -> some View {
        let model = VaultViewModel.syncSettingsModel, isJoining = model?.joinValues != nil
        // One sheet for them, so that an Add or a Remove goes on to the recovery key without closing.
        let isAdding = model?.addValues != nil || model?.removeValues != nil || model?.recoveryKeyStage != nil
        return content
            .onAppear { model?.pageOpened(in: vault) }
            .onDisappear { model?.pageClosed() }
            // Only the model closes one: a dismissal that SwiftUI alone reports ends no pairing.
            .sheet(isPresented: Binding(get: { isAdding }, set: { _ in })) {
                if let model { SyncSheetContent(model: model) }
            }
            .sheet(isPresented: Binding(get: { isJoining }, set: { _ in })) {
                if let model { SyncJoinSheetContent(model: model) }
            }
    }
}

/// An Add, a Remove, and the recovery key.
struct SyncSheetContent: View {
    private enum Screen: Equatable {
        case add(SyncAddValues)
        case remove(SyncRemoveValues)
        case recoveryKey(SyncRecoveryKeyStage)

        /// Nothing keeps a new key.
        var withoutKey: Self? {
            switch self {
            case .recoveryKey(.key): nil
            case .remove(let values): if case .recoveryKey(.key) = values.stage { nil } else { self }
            case .add, .recoveryKey: self
            }
        }
    }

    let model: SyncSettingsViewModel
    /// The last screen, kept while the sheet animates away.
    @State private var shown: Screen?
    /// How large the sheet was, for one that closes without its key.
    @State private var size = CGSize.zero

    var body: some View {
        let open = model.addValues.map(Screen.add) ?? model.removeValues.map(Screen.remove) ?? model.recoveryKeyStage.map(Screen.recoveryKey)
        let last = open == nil ? shown : open?.withoutKey
        Group {
            switch open ?? shown {
            case .add(let values): SyncAddSheet(values: values, actions: model.addActions)
            case .remove(let values): SyncRemoveSheet(values: values, actions: model.removeActions)
            case .recoveryKey(let stage): SyncRecoveryKeySheet(stage: stage, actions: model.recoveryKeyActions)
            case nil: Color.clear.frame(width: size.width, height: size.height)
            }
        }
        .onChange(of: last, initial: true) { shown = last }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { size = $0 }
    }
}

private struct SyncJoinSheetContent: View {
    let model: SyncSettingsViewModel
    /// As above.
    @State private var shown: SyncJoinValues?

    var body: some View {
        if let values = model.joinValues ?? shown {
            SyncJoinSheet(values: values, actions: model.joinActions, camera: QRScanMacCamera())
                .onChange(of: values, initial: true) { shown = values }
        }
    }
}
