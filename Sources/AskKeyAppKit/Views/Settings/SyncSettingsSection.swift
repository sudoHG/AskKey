import SwiftUI

/// Settings → Devices → Sync (credential-sync spec → Mac App and copy): a second group below the paired devices, drawn from
/// values. Without rows there is no group.
///
/// No group here with a button or a switch has a single row: on macOS 26 the button got no clicks then (#299). The members
/// or, in no library, the intro stand beside it, and the intro is as tall as the row that restored the click.
struct SyncSettingsSection: View {
    let values: SyncSettingsValues
    let actions: SyncSettingsActions

    var body: some View {
        // A separate view keeps its body across the parent's redraw, so it subscribes to the language itself.
        let _ = AppLanguage.store.resolved
        let rows = SyncSettingsPresentation(values).rows
        if !rows.isEmpty {
            GroupedList(header: appLocalized("Sync")) {
                ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { GroupedListSeparator() }
                    content(row)
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ row: SyncSettingsPresentation.Row) -> some View {
        switch row {
        case .intro(let text):
            HStack { secondary(text) }
                .modifier(SyncRow(minHeight: 72))
                .accessibilityIdentifier("settings-sync-intro")
        case .start(let isEnabled):
            HStack(spacing: Theme.Spacing.sm) {
                Spacer(minLength: 0)
                if let join = actions.joinLibrary { button("Join a Synced Library…", "join", join).dimmedAndDisabled(!isEnabled) }
                button("Add a Mac to Sync…", "add", actions.addMac).dimmedAndDisabled(!isEnabled)
            }
            .modifier(SyncRow())
        case .status(let lines, let add):
            status(lines, add)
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
                }
                Spacer(minLength: 0)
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
        case .notice(let text, let dismissal):
            line(text) { button("Dismiss", "dismiss") { actions.dismiss(dismissal) } }
        case .text(let text):
            line(text) {}
        case .notSynced(let lists):
            BackupNameLists(lists: lists, hugsContent: true).modifier(SyncRow())
        case .setAside(let text):
            line(text, isWarning: true) { if let ignore = actions.ignoreSetAside { button("Ignore…", "ignore", ignore) } }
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
        }
    }

    /// The first line is the row's own, the others explain it.
    private func status(_ lines: [SyncSettingsPresentation.Line], _ add: SyncSettingsPresentation.AddButton?) -> some View {
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                    if index == 0 { primary(line.text, isWarning: line.isWarning) } else { secondary(line.text, isWarning: line.isWarning) }
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("settings-sync-status")
            Spacer(minLength: Theme.Spacing.md)
            if let add {
                button("Add a Mac to Sync…", "add", actions.addMac).dimmedAndDisabled(!add.isEnabled)
            }
        }
        .modifier(SyncRow())
    }

    /// **Cancel** stands left of the action, as in the App's other rows.
    @ViewBuilder
    private func begun(_ buttons: SyncSettingsPresentation.BegunButtons) -> some View {
        if buttons != .none {
            button("Cancel", "cancel", actions.cancelBegun).dimmedAndDisabled(buttons == .cancelAgain(isEnabled: false))
        }
        switch buttons {
        case .none, .cancel, .cancelAgain: EmptyView()
        case .continueAdd(let isEnabled): button("Continue", "continue", actions.continueAdd).dimmedAndDisabled(!isEnabled)
        case .reviewMerge: if let review = actions.reviewMerge { button("Review the Merge…", "review-merge", review) }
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
private struct SyncRow: ViewModifier {
    var minHeight: CGFloat = Theme.rowHeight

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, Theme.Spacing.lg)
            .padding(.vertical, Theme.Spacing.md)
            .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
    }
}
