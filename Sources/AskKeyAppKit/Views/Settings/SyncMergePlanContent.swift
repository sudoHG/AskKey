import SwiftUI

/// The merge plan: how many credentials go where, then by name those that change, and Use Allow from other Macs.
struct SyncMergePlanContent: View {
    let plan: SyncMergePlanValues
    let isChanged: Bool
    @Binding var usesAllowRemote: Bool
    /// The lists scroll from here on, so that the sheet stays within the window.
    private static let unscrolledRows = 9
    private static let listHeight: CGFloat = 220
    private static let nameWidth: CGFloat = 180

    var body: some View {
        let _ = AppLanguage.store.resolved
        VStack(alignment: .leading, spacing: Theme.Spacing.lg) {
            if isChanged {
                BackupNotice(text: appLocalized("Something changed. Review the merge again."), isWarning: false)
                    .accessibilityIdentifier("sync-merge-changed")
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                ForEach(plan.counts, id: \.self) { count in
                    Text(count)
                        .font(Theme.Fonts.body)
                        .foregroundStyle(Theme.text)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if plan.listedRows > Self.unscrolledRows {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: Theme.Spacing.md) { lists }
                }
                .frame(height: Self.listHeight)
            } else if plan.listedRows > 0 {
                // Not lazy: a lazy stack guesses its height, and the sheet would take the guess.
                VStack(alignment: .leading, spacing: Theme.Spacing.md) { lists }
            }
            SyncAllowRemoteControl(note: SyncAllowRemotePresentation(.on).note, isOn: $usesAllowRemote)
        }
    }

    @ViewBuilder
    private var lists: some View {
        if !plan.renamed.isEmpty {
            list(appLocalized("Renamed"), id: "renamed") {
                ForEach(Array(plan.renamed.enumerated()), id: \.offset) { _, renamed in
                    HStack(spacing: Theme.Spacing.sm) {
                        name(renamed.old)
                        Image(systemName: "arrow.right")
                            .font(Theme.Fonts.caption)
                            .foregroundStyle(Theme.textSecondary)
                            .accessibilityHidden(true)
                        name(renamed.new)
                    }
                }
            }
        }
        if !plan.changed.isEmpty {
            list(appLocalized("Different settings; after the merge:"), id: "changed") {
                ForEach(Array(plan.changed.enumerated()), id: \.offset) { _, changed in
                    let summary = changed.summary(usesAllowRemote: usesAllowRemote)
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.lg) {
                        // A long summary leaves the name enough room to be told from the others.
                        name(changed.name).frame(minWidth: Self.nameWidth, alignment: .leading)
                        Spacer(minLength: 0)
                        Text(summary)
                            .font(Theme.Fonts.secondary)
                            .foregroundStyle(Theme.textSecondary)
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .fixedSize(horizontal: false, vertical: true)
                            .layoutPriority(1)
                            .help(summary)
                    }
                }
            }
        }
        ForEach(SyncNotSyncedCredential.lists(plan.notSynced)) { names in
            list(names.title ?? "", id: names.id) {
                ForEach(Array(names.names.enumerated()), id: \.offset) { _, text in name(text) }
            }
        }
    }

    private func list(_ title: String, id: String, @ViewBuilder rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
            Text(title)
                .font(Theme.Fonts.secondary.weight(.semibold))
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            rows()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sync-merge-\(id)")
    }

    private func name(_ name: String) -> some View {
        Text(name)
            .font(Theme.Fonts.body)
            .foregroundStyle(Theme.text)
            .lineLimit(1)
            .truncationMode(.middle)
            .help(name)
    }
}

extension SyncMergePlanValues {
    /// About how many rows the lists take, their titles included.
    var listedRows: Int {
        let lists = SyncNotSyncedCredential.lists(notSynced)
        return (renamed.isEmpty ? 0 : renamed.count + 1) + (changed.isEmpty ? 0 : changed.count + 1)
            + lists.reduce(0) { $0 + $1.names.count + 1 }
    }
}
