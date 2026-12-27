import SwiftUI

/// Settings → Devices → Sync (credential-sync spec → Mac App and copy): a second group below the paired devices, drawn from
/// values, and Credentials to Change below it. Without rows there is no group.
///
/// No group here with a button or a switch has a single row: on macOS 26 the button got no clicks then (#299). The members
/// or, in no library, the intro stand beside it. The status alone above **Leave Sync…** is as tall as the row that restored the
/// click.
struct SyncSettingsSection: View {
    let values: SyncSettingsValues
    let actions: SyncSettingsActions

    var body: some View {
        // A separate view keeps its body across the parent's redraw, so it subscribes to the language itself.
        let _ = AppLanguage.store.resolved
        let rows = SyncSettingsPresentation(values).rows, exposures = SyncExposurePresentation(values)
        if !rows.isEmpty || !exposures.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                if !rows.isEmpty { group(rows) }
                if !exposures.isEmpty {
                    SyncExposureSection(presentation: exposures, isEnabled: !values.isMarkingRevoked, markRevoked: actions.markRevoked)
                }
            }
        }
    }

    private func group(_ rows: [SyncSettingsPresentation.Row]) -> some View {
        // An open question changes no height above it.
        let standing = rows.filter { if case .question = $0 { false } else { true } }
        let isAlone = if standing.count == 2, case .library = standing[1] { true } else { false }
        return GroupedList(header: appLocalized("Sync")) {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { GroupedListSeparator() }
                content(row, minHeight: isAlone && index == 0 ? SyncRow.besideAButton : Theme.rowHeight)
            }
        }
    }

    @ViewBuilder
    private func content(_ row: SyncSettingsPresentation.Row, minHeight: CGFloat) -> some View {
        switch row {
        case .intro(let text):
            HStack { secondary(text) }
                .modifier(SyncRow(minHeight: SyncRow.besideAButton))
                .accessibilityIdentifier("settings-sync-intro")
        case .start(let isEnabled, let beside):
            HStack(spacing: Theme.Spacing.sm) {
                Spacer(minLength: 0)
                SyncGroupButtons(buttons: beside, perform: actions.perform)
                if let join = actions.joinLibrary { button("Join a Synced Library…", "join", join).dimmedAndDisabled(!isEnabled) }
                button("Add a Mac to Sync…", "add", actions.addMac).dimmedAndDisabled(!isEnabled)
            }
            .modifier(SyncRow())
        case .status(let lines, let add):
            status(lines, minHeight: minHeight) {
                if let add, add.choosesList {
                    button("Choose…", "choose", actions.chooseList)
                } else if let add {
                    button("Add a Mac to Sync…", "add", actions.addMac).dimmedAndDisabled(!add.isEnabled)
                }
            }
        case .libraryGone(let lines, let startOver):
            status(lines, minHeight: minHeight) {
                HStack(spacing: Theme.Spacing.sm) {
                    SyncGroupButtons(buttons: [startOver], perform: actions.perform)
                    if let join = actions.joinLibrary {
                        button("Join a Synced Library…", "join", join).dimmedAndDisabled(!startOver.isEnabled)
                    }
                }
            }
        case .member(let member):
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                Image(systemName: DevicesPresentation.platformSymbol(.macOS))
                    .font(Theme.Icon.inlineStatus)
                    .foregroundStyle(Theme.textSecondary)
                    .frame(width: 24)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(member.name)
                        .font(Theme.Fonts.body.weight(.medium))
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let detail = member.detail { secondary(detail) }
                    if let failure = member.failure { secondary(failure.text, isWarning: failure.isWarning) }
                }
                Spacer(minLength: 0)
                switch member.removal {
                case .button(let button): SyncGroupButtons(buttons: [button], perform: actions.perform)
                case .running: ProgressView().controlSize(.small)
                case nil: EmptyView()
                }
            }
            .modifier(SyncRow())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-sync-member")
        case .begun(let line, let stop, let buttons):
            HStack(alignment: .center, spacing: Theme.Spacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    primary(line.text, isWarning: line.isWarning)
                    if let stop { secondary(stop.text, isWarning: stop.isWarning) }
                }
                Spacer(minLength: Theme.Spacing.sm)
                begun(buttons)
            }
            .modifier(SyncRow())
        case .decisions(let rows):
            SyncDecisionRows(rows: rows, open: actions.decide)
        case .notice(let text, let dismissal, let beside):
            line(text) {
                HStack(spacing: Theme.Spacing.sm) {
                    SyncGroupButtons(buttons: beside, perform: actions.perform)
                    button("Dismiss", "dismiss") { actions.dismiss(dismissal) }
                }
            }
        case .text(let text):
            line(text) {}
        case .notSynced(let lists):
            BackupNameLists(lists: lists, hugsContent: true).modifier(SyncRow())
        case .setAside(let text):
            line(text, isWarning: true) { button("Ignore…", "ignore", actions.ignoreSetAside) }
        case .unreadable(let text, let names):
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                primary(text)
                if !names.isEmpty {
                    BackupNameLists(lists: [BackupNameList(id: "unreadable", title: nil, names: names)], hugsContent: true)
                }
            }
            .modifier(SyncRow())
        case .allowRemote(let presentation):
            SyncAllowRemoteControl(note: presentation.note, isOn: Binding(get: { presentation.isOn }, set: actions.setAllowRemote))
                // Drawn anew when it begins and when it ends, so that the switch goes back to what is stored.
                .disabled(values.isSettingAllowRemote)
                .modifier(SyncRow())
        case .question(let text, let buttons):
            DevicesConfirmationRow(warning: text) { SyncGroupButtons(buttons: buttons, perform: actions.perform) }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("settings-sync-question")
                // One that the person opened. The others stand there by themselves. Another question in the same place is shown again.
                .background { if buttons.contains(where: { $0.action == .cancel }) { RevealedInScrollView().id(text) } }
        case .recoveryKey(let title, let lines, let buttons):
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                VStack(alignment: .leading, spacing: 2) {
                    primary(title)
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in secondary(line.text, isWarning: line.isWarning) }
                }
                Spacer(minLength: 0)
                HStack(spacing: Theme.Spacing.sm) { SyncGroupButtons(buttons: buttons, perform: actions.perform) }
            }
            .modifier(SyncRow())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-sync-recovery-key")
        case .library(let buttons):
            HStack(spacing: Theme.Spacing.sm) {
                Spacer(minLength: 0)
                SyncGroupButtons(buttons: buttons, perform: actions.perform)
            }
            .modifier(SyncRow())
        }
    }

    /// The first line is the row's own, the others explain it.
    private func status(_ lines: [SyncSettingsPresentation.Line], minHeight: CGFloat,
                        @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    if index == 0 { primary(line.text, isWarning: line.isWarning) } else { secondary(line.text, isWarning: line.isWarning) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-sync-status")
            Spacer(minLength: Theme.Spacing.md)
            control()
        }
        .modifier(SyncRow(minHeight: minHeight))
    }

    /// **Cancel** stands left of the action, as in the App's other rows.
    @ViewBuilder
    private func begun(_ buttons: SyncSettingsPresentation.BegunButtons) -> some View {
        switch buttons {
        case .none: EmptyView()
        case .working: ProgressView().controlSize(.small)
        case .chooseList(canCancel: false): EmptyView()
        case .cancel, .cancelAgain, .continueAdd, .reviewMerge, .chooseList:
            button("Cancel", "cancel", actions.cancelBegun).dimmedAndDisabled(buttons == .cancelAgain(isEnabled: false))
        }
        switch buttons {
        case .none, .working, .cancel, .cancelAgain: EmptyView()
        case .continueAdd(let isEnabled): button("Continue", "continue", actions.continueAdd).dimmedAndDisabled(!isEnabled)
        case .chooseList: button("Choose…", "choose", actions.chooseList)
        case .reviewMerge: button("Review the Merge…", "review-merge", actions.reviewMerge)
        }
    }

    private func line(_ text: String, isWarning: Bool = false, @ViewBuilder control: () -> some View) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            primary(text, isWarning: isWarning)
            Spacer(minLength: 0)
            control()
        }
        .modifier(SyncRow())
    }

    private func button(_ title: String, _ identifier: String, _ action: @escaping () -> Void) -> some View {
        Button(appLocalized(title), action: action)
            .buttonStyle(.secondaryAction)
            .fixedSize()
            .accessibilityIdentifier("settings-sync-\(identifier)")
    }

    private func primary(_ text: String, isWarning: Bool = false) -> some View {
        Text(text)
            .font(Theme.Fonts.body)
            .foregroundStyle(isWarning ? Theme.warning : Theme.text)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func secondary(_ text: String, isWarning: Bool = false) -> some View {
        Text(text)
            .font(Theme.Fonts.secondary)
            .foregroundStyle(isWarning ? Theme.warning : Theme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The insets of a row in Settings.
struct SyncRow: ViewModifier {
    static let besideAButton: CGFloat = 72
    var minHeight: CGFloat = Theme.rowHeight

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
    }
}
