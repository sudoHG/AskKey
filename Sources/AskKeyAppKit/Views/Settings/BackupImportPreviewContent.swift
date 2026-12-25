import SwiftUI
import AskKeyVault

enum BackupImportCopy {
    static func date(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = AppLanguage.locale(for: AppLanguage.current)
        formatter.dateStyle = .long
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func credentials(_ count: Int) -> String {
        AppLanguage.localizedCount("%lld credentials", oneKey: "%lld credential", count: count,
                                   language: AppLanguage.current)
    }

    /// The count to add; renamed credentials are part of it, so it names them
    /// instead of a separate row.
    static func additionSummary(added: Int, renamed: Int) -> String {
        renamed == 0
            ? credentials(added)
            : appLocalizedFormat("%1$@ (%2$lld renamed)", credentials(added), renamed)
    }

    static func skippedCount(_ plan: BackupImportPlan) -> Int {
        plan.skippedIdentical.count + plan.skippedInRecycleBin.count + plan.skippedRecycled.count
    }

    static func resultSummary(_ result: BackupImportResult) -> String {
        result.additions.isEmpty
            ? appLocalized("No credentials were added.")
            : appLocalizedFormat("Added %@ to this library.", credentials(result.additions.count))
    }
}

/// What an import would do: counts, every final renamed name, each added
/// credential with a mapping to change before use, the backup's credentials
/// whose identical copy is in this Recycle Bin, and skipped recycled
/// credentials.
struct BackupImportPreviewContent: View {
    let plan: BackupImportPlan

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            if plan.additions.isEmpty && plan.createdGroups.isEmpty {
                BackupNotice(text: appLocalized("Everything in this backup is already in this library. There is nothing to import."),
                             isWarning: false)
            }
            GroupedList {
                BackupCountRow(title: appLocalized("Will be added"),
                               value: BackupImportCopy.additionSummary(added: plan.additions.count, renamed: plan.renamed.count),
                               isEmpty: plan.additions.isEmpty)
                GroupedListSeparator()
                let skipped = BackupImportCopy.skippedCount(plan)
                BackupCountRow(title: appLocalized("Will be skipped"), value: BackupImportCopy.credentials(skipped), isEmpty: skipped == 0)
            }
            BackupNameLists(lists: lists)
            Text(appLocalized("Nothing in this library is deleted or overwritten. Credentials set to Allow arrive as Ask every time, and Hidden ones stay Hidden."))
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var lists: [BackupNameList] {
        let renamed = BackupNameList(
            id: "renamed",
            title: appLocalized("Renamed, because a different credential already has the name:"),
            names: plan.renamed.map(\.name)
        )
        // Imported unchanged; agents cannot use them until the mapping changes.
        let deniedMappings = plan.additions.compactMap { addition in
            addition.deniedMapping.map {
                BackupNameList(id: "denied-mapping-\(addition.name)",
                               title: appLocalizedFormat("Change the mapping %@ to use this credential.", $0),
                               names: [addition.name])
            }
        }
        return ([renamed] + deniedMappings + [
            BackupNameList(
                id: "recycle-bin",
                title: appLocalized("Already in your Recycle Bin. Restore them there instead of importing a copy:"),
                names: plan.skippedInRecycleBin.map(\.name)
            ),
            BackupNameList(
                id: "skipped-recycled",
                title: appLocalized("Not imported from the backup's Recycle Bin, because the name is taken or 30 days have passed:"),
                names: plan.skippedRecycled
            ),
            BackupNameList(id: "groups", title: appLocalized("New groups:"), names: plan.createdGroups),
        ]).filter { !$0.names.isEmpty }
    }
}

/// A number of credentials after what becomes of them.
struct BackupCountRow: View {
    let title: String
    let value: String
    let isEmpty: Bool

    var body: some View {
        HStack {
            Text(title)
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.text)
            Spacer(minLength: Theme.Spacing.md)
            Text(value)
                .font(Theme.Fonts.body)
                .foregroundStyle(isEmpty ? Theme.textTertiary : Theme.text)
                .monospacedDigit()
        }
        .padding(.horizontal, Theme.Spacing.lg)
        .padding(.vertical, Theme.Spacing.sm)
    }
}

/// What a committed import added: every renamed name and new group.
struct BackupImportResultContent: View {
    let result: BackupImportResult

    var body: some View {
        BackupNameLists(lists: [
            BackupNameList(
                id: "renamed",
                title: appLocalized("Renamed so you can compare them with the credentials already here:"),
                names: result.renamed.map(\.name)
            ),
            BackupNameList(id: "groups", title: appLocalized("New groups:"), names: result.createdGroups),
        ].filter { !$0.names.isEmpty })
    }
}

struct BackupNameList: Identifiable, Equatable {
    let id: String
    /// Nil where the names follow a sentence of their own.
    let title: String?
    let names: [String]
}

/// Titled lists of names. Long lists scroll inside a bounded height so the
/// sheet stays within the window.
struct BackupNameLists: View {
    let lists: [BackupNameList]
    /// The list grows with its names up to the height from which they scroll. Otherwise it has that height at once.
    var hugsContent = false
    private static let unscrolledRowLimit = 6

    var body: some View {
        if lists.map(\.names.count).reduce(0, +) > Self.unscrolledRowLimit {
            if hugsContent {
                ScrollView { content }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: BackupSheetMetrics.listMaxHeight)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView { content }
                    .frame(height: BackupSheetMetrics.listMaxHeight)
            }
        } else if !lists.isEmpty {
            content
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            ForEach(lists) { list in
                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    if let title = list.title {
                        Text(title)
                            .font(Theme.Fonts.secondary.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(Array(list.names.enumerated()), id: \.offset) { _, name in
                        Text(name)
                            .font(Theme.Fonts.body)
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(name)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("backup-list-\(list.id)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
