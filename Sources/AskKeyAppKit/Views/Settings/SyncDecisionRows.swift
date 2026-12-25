import SwiftUI

/// What sync leaves to the person, in the sync group. From the seventh row on they scroll.
struct SyncDecisionRows: View {
    let rows: [SyncDecisionRow]
    let open: (SyncDecisionRow) -> Void
    private static let unscrolledRows = 6

    var body: some View {
        let _ = AppLanguage.store.resolved
        Group {
            if rows.count > Self.unscrolledRows {
                ScrollView { content }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(maxHeight: BackupSheetMetrics.listMaxHeight)
            } else {
                content
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var content: some View {
        VStack(spacing: 0) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { GroupedListSeparator() }
                HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                    VStack(alignment: .leading, spacing: 2) {
                        text(row.title, Theme.Fonts.body, Theme.text)
                        if let detail = row.detail { text(detail, Theme.Fonts.secondary, Theme.textSecondary) }
                    }
                    Spacer(minLength: 0)
                    SyncDecisionButton(row: row, open: open).buttonStyle(.secondaryAction)
                }
                .modifier(SyncRow())
            }
        }
    }

    private func text(_ text: String, _ font: Font, _ color: Color) -> some View {
        Text(text).font(font).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}

/// **Choose…** or **Rename…**, also on the credential's page and in the Recycle Bin.
struct SyncDecisionButton: View {
    let row: SyncDecisionRow
    let open: (SyncDecisionRow) -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        Button(appLocalized(row.buttonTitle)) { open(row) }
            .fixedSize()
            .dimmedAndDisabled(!row.isEnabled)
            .accessibilityIdentifier("sync-decide-\(row.identifier)")
    }
}
