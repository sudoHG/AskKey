import AskKeyDevices
import AskKeyVault
import Foundation

/// A button of what `SyncSettingsValues.library` adds to the group.
struct SyncGroupButton: Equatable {
    enum Role {
        case plain
        /// Opens what cannot be taken back.
        case irreversible
        /// The answer that does it.
        case danger
    }

    let title: String
    let identifier: String
    let action: SyncGroupAction
    let role: Role
    let isEnabled: Bool
    /// A small spinner stands before the one that was clicked.
    let hasSpinner: Bool

    init(title: String, _ identifier: String, _ action: SyncGroupAction, _ role: Role = .plain, isEnabled: Bool = true,
         hasSpinner: Bool = false) {
        (self.title, self.identifier, self.action, self.role) = (appLocalized(title), identifier, action, role)
        (self.isEnabled, self.hasSpinner) = (isEnabled, hasSpinner)
    }
}

/// What stands at the end of the row of a member that is not this Mac.
enum SyncMemberRemoval: Equatable {
    case button(SyncGroupButton)
    /// Its Remove goes on without its sheet.
    case running
}

extension SyncSettingsPresentation {
    /// Whether the question that the person has opened has its row. One that stands by itself has no **Cancel**.
    var hasOpenQuestion: Bool {
        rows.contains { row in
            if case .question(_, let buttons) = row { buttons.contains { $0.action == .cancel } } else { false }
        }
    }

    var canConfirmQuestion: Bool {
        rows.contains { row in
            if case .question(_, let buttons) = row { buttons.contains { $0.action == .confirm && $0.isEnabled } } else { false }
        }
    }
}

/// The rows that the recovery key and the ways out of a library add to the group, and which of their buttons are on.
struct SyncLibraryPresentation {
    typealias Row = SyncSettingsPresentation.Row
    typealias Line = SyncSettingsPresentation.Line

    /// More of them would not fit into a question.
    private static let namedCredentials = 5

    private let values: SyncSettingsValues
    private let library: SyncLibraryValues
    /// Nil while nothing syncs, and before one was read.
    private let status: SyncStatus?

    init?(_ values: SyncSettingsValues, _ status: SyncStatus? = nil) {
        guard let library = values.library else { return nil }
        (self.values, self.library, self.status) = (values, library, status)
    }

    // MARK: Which buttons are on

    private var attention: SyncSettingsPresentation.Attention? { status.flatMap(SyncSettingsPresentation.attention) }
    private var isGone: Bool { status?.fetchFailure == .zoneMissing }

    /// Whatever stands above the status turns these off, as it does **Add a Mac to Sync…**.
    private var canChangeKey: Bool { !values.isActing && attention == nil }

    private var canReachLibrary: Bool { !values.isActing && !isGone && status?.fetchFailure != .notResponding }

    /// An Add that has begun may still arrive, so nothing that would cut it off begins.
    private var canDelete: Bool { status != nil && canReachLibrary && values.begun == nil }

    private var canRemove: Bool { canReachLibrary && status?.needsNewerVersion != true && status?.freeze != .fork }

    /// Where sync cannot go on, neither does an Add that has begun, and this is the only way out.
    private var canLeave: Bool { !values.isActing && (leavesHereOnly || canSendLeave && values.begun == nil) }

    private var canSendLeave: Bool { status != nil && attention == nil }

    /// Sync cannot go on in these states, so a Leave sends nothing and ends it on this Mac alone.
    private var leavesHereOnly: Bool {
        guard let status else {
            // A check of the account passes, and so does the time before a status was read.
            return [.unreadable, .waiting(.accountChanged), .waiting(.noAccount), .waiting(.restricted)].contains(values.state)
        }
        let isFrozenForNow = status.freeze.map { $0 != .fork } ?? false
        return isGone || status.isOverQuota || status.needsNewerVersion || status.isCounterMarkRefused || isFrozenForNow
    }

    // MARK: Whom a Leave leaves behind

    private func isOther(_ entry: SyncMemberList.Entry) -> Bool { entry.departure == nil && entry.admission != values.ownAdmission }
    private var others: Int { values.admissions.count(where: isOther) }

    /// Not while the members are not known.
    private var isOnlyMember: Bool {
        others == 0 && values.admissions.contains { $0.departure == nil && $0.admission == values.ownAdmission }
    }

    /// The one Mac that would be left has no key, or only one that this Mac or one that has left has set.
    private var leavesOneWithoutKey: Bool {
        guard others == 1 else { return false }
        return switch library.recoveryKey {
        case .unknown: false
        case .notSet: true
        case .set(let key): !values.admissions.contains { $0.admission == key.setter && isOther($0) }
        }
    }

    /// The others clear the key that this Mac has set once they hear that it left.
    private var clearedKey: String? {
        guard !leavesHereOnly, others > 0, case .set(let key) = library.recoveryKey, key.setter == values.ownAdmission else { return nil }
        return appLocalized("This Mac set the recovery key. Leaving clears it.")
    }

    // MARK: In no library

    func erase() -> [SyncGroupButton] {
        [SyncGroupButton(title: "Erase Local Data…", "erase", .eraseLocalData, .irreversible)]
    }

    func restore(isEnabled: Bool) -> [SyncGroupButton] {
        [SyncGroupButton(title: "Restore from iCloud…", "restore", .restore, isEnabled: isEnabled)]
    }

    // MARK: The library is gone

    /// Takes the place of the status and of **Add a Mac to Sync…**; nil while the library is there.
    func startOver(below lines: [Line]) -> [Row]? {
        guard isGone else { return nil }
        let button = SyncGroupButton(title: "Start Over…", "start-over", .startOver, isEnabled: !values.isActing)
        let sentence = appLocalized("This starts a new synced library from this Mac. Your other Macs have to join again.")
        return [.libraryGone(lines, startOver: button)]
            + question(.startOver, [sentence, Self.undecided(library.undecidedCount)], title: "Start Over", isEnabled: !values.isActing)
    }

    // MARK: The members

    func removal(of admission: SyncDigest) -> SyncMemberRemoval? {
        guard let own = values.ownAdmission, admission != own else { return nil }
        if library.removals[admission] == .running { return .running }
        return .button(SyncGroupButton(title: "Remove…", "remove", .remove(admission), .irreversible, isEnabled: canRemove))
    }

    func failure(of admission: SyncDigest) -> Line? {
        guard case .failed(let failure)? = library.removals[admission] else { return nil }
        return failure.asOf(status).notice
    }

    /// A Mac that left without saying whether it is lost, while it could read something that nobody has changed.
    func departures() -> [Row] {
        library.departures.filter(\.asks).map { departure in
            let admission = departure.admission
            func answer(_ title: String, _ exposure: SyncStatement.Exposure, _ identifier: String) -> SyncGroupButton {
                SyncGroupButton(title: title, identifier, .answerDeparture(admission, exposure), isEnabled: !values.isActing,
                                hasSpinner: isRunning(.departure(admission, exposure)))
            }
            let isAnswered = [SyncStatement.Exposure.lostOrOutOfControl, .replacedOrReset].contains {
                library.question?.subject == .departure(admission, $0)
            }
            return row([appLocalizedFormat("“%@” left sync. Is it lost or out of your control?", departure.mac ?? "Mac")],
                       [answer("Yes", .lostOrOutOfControl, "lost"), answer("No, It Was Replaced or Reset", .replacedOrReset, "replaced")],
                       isAnswered: isAnswered)
        }
    }

    /// The offer that a restore leaves. Both answers are on and off together, so that nothing pushes towards one.
    func oldLibrary() -> [Row] {
        guard let macs = library.oldLibrary else { return [] }
        return [row([appLocalized("Restored. Delete the old library from iCloud?"), macs.isEmpty ? nil : Self.list(macs)],
                    [SyncGroupButton(title: "Keep", "keep-old", .keepOldLibrary, isEnabled: canReachLibrary),
                     SyncGroupButton(title: "Delete", "delete-old", .deleteOldLibrary, .danger, isEnabled: canReachLibrary,
                                     hasSpinner: isRunning(.oldLibrary))],
                    isAnswered: library.question?.subject == .oldLibrary)]
    }

    // MARK: The recovery key

    func recoveryKey() -> [Row] {
        switch library.recoveryKey {
        case .unknown:
            return []
        case .notSet:
            let later = library.offersRecoveryKey
                ? [SyncGroupButton(title: "Later", "decline-key", .declineRecoveryKey, isEnabled: canChangeKey)] : []
            let create = SyncGroupButton(title: "Create…", "create-key", .createRecoveryKey, isEnabled: canChangeKey)
            return [.recoveryKey(Self.withoutKey, [], later + [create])]
        case .set(let key):
            return recoveryKey(key)
        }
    }

    private func recoveryKey(_ key: SyncSetRecoveryKey) -> [Row] {
        let place = key.isInICloud ? nil : appLocalized("Not in iCloud yet")
        let lines: [Line] = if key.isSaved {
            [Line(text: [appLocalizedFormat("Set by %@", values.macName(key.setter)), place].compactMap { $0 }.joined(separator: " · "),
                  isWarning: false)]
        } else {
            [Line(text: appLocalized("The recovery key wasn't saved."), isWarning: true)]
                + (place.map { [Line(text: $0, isWarning: false)] } ?? [])
        }
        return [.recoveryKey(appLocalized("Recovery Key"), lines, [
            SyncGroupButton(title: "Replace…", "replace-key", .replaceRecoveryKey, isEnabled: canChangeKey),
            SyncGroupButton(title: "Remove…", "remove-key", .removeRecoveryKey, .irreversible, isEnabled: canChangeKey),
        ])] + question(.removeRecoveryKey, [Self.withoutKey], title: "Remove", isEnabled: canChangeKey)
    }

    // MARK: The last row

    func deleteAndLeave() -> [Row] {
        let delete = SyncGroupButton(title: "Delete Synced Library from iCloud…", "delete-library", .deleteLibrary, .irreversible,
                                     isEnabled: canDelete)
        let sentence = appLocalized("Delete the synced library from iCloud? Every Mac keeps its own credentials.")
        return [.library([delete, leaveButton])]
            + question(.deleteLibrary, [sentence], title: "Delete", isEnabled: canDelete) + leaveQuestion()
    }

    /// While the account or the status is being read, either question stays. Only Leave applies at a lasting stop.
    func whileStopped() -> [Row] {
        if !leavesHereOnly, library.question?.subject == .deleteLibrary { return deleteAndLeave() }
        let question = leaveQuestion()
        guard leavesHereOnly || !question.isEmpty else { return [] }
        return [.library([leaveButton])] + question
    }

    private var leaveButton: SyncGroupButton {
        SyncGroupButton(title: "Leave Sync…", "leave", .leave, isEnabled: canLeave)
    }

    private func leaveQuestion() -> [Row] {
        guard let question = library.question, case .leave(let step) = question.subject else { return [] }
        let sentence = appLocalized("This Mac keeps its credentials and stops syncing.")
        let oldEntry = isGone || isOnlyMember ? nil : appLocalized("Remove its old entry on another Mac.")
        switch step {
        case .asked:
            let after = leavesHereOnly ? [oldEntry] : [clearedKey, leavesOneWithoutKey ? Self.withoutKey : nil]
            return self.question(question.subject, [sentence] + after, title: "Leave", isEnabled: canLeave)
        case .unsent(let names, let count):
            // It still sends, so its answers are on while everything else waits for it.
            return [row([Self.unsent(names, count: count), clearedKey],
                        [cancel(hasSpinner: !question.isRunning), SyncGroupButton(title: "Leave Anyway", "leave-anyway", .leaveAnyway, .danger,
                                                 isEnabled: !question.isRunning, hasSpinner: question.isRunning)],
                        isAnswered: true)]
        case .failed:
            let tryAgain = SyncGroupButton(title: "Try Again", "try-again", .confirm, isEnabled: !question.isRunning && canSendLeave)
            return [row([sentence, oldEntry],
                        [cancel()] + (leavesHereOnly ? [] : [tryAgain])
                            + [SyncGroupButton(title: "Leave Anyway", "leave-here-only", .leaveHereOnly, .danger,
                                               isEnabled: !question.isRunning, hasSpinner: question.isRunning)],
                        isAnswered: true)]
        }
    }

    // MARK: Questions

    /// A Leave and the removal of the key can be called off at any time, the others until the system has authenticated the person.
    private func cancel(hasSpinner: Bool = false) -> SyncGroupButton {
        let isEnabled = switch library.question?.subject {
        case .leave, .removeRecoveryKey: true
        default: !values.isActing || library.question?.isAuthenticating == true
        }
        return SyncGroupButton(title: "Cancel", "cancel-question", .cancel, isEnabled: isEnabled, hasSpinner: hasSpinner)
    }

    private func isRunning(_ subject: SyncQuestion.Subject) -> Bool {
        library.question?.subject == subject && library.question?.isRunning == true
    }

    /// The question below the row of its button, while it is the open one.
    private func question(_ subject: SyncQuestion.Subject, _ lines: [String?], title: String, isEnabled: Bool) -> [Row] {
        guard library.question?.subject == subject else { return [] }
        return [row(lines, [cancel(), SyncGroupButton(title: title, "confirm-question", .confirm, .danger, isEnabled: isEnabled,
                                                    hasSpinner: isRunning(subject))], isAnswered: true)]
    }

    /// `isAnswered`: the last failure is this one's, and stands below its sentences.
    private func row(_ lines: [String?], _ buttons: [SyncGroupButton], isAnswered: Bool) -> Row {
        let failure = isAnswered ? library.question?.failure?.asOf(status).notice.text : nil
        return .question((lines + [failure]).compactMap { $0 }.joined(separator: "\n"), buttons)
    }

    // MARK: Sentences that the sheets share

    static var withoutKey: String {
        appLocalized("Without a recovery key, a backup file is the only way back if every Mac is lost.")
    }

    /// Nil if there are none.
    static func undecided(_ count: Int) -> String? {
        count == 0 ? nil : AppLanguage.localizedCount("%lld undecided changes will be lost.",
                                                      oneKey: "%lld undecided change will be lost.",
                                                      count: count, language: AppLanguage.current)
    }

    private static func unsent(_ names: [String], count: Int) -> String {
        guard !names.isEmpty else {
            return AppLanguage.localizedCount("%lld changes waiting to send", oneKey: "%lld change waiting to send",
                                              count: count, language: AppLanguage.current)
        }
        guard names.count > namedCredentials || names.count < count else {
            return appLocalizedFormat("These may not have reached your other Macs: %@.", list(names))
        }
        // The ellipsis ends the sentence.
        return appLocalizedFormat("These may not have reached your other Macs: %@", list(names.prefix(namedCredentials) + ["…"]))
    }

    private static func list(_ names: some Sequence<String>) -> String {
        names.joined(separator: appLocalized("List separator"))
    }
}
