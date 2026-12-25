import AskKeyDevices
import AskKeyVault
import Foundation

/// **Restore from iCloud…**, and the offer to delete the library that it came from (credential-sync spec → Recovery key,
/// rotation and restore). The sheet shows where a `SyncRestoreFlow` stands, which asks for the system authentication itself,
/// and ends with the offer of a new recovery key. Only the flow holds the key that is typed.
extension SyncSettingsViewModel {
    /// What the person has opened, until it closes.
    @Observable
    @MainActor
    final class RestoreSheet {
        let flow: SyncRestoreFlow
        /// From the press, before the flow starts checking.
        fileprivate var isRestoring = false
        /// The backup that is saved before anything is replaced, once the system has answered.
        fileprivate(set) var export: BackupExportFlow?
        /// Awaits that answer. Its cancellation closes the prompt.
        fileprivate var exporting: Task<Void, Never>?
        fileprivate var exportFailure: SyncFailure?
        /// The list that was clicked last is not one of those that stand there now.
        fileprivate var hasOtherLists = false
        /// The sheet goes on with the new library's recovery key.
        fileprivate var isOffering = false

        fileprivate init(_ flow: SyncRestoreFlow) { self.flow = flow }
    }

    /// **Delete** of the old library. Once the person is authenticated it goes on without the page.
    @Observable
    @MainActor
    final class OldLibraryAnswer {
        fileprivate let library: SyncID
        fileprivate var hasReturned = false
        fileprivate var failure: SyncFailure?
        /// The system has not answered yet.
        @ObservationIgnored fileprivate var isAsking = true
        @ObservationIgnored fileprivate var call: Task<Void, Never>?

        fileprivate init(_ library: SyncID) { self.library = library }
    }

    // MARK: Values

    /// Nil when there is no sheet, and at a fork, for which it has `restoreFork`.
    var restoreValues: SyncRestoreValues? {
        guard let sheet = restoreSheet, let stage = stage(of: sheet) else { return nil }
        return SyncRestoreValues(stage: stage, isAuthenticating: sheet.exporting != nil,
                                 failure: sheet.exportFailure ?? sheet.flow.failure.flatMap(SyncFailure.init(ofRestore:)))
    }

    private func stage(of sheet: RestoreSheet) -> SyncRestoreValues.Stage? {
        switch sheet.flow.phase {
        case .key: return .key(sheet.flow.failure.flatMap(SyncRestoreKeyProblem.init))
        case .reading, .checking: return .reading
        case .library(let preview): return .library(SyncRestoreLibrary(preview))
        case .preview where sheet.isRestoring: return .reading
        case .preview(let preview, let hasChanged):
            return .preview(SyncRestoreCounts(preview), changedLibrary: hasChanged ? SyncRestoreLibrary(preview) : nil)
        case .replacing, .founding: return .replacing
        case .foundingStopped: return .foundingStopped
        case .restored: return sheet.isOffering ? recoveryKeyStage.map(SyncRestoreValues.Stage.recoveryKey) : .replacing
        case .fork, .ended: return nil
        }
    }

    /// The sides of a fork, of which the person picks one.
    var restoreFork: SyncChooserSheet.Content? {
        guard let sheet = restoreSheet, case .fork(let fork) = sheet.flow.phase else { return nil }
        let failure = sheet.flow.failure.flatMap(SyncFailure.init(ofRestore:))?.notice
        return .init(lists: .known(lists(of: fork)), feedback: sheet.hasOtherLists ? SyncConflictViewModel.changed : failure)
    }

    /// An earlier entry of this Mac may still be on them.
    private func lists(of fork: SyncOpenFork) -> [SyncListChoice] {
        fork.branches.map { SyncListChoice($0, ownAdmission: members?.ownAdmission) }
    }

    private var restorePreview: SyncRestorePreview? {
        if case .preview(let preview, _)? = restoreSheet?.flow.phase { preview } else { nil }
    }

    /// They are made together with the values that are drawn: **Restore** is for the preview that the person sees, and
    /// **Cancel** ends the step or the restore, whichever was on screen.
    var restoreActions: SyncRestoreActions {
        let shown = restorePreview, stopsStep = restoreSheet?.flow.isCancellable == true
        return SyncRestoreActions(
            type: { self.typeRecoveryKey($0) },
            open: { self.findLibrary($0) },
            review: { self.reviewRestore() },
            exportBackup: { self.exportBackup() },
            restore: { self.restore(shown) },
            cancel: { if stopsStep { self.restoreSheet?.flow.cancel() } else { self.closeRestoreSheet() } },
            close: { self.closeRestoreSheet() },
            recoveryKey: recoveryKeyActions)
    }

    // MARK: Opening and closing

    func restoreFromICloud() {
        guard mayOpen(), hasSession() else { return }
        wantsToRestore = false
        do {
            restoreSheet = RestoreSheet(try devices.coordinator.beginSyncRestore { mac, number in
                SyncDecisionText.renameSuffix(mac: mac)(number)
            })
        } catch {
            let failure = (error as? SyncEnrollmentRefusal).map { SyncFailure.refused(SyncStartRefusal(.enrollment($0))) }
            window?.errorMessage = (failure ?? .other).notice.text
        }
    }

    /// **Cancel**, **Close**, and the end of the page or of the management session. What is being replaced is replaced, and the
    /// founding waits for the group's **Continue**.
    func closeRestoreSheet() {
        guard let sheet = restoreSheet else { return }
        restoreSheet = nil
        if sheet.isOffering { closeRecoveryKey() }
        sheet.exporting?.cancel()
        sheet.export?.cancel()
        sheet.flow.close()
    }

    /// After every change: the sheet closes with its flow, or with the recovery key that it went on to.
    func settleRestoreSheet() {
        guard let sheet = restoreSheet else { return }
        switch sheet.flow.phase {
        case .ended(let end):
            closeRestoreSheet()
            switch end {
            case .accountChanged: window?.errorMessage = SyncFailure.stopped(.otherAccount).notice.text
            // If only the vault's session has, the page locks too.
            case .managementSessionEnded: _ = hasSession()
            case .closed: break
            }
        case .restored where sheet.isOffering && recoveryKeyStep == nil: closeRestoreSheet()
        default: break
        }
    }

    // MARK: Steps

    /// Typing keeps the session open.
    private func typeRecoveryKey(_ text: String) {
        guard let flow = restoreSheet?.flow, flow.phase == .key else { return }
        flow.key = text
        flow.noteActivity()
    }

    /// **Continue** with the key.
    private func findLibrary(_ key: String) {
        guard let flow = restoreSheet?.flow, flow.phase == .key, hasSession() else { return }
        flow.key = key
        Task { await flow.find() }
    }

    /// **Use This List**, as its card showed it. It changes nothing, so nobody is authenticated for it.
    func chooseRestoreList(_ list: SyncListChoice) {
        guard let sheet = restoreSheet, case .fork(let fork) = sheet.flow.phase, hasSession() else { return }
        let branch = lists(of: fork).contains(list) ? fork.branches.first { $0.child == list.id } : nil
        sheet.hasOtherLists = branch == nil
        guard let branch else { return }
        Task { await sheet.flow.choose(branch) }
    }

    /// **Continue** with the library.
    private func reviewRestore() {
        guard let flow = restoreSheet?.flow, hasSession() else { return }
        flow.showPreview()
    }

    private func restore(_ shown: SyncRestorePreview?) {
        guard let sheet = restoreSheet, !sheet.isRestoring, sheet.exporting == nil, sheet.export == nil,
              let shown, shown == restorePreview, hasSession() else { return }
        sheet.isRestoring = true
        sheet.exportFailure = nil
        Task {
            await sheet.flow.restore()
            sheet.isRestoring = false
            // Also without the sheet: as long as the last count says that nothing is here, the first-run page comes back. A window
            // that outlives the vault's session would say why it can't read the rest, so it locks first.
            _ = hasSession()
            window?.refreshCredentialSummary()
            guard sheet.flow.phase == .restored else { return }
            // Only the membership has brought the offer.
            await readToTheEnd()
            guard restoreSheet === sheet, !sheet.isOffering else { return }
            sheet.isOffering = true
            offerRecoveryKeyAfterRestoring()
            settleRestoreSheet()
        }
    }

    // MARK: A backup first

    private func exportBackup() {
        guard let sheet = restoreSheet, !sheet.isRestoring, sheet.exporting == nil, sheet.export == nil,
              let preview = restorePreview, let window, hasSession(), sheet.flow.noteActivity() else { return }
        let export = BackupExportFlow(vault: window, operations: backup)
        sheet.exportFailure = nil
        sheet.exporting = Task {
            let hasStarted = await export.start()
            sheet.exporting = nil
            guard restoreSheet === sheet, restorePreview == preview else { return export.cancel() }
            if hasStarted {
                sheet.export = export
            } else if window.errorMessage != nil {
                // The window's alert would wait below this sheet.
                (window.errorMessage, sheet.exportFailure) = (nil, .other)
            }
        }
    }

    /// Its sheet has saved the file, or was cancelled.
    func closeExport() {
        restoreSheet?.export?.cancel()
        restoreSheet?.export = nil
    }

    // MARK: The old library

    /// The one that the last status offers to delete.
    private var offeredLibrary: SyncRestoredLibrary? { if case .running(let status?) = state { status.restoredLibrary } else { nil } }

    /// The names of its Macs.
    var oldLibrary: [String]? { offeredLibrary?.members }

    /// After the deletion it runs on until the next status.
    var oldLibraryQuestion: SyncQuestion? {
        guard let answer = oldLibraryAnswer, !answer.hasReturned || offeredLibrary?.libraryID == answer.library else { return nil }
        return SyncQuestion(subject: .oldLibrary, isRunning: answer.failure == nil, failure: answer.failure)
    }

    func keepOldLibrary() async {
        guard let library = offeredLibrary?.libraryID, mayOpen() else { return }
        await act(.keepOldLibrary) { try sync.keepRestoredLibrary(library) }
    }

    func deleteOldLibrary() {
        guard let library = offeredLibrary?.libraryID, mayOpen(), hasSession() else { return }
        let answer = OldLibraryAnswer(library), authenticate = devices.coordinator.environment.authenticate
        oldLibraryAnswer = answer
        answer.call = Task {
            do {
                try await sync.deleteRestoredLibrary(library) { reason, arguments in
                    let result = await authenticate(reason, arguments)
                    answer.isAsking = false
                    return result
                }
            } catch {
                answer.failure = SyncFailure(error) ?? .other
            }
            answer.hasReturned = true
        }
    }

    /// The page or the management session ends, or the page opens again. A deletion that the person is authenticated for goes
    /// on, and what became of it, the next status says.
    func leaveOldLibrary() {
        guard let answer = oldLibraryAnswer, answer.isAsking || answer.failure != nil else { return }
        answer.call?.cancel()
        oldLibraryAnswer = nil
    }
}

private extension SyncRestoreKeyProblem {
    /// Nil if it is not the key's.
    init?(_ failure: SyncRestoreFlow.Failure) {
        switch failure {
        case .malformedKey: self = .typo
        case .doesNotOpen: self = .opensNothing
        case .keyEnded(let date): self = .replaced(date)
        case .needsNewerVersion, .nothingToRestore, .refused, .unavailable, .joining, .notAuthenticated, .failed, .other: return nil
        }
    }
}

private extension SyncRestoreLibrary {
    init(_ preview: SyncRestorePreview) { self.init(macs: preview.members, lastActive: preview.lastActivity) }
}

private extension SyncRestoreCounts {
    init(_ preview: SyncRestorePreview) {
        self.init(replaced: preview.credentialsHere, added: preview.credentials, missing: preview.missing,
                  conflicts: preview.openConflicts, needingUpdate: preview.needsUpdate, undecided: preview.decisionsEnding)
    }
}

extension SyncFailure {
    /// Nil for what the key's own line says (`SyncRestoreKeyProblem`).
    init?(ofRestore failure: SyncRestoreFlow.Failure) {
        switch failure {
        case .malformedKey, .doesNotOpen, .keyEnded: return nil
        case .needsNewerVersion, .joining(.needsUpdate): self = .stopped(.needsNewerVersion)
        case .refused(let refusal): self = .refused(SyncStartRefusal(.enrollment(refusal)))
        // The gate has closed, which passes.
        case .failed(.stalePermit), .joining(.failed(.stalePermit)): self = .refused(.device(.iCloudUnavailable))
        case .failed(let error), .joining(.failed(let error)): self.init(error as any Error)
        case .unavailable(let state), .joining(.unavailable(let state)): self.init(SyncUnavailable(state: state))
        case .notAuthenticated: self = .authenticationFailed
        case .joining, .nothingToRestore, .other: self = .other
        }
    }
}
