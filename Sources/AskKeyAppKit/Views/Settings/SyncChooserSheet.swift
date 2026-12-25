import AskKeyDevices
import SwiftUI

/// One side of a fork, as **Choose the Right List** shows it. It has nothing of where it comes from, so that a restore can ask
/// in its own window.
struct SyncListChoice: Equatable, Identifiable {
    struct Member: Equatable {
        let name: String
        var isThisMac = false
    }

    /// The statement that the choice names.
    let id: SyncDigest
    let members: [Member]
    /// The names of the Macs that signed this side, and of those that changed the recovery key on it.
    let signers: [String]
    var recoveryKeyChangers: [String] = []

    var provenance: [String] {
        signers.map { appLocalizedFormat("Signed by “%@”", $0) }
            + recoveryKeyChangers.map { appLocalizedFormat("Recovery key changed by “%@”", $0) }
    }
}

/// One card for each side. None is preselected or marked as better: only the person knows which Macs are theirs.
struct SyncListCards: View {
    let lists: [SyncListChoice]
    var isEnabled = true
    /// Gets the list as its card shows it.
    let choose: (SyncListChoice) -> Void
    private static let columns = 2

    var body: some View {
        let _ = AppLanguage.store.resolved
        VStack(spacing: Theme.Spacing.md) {
            ForEach(Array(stride(from: 0, to: lists.count, by: Self.columns)), id: \.self) { start in
                HStack(alignment: .top, spacing: Theme.Spacing.md) {
                    ForEach(lists[start..<min(start + Self.columns, lists.count)]) { list in
                        SyncListCard(list: list, isEnabled: isEnabled) { choose(list) }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// A view of its own, as a `ForEach` does not draw again what it has for the same elements when the language changes.
private struct SyncListCard: View {
    let list: SyncListChoice
    let isEnabled: Bool
    let choose: () -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        let thisMac = appLocalized("This Mac")
        VStack(alignment: .leading, spacing: Theme.Spacing.md) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                ForEach(Array(list.members.enumerated()), id: \.offset) { _, member in
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.sm) {
                        Text(member.name)
                            .font(Theme.Fonts.body)
                            .foregroundStyle(Theme.text)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(member.name)
                        if member.isThisMac {
                            Text(thisMac).font(Theme.Fonts.secondary).foregroundStyle(Theme.textSecondary).fixedSize()
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(list.provenance.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(Theme.Fonts.secondary)
                        .foregroundStyle(Theme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            Button(appLocalized("Use This List"), action: choose)
                .buttonStyle(.secondaryAction)
                .dimmedAndDisabled(!isEnabled)
                .accessibilityIdentifier("sync-use-list")
        }
        .padding(Theme.Spacing.md)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.group))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.group).stroke(Theme.separator))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sync-list")
    }
}

/// The cards in a sheet of their own.
struct SyncChooserSheet: View {
    struct Content: Equatable {
        enum Lists: Equatable {
            /// Nobody knows them yet.
            case waiting
            case failed(DevicesPresentation.Notice)
            case known([SyncListChoice])
        }

        var lists = Lists.waiting
        /// What became of the last choice.
        var feedback: DevicesPresentation.Notice?
    }

    let content: Content
    let isChoosing: Bool
    /// It stands in the sheet of a restore, which ends with it.
    var isInRestore = false
    let choose: (SyncListChoice) -> Void
    let close: () -> Void

    var body: some View {
        let _ = AppLanguage.store.resolved
        BackupSheetLayout(title: appLocalized("Choose the Right List"),
                          message: appLocalized("Pick the list that matches your Macs.")) {
            VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                switch content.lists {
                case .waiting:
                    SyncWait(mac: nil)
                    SyncFeedbackLine(feedback: content.feedback)
                case .failed(let failure):
                    SyncFeedbackLine(feedback: failure)
                case .known(let lists):
                    SyncDecisionScroll(maxHeight: 400) { SyncListCards(lists: lists, isEnabled: !isChoosing, choose: choose) }
                    SyncFeedbackLine(feedback: content.feedback)
                }
            }
        } actions: {
            Spacer(minLength: 0)
            if isChoosing { ProgressView().controlSize(.small) }
            SyncSheetButton(title: isInRestore ? "Cancel" : "Close", identifier: isInRestore ? "cancel" : "close", role: .cancel, action: close)
        }
        .controlSize(.large)
        .interactiveDismissDisabled()
    }
}
