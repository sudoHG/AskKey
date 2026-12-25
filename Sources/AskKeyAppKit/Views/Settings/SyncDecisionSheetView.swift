import AskKeyVault
import SwiftUI

/// The model's open sheet.
struct SyncDecisionSheetView: View {
    let model: SyncConflictViewModel

    var body: some View {
        if let sheet = model.sheet { SyncDecisionSheetContent(sheet: sheet, model: model) }
    }
}

/// The sheet for a conflict, a name collision or held changes (credential-sync spec → Mac App and copy). Every one of them
/// leaves the matter open on **Cancel**.
struct SyncDecisionSheetContent: View {
    let sheet: SyncDecisionSheet
    /// Only what the controls call.
    let model: SyncConflictViewModel

    var body: some View {
        let _ = AppLanguage.store.resolved
        switch sheet.subject {
        case .conflict(let conflict): self.conflict(conflict)
        case .collision(let collision): self.collision(collision)
        case .held(let changes): held(changes)
        }
    }

    private func conflict(_ conflict: SyncConflict) -> some View {
        let comparison = sheet.comparison(conflict.token, macName: conflict.macName)
        return SyncDecisionFrame(title: conflict.name ?? appLocalized("Credential"), message: SyncDecisionText.conflict(conflict),
                                 sheet: sheet) {
            if let comparison {
                SyncRevealButton(comparison: comparison, reveal: model.reveal, hide: model.hidePlaintext).disabled(sheet.work != nil)
                SyncDecisionScroll { SyncComparisonTable(comparison: comparison) }
            }
        } actions: {
            cancel
            ForEach(conflict.choices, id: \.self) { choice in
                SyncSheetButton(title: SyncDecisionText.title(choice), identifier: "choice-\(choice)", role: .plain) {
                    model.resolve(choice)
                }
                .disabled(sheet.work != nil || !conflict.isReady || comparison == nil)
            }
        }
    }

    private func collision(_ collision: SyncCollision) -> some View {
        let canRename = sheet.work == nil && collision.isReady
            && !sheet.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return SyncDecisionFrame(title: SyncDecisionText.collision(collision), message: nil, sheet: sheet) {
            CredentialFormField(appLocalized("Name")) {
                TextField("", text: Binding { sheet.name } set: { model.name = $0 })
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(appLocalized("Name"))
                    .accessibilityIdentifier("sync-collision-name")
                    .disabled(sheet.work != nil)
            }
        } actions: {
            cancel
            SyncSheetButton(title: "Rename", identifier: "rename", role: .primary, action: model.rename).disabled(!canRename)
        }
    }

    private func held(_ changes: SyncHeldChanges) -> some View {
        SyncDecisionFrame(title: changes.holds.first.map(SyncDecisionText.held) ?? "", message: nil, sheet: sheet) {
            SyncDecisionScroll { SyncHeldList(sheet: sheet, model: model) }
        } actions: {
            cancel
            SyncSheetButton(title: "Discard", identifier: "discard", role: .plain) { model.decide(.discard) }
                .disabled(!sheet.can(.discard))
            SyncSheetButton(title: "Keep", identifier: "keep", role: .plain) { model.decide(.keep) }
                .disabled(!sheet.can(.keep))
        }
    }

    private var cancel: some View {
        SyncSheetButton(title: "Cancel", identifier: "cancel", role: .cancel, action: model.close)
            .disabled(sheet.work == .acting)
    }
}

/// The frame of the three sheets: what failed has a line of its own from the start, so that nothing moves when it is said.
private struct SyncDecisionFrame<Content: View, Actions: View>: View {
    let title: String
    let message: String?
    let sheet: SyncDecisionSheet
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        BackupSheetLayout(title: title, message: message) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                if sheet.work == .reading {
                    SyncWait(mac: nil)
                } else {
                    content
                }
                SyncFeedbackLine(feedback: sheet.feedback)
            }
        } actions: {
            Spacer(minLength: 0)
            if sheet.work == .acting || sheet.work == .rereading { ProgressView().controlSize(.small) }
            actions
        }
        .controlSize(.large)
        .interactiveDismissDisabled()
    }
}

/// As tall as its content, up to the height from which it scrolls. A table with every field has room, and the sheet is
/// never taller than the management window.
private struct SyncDecisionScroll<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView { content }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 360)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// The held changes of one Mac, each with its check box and, opened, its table.
private struct SyncHeldList: View {
    let sheet: SyncDecisionSheet
    let model: SyncConflictViewModel

    var body: some View {
        let _ = AppLanguage.store.resolved
        GroupedList {
            ForEach(Array(zip(sheet.holds, sheet.heldItems).enumerated()), id: \.element.1.digest) { index, row in
                if index > 0 { GroupedListSeparator() }
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    summary(row.1)
                    if sheet.opened == row.1.digest, let comparison = sheet.comparison(row.0.token, macName: row.0.macName) {
                        SyncRevealButton(comparison: comparison, reveal: model.reveal, hide: model.hidePlaintext)
                        SyncComparisonTable(comparison: comparison)
                    }
                }
                .modifier(SyncRow())
            }
        }
        .controlSize(.regular)
        .disabled(sheet.work != nil)
    }

    private func summary(_ item: SyncHeldItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
            Toggle("", isOn: Binding { item.isChecked } set: { model.setChecked(item.digest, $0) })
                .toggleStyle(.checkbox)
                .labelsHidden()
                .accessibilityLabel(item.title)
                .disabled(!item.canCheck)
            if item.canOpen {
                let isOpen = sheet.opened == item.digest
                Button { model.toggleTable(item.digest) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                        description(item)
                        Image(systemName: "chevron.right")
                            .font(Theme.Fonts.caption.weight(.semibold))
                            .foregroundStyle(Theme.textSecondary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOpen ? .isSelected : [])
                .accessibilityIdentifier("sync-held-details")
            } else {
                description(item)
            }
        }
    }

    private func description(_ item: SyncHeldItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.text)
                .fixedSize(horizontal: false, vertical: true)
            if !item.fields.isEmpty || item.setsAllow { fields(item) }
            ForEach(item.notes, id: \.self) { note in secondary(Text(note)) }
        }
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func fields(_ item: SyncHeldItem) -> some View {
        let labels = Text(item.fields.joined(separator: " · "))
        let allow = Text(appLocalized("Allow")).foregroundStyle(Theme.warning).fontWeight(.semibold)
        return secondary(!item.setsAllow ? labels : item.fields.isEmpty ? allow : Text("\(labels) · \(allow)"))
    }

    private func secondary(_ text: Text) -> some View {
        text.font(Theme.Fonts.secondary).foregroundStyle(Theme.textSecondary).fixedSize(horizontal: false, vertical: true)
    }
}
