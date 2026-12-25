import AskKeyDevices
import AskKeyVault
import SwiftUI

/// Credentials to Change (credential-sync spec → Removal, leaving, erase and reset): what each Mac that is gone could read,
/// until the person marks it as revoked.
struct SyncExposurePresentation: Equatable {
    struct Departure: Equatable {
        let line: String
        let rows: [Row]
    }

    struct Row: Equatable {
        let title: String
        /// What is still to change, or that it is changed already.
        var detail: String?
        /// The credentials that the row opens to, of a Mac that was only replaced or reset.
        var names: [String] = []
        /// What **Mark as Revoked** marks.
        let entries: [SyncExposureEntry]
        let admission: SyncDigest
    }

    let departures: [Departure]
    /// Something could not be read, so more may be missing here than is listed.
    let isIncomplete: Bool

    var isEmpty: Bool { departures.isEmpty && !isIncomplete }
    var rowCount: Int { departures.reduce(0) { $0 + $1.rows.count } }

    /// `asked`: the departures of the Macs about which the group asks whether they are lost. Such a Mac is not listed here.
    init(_ exposures: [SyncDepartureExposure], isIncomplete: Bool, asked: Set<SyncDigest>) {
        departures = exposures.compactMap { exposure in
            guard !exposure.entries.isEmpty, exposure.answer != nil || !asked.contains(exposure.admission) else { return nil }
            let mac = SyncDecisionText.mac(exposure.macName)
            return Departure(line: appLocalizedFormat("“%@” could read these. Change them at their services.", mac),
                             rows: exposure.answer == .replacedOrReset ? [Self.closed(exposure, mac)] : Self.lost(exposure))
        }
        self.isIncomplete = isIncomplete
    }

    init(_ values: SyncSettingsValues) {
        // Only a member that syncs asks, and once for each Mac: about the last time that it left.
        var asked: Set<SyncDigest> = []
        if case .running(.some) = values.state, let departures = values.library?.departures {
            asked = Set(departures.filter(\.asks).map(\.admission))
            let devices = Set(values.admissions.filter { asked.contains($0.admission) }.map(\.device))
            asked.formUnion(values.admissions.filter { devices.contains($0.device) }.map(\.admission))
        }
        self.init(values.decisions.exposures, isIncomplete: values.decisions.hasUnreadableExposure, asked: asked)
    }

    /// One row for each credential.
    private static func lost(_ exposure: SyncDepartureExposure) -> [Row] {
        Dictionary(grouping: exposure.entries, by: \.itemID).values
            .map { entries in
                let open = entries.filter { !$0.replacementSaved }.map { title(ofComponent: $0.component) }
                return Row(title: entries[0].name,
                           detail: open.isEmpty ? appLocalized("Replacement saved") : open.joined(separator: " · "),
                           entries: entries, admission: exposure.admission)
            }
            .sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.entries[0].itemID < $1.entries[0].itemID : order == .orderedAscending
            }
    }

    private static func closed(_ exposure: SyncDepartureExposure, _ mac: String) -> Row {
        let names = SyncNotSyncedCredential.sorted(Dictionary(grouping: exposure.entries, by: \.itemID).values.map { $0[0].name })
        let title = names.count == 1 ? appLocalizedFormat("%1$lld credential “%2$@” could read", names.count, mac)
            : appLocalizedFormat("%1$lld credentials “%2$@” could read", names.count, mac)
        return Row(title: title, names: names, entries: exposure.entries, admission: exposure.admission)
    }

    /// The content of a single text or file may have no name of its own.
    private static func title(ofComponent name: String) -> String {
        switch name {
        case "VALUE": appLocalized("Value")
        case "FILE": appLocalized("File")
        default: CredentialTemplate.fieldTitle(for: name)
        }
    }
}

/// A group of its own below the sync group. The line above a departure's rows is as tall as the row that restored the click
/// to a button (#299).
struct SyncExposureSection: View {
    let presentation: SyncExposurePresentation
    let isEnabled: Bool
    let markRevoked: (SyncDigest, [SyncExposureEntry]) -> Void
    @State private var opened: Set<SyncDigest>
    private static let unscrolledRows = 6

    init(presentation: SyncExposurePresentation, opened: Set<SyncDigest> = [], isEnabled: Bool = true,
         markRevoked: @escaping (SyncDigest, [SyncExposureEntry]) -> Void) {
        (self.presentation, self.isEnabled, self.markRevoked) = (presentation, isEnabled, markRevoked)
        _opened = State(initialValue: opened)
    }

    var body: some View {
        let _ = AppLanguage.store.resolved
        GroupedList(header: appLocalized("Credentials to Change")) {
            if presentation.isIncomplete {
                text(appLocalized("This Mac's sync data couldn't be read."), Theme.Fonts.body, Theme.warning).modifier(SyncRow())
            }
            Group {
                if presentation.rowCount > Self.unscrolledRows {
                    SyncDecisionScroll(maxHeight: BackupSheetMetrics.listMaxHeight) { departures }
                } else {
                    departures
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var departures: some View {
        VStack(spacing: 0) {
            ForEach(Array(presentation.departures.enumerated()), id: \.offset) { index, departure in
                if index > 0 || presentation.isIncomplete { GroupedListSeparator() }
                text(departure.line, Theme.Fonts.secondary, Theme.textSecondary)
                    .modifier(SyncRow(minHeight: SyncRow.besideAButton))
                    .accessibilityIdentifier("settings-sync-exposure")
                ForEach(Array(departure.rows.enumerated()), id: \.offset) { _, row in
                    GroupedListSeparator()
                    self.row(row)
                }
            }
        }
    }

    private func row(_ row: SyncExposurePresentation.Row) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                if row.names.isEmpty { summary(row) } else { disclosure(row) }
                Spacer(minLength: 0)
                Button(appLocalized("Mark as Revoked")) { markRevoked(row.admission, row.entries) }
                    .buttonStyle(.secondaryAction)
                    .fixedSize()
                    .dimmedAndDisabled(!isEnabled)
                    .accessibilityIdentifier("settings-sync-revoked")
            }
            if !row.names.isEmpty, opened.contains(row.admission) {
                BackupNameLists(lists: [BackupNameList(id: "exposure", title: nil, names: row.names)], hugsContent: true)
                    .padding(.leading, Theme.Spacing.lg)
            }
        }
        .modifier(SyncRow())
    }

    private func summary(_ row: SyncExposurePresentation.Row) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            text(row.title, Theme.Fonts.body, Theme.text)
            if let detail = row.detail { text(detail, Theme.Fonts.secondary, Theme.textSecondary) }
        }
    }

    private func disclosure(_ row: SyncExposurePresentation.Row) -> some View {
        let isOpen = opened.contains(row.admission)
        return Button {
            if isOpen { opened.remove(row.admission) } else { opened.insert(row.admission) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                Image(systemName: "chevron.right")
                    .font(Theme.Fonts.caption.weight(.semibold))
                    .foregroundStyle(Theme.textSecondary)
                    .rotationEffect(.degrees(isOpen ? 90 : 0))
                    .accessibilityHidden(true)
                summary(row)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOpen ? .isSelected : [])
        .accessibilityIdentifier("settings-sync-exposure-names")
    }

    private func text(_ text: String, _ font: Font, _ color: Color) -> some View {
        Text(text).font(font).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
    }
}
