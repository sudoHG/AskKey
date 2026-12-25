import SwiftUI

/// Settings → Devices → Sync on the page, over the model that lives as long as the device coordinator. Nothing where the paired
/// devices are not shown either.
struct SyncSettingsGroup: View {
    @Environment(VaultViewModel.self) private var vault

    var body: some View {
        if let model = VaultViewModel.syncSettingsModel {
            SyncSettingsSection(values: model.values(in: vault), actions: model.actions)
        }
    }
}

/// The visit that the model reads for, and the sheet. Both belong to the page: without rows the group is an empty view, which
/// gets no `onAppear` and would close a sheet. Where the page has no group, nothing reads for it.
struct SyncSettingsVisit: ViewModifier {
    @Environment(VaultViewModel.self) private var vault

    func body(content: Content) -> some View {
        if #available(macOS 26, *) { visited(content) } else { content }
    }

    private func visited(_ content: Content) -> some View {
        let model = VaultViewModel.syncSettingsModel, isPresented = model?.addValues != nil
        return content
            .onAppear { model?.pageOpened(in: vault) }
            .onDisappear { model?.pageClosed() }
            // Only the model closes it: a dismissal that SwiftUI alone reports ends no pairing.
            .sheet(isPresented: Binding(get: { isPresented }, set: { _ in })) {
                if let model { SyncAddSheetContent(model: model) }
            }
    }
}

private struct SyncAddSheetContent: View {
    let model: SyncSettingsViewModel
    /// The last screen, kept while the sheet animates away.
    @State private var shown: SyncAddValues?

    var body: some View {
        if let values = model.addValues ?? shown {
            SyncAddSheet(values: values, actions: model.addActions)
                .onChange(of: values, initial: true) { shown = values }
        }
    }
}
