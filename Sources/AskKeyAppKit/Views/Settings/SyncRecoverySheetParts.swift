import SwiftUI

/// The frame of the sheets that remove a Mac, make a recovery key and restore: the backup sheets' own, with the feedback in
/// a line that is there from the start where the person can try again. The short screens are equally tall.
struct SyncRecoverySheetFrame<Content: View>: View {
    let sheet: SyncRecoverySheetPresentation
    let perform: (SyncRecoverySheetPresentation.Button) -> Void
    /// Whether the last button can do something with what is typed.
    var isReady = true
    @ViewBuilder let content: Content

    var body: some View {
        // A separate view keeps its body across the parent's redraw, so it subscribes to the language itself.
        let _ = AppLanguage.store.resolved
        BackupSheetLayout(title: sheet.title, message: sheet.message) {
            if sheet.content == .none {
                if let feedback = sheet.feedback { SyncFeedbackLine(feedback: feedback) }
            } else {
                VStack(alignment: .leading, spacing: Theme.Spacing.md) {
                    content
                    if sheet.keepsFeedbackLine || sheet.feedback != nil { SyncFeedbackLine(feedback: sheet.feedback) }
                }
                .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .topLeading)
            }
        } actions: {
            buttons { $0.isLeading }
            Spacer(minLength: 0)
            buttons { !$0.isLeading }
        }
        .controlSize(.large)
        .interactiveDismissDisabled()
    }

    /// A screen without a sentence takes its place too.
    private var minHeight: CGFloat {
        SyncSheetMetrics.stepHeight + (sheet.message == nil ? SyncRecoverySheetMetrics.sentenceHeight : 0)
    }

    private func buttons(where isShown: @escaping (SyncRecoverySheetPresentation.Button) -> Bool) -> some View {
        ForEach(Array(sheet.buttons.filter(isShown).enumerated()), id: \.offset) { _, button in
            SyncSheetButton(title: button.title, identifier: button.identifier, role: button.role) { perform(button) }
                .disabled(!button.isEnabled || (button.needsEntry && !isReady) || (sheet.isBusy && button != .cancel))
        }
    }
}

enum SyncRecoverySheetMetrics {
    /// One line and the space below the title.
    static let sentenceHeight: CGFloat = 24
}

extension SyncRecoverySheetPresentation {
    /// The screens on which the person does something that can fail or takes a while.
    fileprivate var keepsFeedbackLine: Bool {
        switch content {
        case .newKey, .removal, .keyEntry, .preview: true
        case .none, .working, .library: false
        }
    }
}

extension SyncRecoverySheetPresentation.Button {
    /// Its key in the catalog.
    var title: String {
        switch self {
        case .back: "Back"
        case .exportBackup: "Export Backup…"
        case .cancel: "Cancel"
        case .close: "Close"
        case .later: "Later"
        case .lost: "Yes"
        case .notLost: "No, It Was Replaced or Reset"
        case .remove: "Remove"
        case .create: "Create…"
        case .tryAgain: "Try Again"
        case .open, .review: "Continue"
        case .done: "Done"
        case .restore: "Restore"
        }
    }

    var identifier: String {
        switch self {
        case .back: "back"
        case .exportBackup: "export-backup"
        case .cancel: "cancel"
        case .close: "close"
        case .later: "later"
        case .lost: "lost"
        case .notLost: "not-lost"
        case .remove: "remove"
        case .create: "create-key"
        case .tryAgain: "try-again"
        case .open, .review: "continue"
        case .done: "done"
        case .restore: "restore"
        }
    }

    /// Nothing that removes or replaces is on Return, nor is an answer to whether a Mac is lost.
    var role: SyncSheetButton.Role {
        switch self {
        case .back, .exportBackup, .lost, .notLost: .plain
        case .cancel, .close, .later: .cancel
        case .remove, .restore(_, replaces: true): .danger
        case .create, .tryAgain, .open, .review, .done, .restore: .primary
        }
    }

    fileprivate var isLeading: Bool { self == .back || self == .exportBackup }

    fileprivate var needsEntry: Bool { self == .open }

    fileprivate var isEnabled: Bool {
        switch self {
        case .lost(let isEnabled), .notLost(let isEnabled), .done(let isEnabled), .restore(let isEnabled, _): isEnabled
        default: true
        }
    }
}
