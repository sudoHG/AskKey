import Foundation

/// What one screen of **Remove…**, of the recovery key or of **Restore from iCloud…** shows (credential-sync spec → Mac App
/// and copy). It holds a new key as the `BackupRecoveryKey` itself, which prints redacted, and never its text.
struct SyncRecoverySheetPresentation: Equatable {
    enum Content: Equatable {
        /// The sentence says it all.
        case none
        /// A small spinner.
        case working
        case newKey(SyncShownRecoveryKey)
        case removal(Removal)
        case keyEntry
        case library(Library)
        case preview(Preview, changedLibrary: Library?)
    }

    struct Removal: Equatable {
        /// The Macs that it added. Empty without any.
        let added: [BackupNameList]
        /// That its key goes with it.
        let clearedKey: String?
        /// Nil where nothing is to be chosen.
        let choice: SyncRecoveryKeyChoice?
        let choices: [SyncRecoveryKeyChoice]
        let withoutKey: WithoutKey
    }

    /// Whether the last Mac stays without a recovery key. Where the choice decides it, the sentence has its place either way.
    enum WithoutKey {
        case never, notChosen, stands
    }

    struct Library: Equatable {
        let macs: [BackupNameList]
        let lastActive: String
    }

    struct Preview: Equatable {
        let added: String
        let addsNothing: Bool
        /// Whatever else the person has to know, one sentence for each kind that there is.
        let lines: [String]
    }

    enum Button: Equatable {
        // At the left.
        case back, exportBackup
        case cancel, close, later
        case lost(isEnabled: Bool), notLost(isEnabled: Bool)
        case remove, create, tryAgain, open, review
        case done(isEnabled: Bool)
        case restore(isEnabled: Bool, replaces: Bool)
    }

    let title: String
    /// Nil where the title and the content say it.
    let message: String?
    let content: Content
    let feedback: DevicesPresentation.Notice?
    /// In their order, the action last.
    let buttons: [Button]
    /// The system asks the person.
    let isBusy: Bool

    private init(_ title: String, _ message: String?, _ content: Content, _ buttons: [Button],
                 failure: SyncFailure? = nil, isAuthenticating: Bool = false, isChanged: Bool = false) {
        (self.title, self.message, self.content, self.buttons, isBusy) = (title, message, content, buttons, isAuthenticating)
        feedback = isAuthenticating
            ? DevicesPresentation.Notice(text: appLocalized("Waiting for system authentication…"), isWarning: false)
            : failure?.notice ?? (isChanged ? DevicesPresentation.Notice(text: Self.changedText, isWarning: false) : nil)
    }

    static var changedText: String { appLocalized("Something changed. Review it again.") }

    // MARK: The recovery key

    init(_ stage: SyncRecoveryKeyStage, afterRestore: Bool = false) {
        let title = appLocalized("Recovery Key")
        self = switch stage {
        case .offer:
            Self(afterRestore ? appLocalized("Restored") : title, SyncLibraryPresentation.withoutKey, .none, [.later, .create])
        case .working: Self(title, appLocalized("Preparing…"), .working, [.close])
        case .failed(let failure): Self(title, failure.notice.text, .none, failure.canTryAgain ? [.close, .tryAgain] : [.close])
        case .key(let key):
            Self(appLocalized("Save Your Recovery Key"),
                 appLocalized("This key and your iCloud data can open the library. Keep the key outside your Apple Account."),
                 .newKey(key), [.close, .done(isEnabled: key.isConfirmed)], failure: key.failure)
        case .overtaken: Self(title, appLocalized("The key that was just shown no longer works."), .none, [.close])
        }
    }

    // MARK: Remove a Mac

    init(_ values: SyncRemoveValues) {
        let title = appLocalizedFormat("Remove “%@”?", values.mac)
        self = switch values.stage {
        case .asking:
            // With a failure the Remove can't begin, whatever the answer.
            Self(title, appLocalized("Is this Mac lost or out of your control?"), .none,
                 [.cancel, .lost(isEnabled: values.canBeAnswered), .notLost(isEnabled: values.canBeAnswered)], failure: values.failure)
        case .confirming:
            Self(title, appLocalized("It keeps what it received. Its changes applied on this Mac stay in effect."),
                 .removal(Self.removal(values)), [.back, .cancel, .remove],
                 failure: values.failure, isAuthenticating: values.isAuthenticating, isChanged: values.isChanged)
        // The new key ends with the sheet, and with it the Remove. Any other goes on.
        case .removing: Self(title, nil, .working, values.replacesKey ? [.cancel] : [.close])
        case .recoveryKey(let stage): Self(stage)
        }
    }

    private static func removal(_ values: SyncRemoveValues) -> Removal {
        let canChoose = values.recoveryKey == .setByAnother
        return Removal(
            added: values.added.isEmpty ? [] : [BackupNameList(
                id: "added-by", title: appLocalizedFormat("Added by “%@”:", values.mac), names: values.added)],
            clearedKey: values.recoveryKey == .setByThatMac
                ? appLocalized("It set the recovery key. Removing it clears the key.") : nil,
            choice: canChoose ? values.choice : nil,
            choices: !canChoose ? [] : values.canReplaceKey ? [.keep, .clear, .replace] : [.keep, .clear],
            withoutKey: values.leavesOneWithoutKey ? .stands : values.leavesOneMember && canChoose ? .notChosen : .never)
    }

    // MARK: Restore from iCloud

    init(_ values: SyncRestoreValues) {
        func screen(_ message: String?, _ content: Content, _ buttons: [Button]) -> Self {
            Self(appLocalized("Restore from iCloud"), message, content, buttons,
                 failure: values.failure, isAuthenticating: values.isAuthenticating)
        }
        self = switch values.stage {
        case .key(let problem): Self(keyEntry: problem, values.failure)
        case .reading: screen(appLocalized("Getting the library…"), .working, [.cancel])
        case .library(let library):
            screen(library.macs.isEmpty ? nil : appLocalized("If one of these Macs is still yours, add this Mac from it instead."),
                   .library(Self.library(library)), [.cancel, .review])
        case .preview(let preview, let library):
            screen(Self.replacing(preview), .preview(Self.preview(preview), changedLibrary: library.map(Self.library)),
                   (preview.replaced > 0 ? [.exportBackup] : [])
                       + [.cancel, .restore(isEnabled: preview.added > 0, replaces: preview.replaced > 0)])
        case .replacing: screen(nil, .working, [.close])
        case .foundingStopped: Self(appLocalized("Restored"), SyncSettingsPresentation.foundingText, .none, [.close])
        case .recoveryKey(let stage): Self(stage, afterRestore: true)
        }
    }

    private init(keyEntry problem: SyncRestoreKeyProblem?, _ failure: SyncFailure?) {
        (title, message, content) = (appLocalized("Restore from iCloud"), nil, .keyEntry)
        (buttons, isBusy) = ([.cancel, .open], false)
        feedback = problem.map { DevicesPresentation.Notice(text: Self.text($0), isWarning: true) } ?? failure?.notice
    }

    private static func text(_ problem: SyncRestoreKeyProblem) -> String {
        switch problem {
        case .typo:
            appLocalized("This recovery key is incomplete or has a typo. Check each group of four characters and try again.")
        case .opensNothing: appLocalized("This recovery key doesn't open any synced library.")
        case .replaced(let date):
            appLocalizedFormat("This recovery key was replaced or removed on %@.", DevicesPresentation.date(date, time: false))
        }
    }

    /// Without a Mac in it, nobody can add this one, and only the day is left to tell the library by.
    private static func library(_ library: SyncRestoreLibrary) -> Library {
        let count = AppLanguage.localizedCount("%lld Macs", oneKey: "%lld Mac", count: library.macs.count,
                                               language: AppLanguage.current)
        return Library(macs: library.macs.isEmpty ? [] : [BackupNameList(id: "library", title: count, names: library.macs)],
                       lastActive: appLocalizedFormat("Last active %@", DevicesPresentation.date(library.lastActive, time: true)))
    }

    private static func replacing(_ preview: SyncRestoreCounts) -> String? {
        line("This replaces the %lld credentials on this Mac.", oneKey: "This replaces the %lld credential on this Mac.",
             preview.replaced)
    }

    private static func preview(_ preview: SyncRestoreCounts) -> Preview {
        Preview(added: BackupImportCopy.credentials(preview.added), addsNothing: preview.added == 0, lines: [
            line("%lld changes are missing.", oneKey: "%lld change is missing.", preview.missing),
            line("%lld changes need a newer Ask Key.", oneKey: "%lld change needs a newer Ask Key.", preview.needingUpdate),
            line("%lld conflicts will be kept as separate credentials.",
                 oneKey: "%lld conflict will be kept as separate credentials.", preview.conflicts),
            SyncLibraryPresentation.undecided(preview.undecided),
        ].compactMap { $0 })
    }

    /// Nil if there are none.
    private static func line(_ key: String, oneKey: String, _ count: Int) -> String? {
        count == 0 ? nil : AppLanguage.localizedCount(key, oneKey: oneKey, count: count, language: AppLanguage.current)
    }
}
