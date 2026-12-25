import SwiftUI

/// The two sides of a conflict or of a held change, one line for each field.
struct SyncComparisonTable: View {
    let comparison: SyncComparison
    private static let labelWidth: CGFloat = 112

    var body: some View {
        let _ = AppLanguage.store.resolved
        VStack(alignment: .leading, spacing: 0) {
            row(label: "", cells: comparison.columns.map { column in
                Text(column)
                    .font(Theme.Fonts.secondary.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
            })
            .accessibilityHidden(true)
            ForEach(Array(comparison.lines.enumerated()), id: \.offset) { _, line in
                Rectangle().fill(Theme.separator).frame(height: 1)
                row(label: line.label, cells: Array(zip(comparison.columns, line.cells)).map { column, cell in
                    self.cell(cell).accessibilityLabel("\(line.label), \(column)")
                })
            }
        }
        .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).stroke(Theme.separator))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sync-comparison")
    }

    private func row(label: String, cells: [some View]) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.md) {
            Text(label)
                .font(Theme.Fonts.secondary)
                .foregroundStyle(Theme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: Self.labelWidth, alignment: .leading)
                .accessibilityHidden(true)
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                cell.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm)
    }

    private func cell(_ cell: SyncComparison.Cell) -> some View {
        let texts = cell.texts.isEmpty ? [.init(text: "—")] : cell.texts
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(texts.enumerated()), id: \.offset) { _, text in
                Text(text.text)
                    .font(text.isContent ? Theme.Fonts.mono : Theme.Fonts.body)
                    .foregroundStyle(cell.texts.isEmpty ? Theme.textTertiary : Theme.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityValue(texts.map(\.text).joined(separator: ", "))
    }
}

/// **Authenticate and Reveal** above a table, and then **Hide Plaintext**.
struct SyncRevealButton: View {
    let comparison: SyncComparison
    let reveal: () -> Void
    let hide: () -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        if comparison.hasSecrets {
            Button(appLocalized(comparison.isRevealed ? "Hide Plaintext" : "Authenticate and Reveal"),
                   action: comparison.isRevealed ? hide : reveal)
                .controlSize(.regular)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("sync-reveal")
        }
    }
}
