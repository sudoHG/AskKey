import AskKeyVault
import Foundation

/// **Start Over…** and **Delete Synced Library from iCloud…** (credential-sync spec → Removal, leaving, erase and reset). Either
/// question can be called off until the system has authenticated the person. From then on a Start Over is a founding, which has
/// its own row, and a deletion goes on without the page: its question shows where `SyncLibraryDeletion` stands.
extension SyncSettingsViewModel {
    /// What the person has pressed, until its question closes.
    @Observable
    @MainActor
    final class LibraryStep {
        let subject: SyncQuestion.Subject
        /// A Start Over first reads how many changes it ends, because the consent has to name them.
        fileprivate(set) var isAsked: Bool
        /// Nil until it was read.
        fileprivate(set) var undecidedCount: Int?
        /// Reads that number, or awaits the flow.
        fileprivate(set) var call: Task<Void, Never>?
        fileprivate(set) var failure: SyncFailure?

        fileprivate init(_ subject: SyncQuestion.Subject) { (self.subject, isAsked) = (subject, subject != .startOver) }
    }

    /// It also carries on whatever founding the group shows (`SyncSettingsViewModel+Founding.swift`).
    var startOver: SyncStartOver? { devices.coordinator.syncStartOver }
    private var deletion: SyncLibraryDeletion? { devices.coordinator.syncDeletion }
    var startOverState: SyncStartOverState { startOver?.state ?? .idle }
    var deletionState: SyncLibraryDeletionState { deletion?.state ?? .idle }

    // MARK: Values

    var undecidedCount: Int { libraryStep?.undecidedCount ?? 0 }

    var libraryQuestion: SyncQuestion? {
        switch deletionState {
        case .running: return SyncQuestion(subject: .deleteLibrary, isRunning: true)
        case .failed(let obstacle): return SyncQuestion(subject: .deleteLibrary, failure: SyncFailure(obstacle))
        case .deleted: return nil
        case .idle: break
        }
        // Once its founding stands, the group's row says where it is.
        guard let step = libraryStep, step.isAsked, step.subject != .startOver || startOverState != .founding else { return nil }
        return SyncQuestion(subject: step.subject, isRunning: step.call != nil, failure: step.failure, isAuthenticating: step.call != nil)
    }

    // MARK: Opening and closing

    func askToStartOver() {
        // One that still reads has no question yet.
        guard libraryStep?.subject != .startOver, mayOpen() else { return }
        let step = LibraryStep(.startOver)
        libraryStep = step
        readUndecided(step)
    }

    func askToDeleteLibrary() {
        guard mayOpen() else { return }
        libraryStep = LibraryStep(.deleteLibrary)
    }

    /// **Cancel**, the end of the page or of the management session, and whatever else opens. What has begun goes on.
    func closeLibraryQuestion() {
        let step = libraryStep
        libraryStep = nil
        // Without its question, the consent is that of the founding in the group, which may still go on with it.
        if step?.subject == .startOver {
            startOver?.cancelPrompt()
            startOver?.dismiss()
        }
        switch deletionState {
        case .running: break
        case .idle: if step?.subject == .deleteLibrary { step?.call?.cancel() }
        case .deleted, .failed: deletion?.dismiss()
        }
    }

    /// After every change: a question closes once its work is done or its row has gone.
    func settleLibraryQuestion() {
        switch deletionState {
        case .running: break
        case .deleted: closeLibraryQuestion()
        case .failed: if members != nil, state != .undetermined, !hasOpenQuestion { closeLibraryQuestion() }
        case .idle: if let step = libraryStep, step.call == nil, !hasOpenQuestion { closeLibraryQuestion() }
        }
    }

    // MARK: Steps

    /// The answer, and another try of what did not get through.
    func confirmLibraryQuestion() {
        guard let question = libraryQuestion, !question.isRunning else { return }
        guard hasSession() else { return closeLibraryQuestion() }
        if question.subject == .startOver {
            guard let step = libraryStep else { return }
            readUndecided(step, confirming: true)
        } else if let deletion {
            guard let window, SyncSettingsPresentation(values(in: window)).canConfirmQuestion else { return }
            let step = libraryStep ?? LibraryStep(.deleteLibrary)
            libraryStep = step
            // What the last one came to is no news any more.
            deletion.dismiss()
            run(step) { try await deletion.delete() }
        }
    }

    func refreshUndecided() {
        guard let step = libraryStep, step.subject == .startOver, step.isAsked, step.call == nil else { return }
        readUndecided(step)
    }

    private func readUndecided(_ step: LibraryStep, confirming: Bool = false) {
        guard let startOver else { return }
        let shown = step.undecidedCount
        step.failure = nil
        step.call = Task {
            let count = try? await startOver.decisionsEnding()
            guard libraryStep === step else { return }
            // Nobody has consented to losing a different number of changes.
            if confirming, let count, count == shown, window?.hasManagementSession == true, hasSession() {
                return run(step) { try await startOver.begin() }
            }
            (step.undecidedCount, step.failure) = (count, count == nil ? .other : nil)
            (step.isAsked, step.call) = (true, nil)
            settleLibraryQuestion()
        }
    }

    private func run(_ step: LibraryStep, _ flow: @escaping @MainActor () async throws -> Void) {
        step.failure = nil
        step.call = Task {
            do {
                // It may have been called off before this began.
                if libraryStep === step { try await flow() }
                if libraryStep === step { libraryStep = nil }
            } catch { step.failure = SyncFailure(error) }
            step.call = nil
            // Its row may have gone meanwhile, as when the library is there again.
            if libraryStep === step { settleLibraryQuestion() }
            readAgain()
        }
    }
}
