import AskKeyDevices
import AskKeyVault
import Observation
import SwiftUI

/// The decisions that sync leaves to the person: what is open, the sheet for one of them, and what happens to a choice
/// (credential-sync spec → Mac App and copy). It holds plaintext only between a reveal and the end of the open table, the
/// sheet or the management session.
@MainActor
@Observable
final class SyncConflictViewModel {
    typealias Subject = SyncDecisionRow.Subject

    private(set) var decisions = SyncDecisions()
    /// No row of Credentials to Change can be marked now.
    private(set) var isMarkingRevoked = false
    private(set) var sheet: SyncDecisionSheet?
    /// The choice at a fork of the library that this Mac is a member of.
    let chooser: SyncChooserModel

    private let calls: SyncDecisionCalls
    private let hasSession: () -> Bool
    private let authenticate: (String) async -> ManagementAuthenticationResult
    /// What the person does on a sheet keeps the management session, as in the other sheets.
    private let noteActivity: () -> Void

    /// Goes up when a sheet opens or closes. What was started for an earlier one is dropped.
    @ObservationIgnored private var visit = 0
    /// Goes up when the management session ends. A read from before then is dropped.
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var needsAnotherRead = false

    init(calls: SyncDecisionCalls, hasSession: @escaping () -> Bool,
         authenticate: @escaping (String) async -> ManagementAuthenticationResult, noteActivity: @escaping () -> Void = {}) {
        self.calls = calls
        chooser = SyncChooserModel(calls: calls.fork, authenticate: authenticate)
        self.hasSession = hasSession
        self.authenticate = authenticate
        self.noteActivity = noteActivity
    }

    // MARK: What is open

    /// Reads what is open. One read runs at a time, and what comes meanwhile asks for one more.
    func refresh() {
        guard hasSession() else { return }
        needsAnotherRead = true
        guard reading == nil else { return }
        reading = Task {
            while needsAnotherRead {
                needsAnotherRead = false
                let (session, list) = (session, calls.list)
                let result = await Self.offMain(list)
                // If a read fails, what is open stays as it was read last.
                if session == self.session, case .success(let decisions) = result { self.decisions = decisions }
            }
            reading = nil
        }
    }

    /// Everything that changed until now is in `decisions`, unless the read fails.
    func refreshed() async {
        refresh()
        await reading?.value
    }

    /// The management session has ended: nothing that was read stays.
    func endSession() {
        session += 1
        needsAnotherRead = false
        close()
        chooser.endSession()
        decisions = SyncDecisions()
    }

    /// Runs **Mark as Revoked**. Its row goes then, and the next one moves to where the pointer is. A second click would mark that
    /// one, which nobody can take back, so none counts until a moment after the rows are the new ones.
    func markRevoked(_ write: () async -> Void) async {
        guard !isMarkingRevoked else { return }
        isMarkingRevoked = true
        await write()
        await refreshed()
        await calls.waitForSecondClick()
        isMarkingRevoked = false
    }

    // MARK: The sheet

    func open(_ row: SyncDecisionRow) {
        guard sheet == nil, row.isEnabled, hasSession() else { return }
        visit += 1
        let visit = visit
        sheet = SyncDecisionSheet(subject: row.subject, isInLibrary: decisions.isInLibrary)
        Task { await show(row.subject, isOutOfDate: false, feedback: nil, visit) }
    }

    func close() {
        guard sheet != nil else { return }
        visit += 1
        sheet = nil
    }

    var name: String {
        get { sheet?.name ?? "" }
        set {
            sheet?.name = newValue
            noteActivity()
        }
    }

    func setChecked(_ digest: SyncDigest, _ isChecked: Bool) {
        guard sheet?.work == nil else { return }
        if isChecked { sheet?.unchecked.remove(digest) } else { sheet?.unchecked.insert(digest) }
        noteActivity()
    }

    /// Opens the table of one held change, and closes the one before.
    func toggleTable(_ digest: SyncDigest) {
        guard let sheet, sheet.work == nil else { return }
        self.sheet?.revealed = nil
        self.sheet?.opened = sheet.opened == digest ? nil : digest
        noteActivity()
    }

    func hidePlaintext() {
        sheet?.revealed = nil
        noteActivity()
    }

    /// The contents and the private notes of the table that is open.
    func reveal() {
        guard let sheet else { return }
        let calls = calls
        let (token, read): (Data, (ManagementAuthenticator) throws -> SyncSides?)
        switch sheet.subject {
        case .conflict(let conflict): (token, read) = (conflict.token, { try calls.revealConflict(conflict, $0) })
        case .held(let changes):
            guard let hold = changes.holds.first(where: { $0.digest == sheet.opened }) else { return }
            (token, read) = (hold.token, { try calls.revealHeld(hold, $0) })
        case .collision: return
        }
        act { model, visit in
            guard let sides = await model.attempt(CredentialManagementCopy.revealReason, visit, read) else { return }
            model.sheet?.revealed = sides.map { .init(token: token, sides: $0) }
            model.sheet?.work = nil
        }
    }

    // MARK: Choices

    func resolve(_ choice: SyncResolutionChoice) {
        guard let sheet, case .conflict(let conflict) = sheet.subject, sheet.sides[conflict.token] != nil else { return }
        let calls = calls
        decide([{ try calls.resolve(conflict, choice, $0) }])
    }

    func rename() {
        guard let sheet, case .collision(let collision) = sheet.subject else { return }
        let calls = calls
        decide([{ try calls.rename(collision, sheet.name, $0) }])
    }

    /// Keep or Discard for the checked ones.
    func decide(_ choice: SyncHoldChoice) {
        guard let holds = sheet?.next(choice), !holds.isEmpty else { return }
        let calls = calls
        decide(holds.map { hold in { try calls.decide(hold, choice, $0) } })
    }

    /// Each decision has a system authentication of its own (ADR 0017 → Receiving a version). The first that is not made ends
    /// the row, and those before it stand.
    private func decide(_ writes: [(ManagementAuthenticator) throws -> Void]) {
        act { model, visit in
            for write in writes {
                guard await model.attempt(SyncResolutionCopy.resolveReason, visit, write) != nil else { return }
            }
            await model.finish(visit)
        }
    }

    private func act(_ body: @escaping @MainActor (SyncConflictViewModel, Int) async -> Void) {
        guard let sheet, sheet.work == nil else { return }
        self.sheet?.work = .acting
        self.sheet?.feedback = nil
        let visit = visit
        Task { await body(self, visit) }
    }

    /// System authentication, then `work` off the main thread. Whatever fails is said on the sheet, and then this is nil.
    private func attempt<Value>(_ reason: String, _ visit: Int, _ work: @escaping (ManagementAuthenticator) throws -> Value) async -> Value? {
        let result = await authenticate(reason)
        guard visit == self.visit else { return nil }
        guard case .authenticated(let authenticator) = result else {
            await showAgain(feedback: Self.feedback(result), visit)
            return nil
        }
        let outcome = await Self.offMain { try work(authenticator) }
        // The session ended meanwhile. What was written shows at the next visit.
        guard visit == self.visit else { return nil }
        switch outcome {
        case .success(let value):
            return value
        case .failure(SyncResolutionError.notOpen):
            await finish(visit)
        case .failure(SyncResolutionError.changed):
            sheet?.revealed = nil
            await showAgain(feedback: Self.changed, visit)
        case .failure(let error):
            await showAgain(feedback: Self.feedback(error), visit)
        }
        return nil
    }

    /// The matter is decided, here or elsewhere. Of held changes some may be left.
    private func finish(_ visit: Int) async {
        guard case .held = sheet?.subject else {
            close()
            return refresh()
        }
        await showAgain(feedback: nil, visit)
    }

    // MARK: Reading what the sheet shows

    private func showAgain(feedback: DevicesPresentation.Notice?, _ visit: Int) async {
        guard let subject = sheet?.subject else { return }
        sheet?.work = .rereading
        await show(subject, isOutOfDate: true, feedback: feedback, visit)
    }

    private func show(_ subject: Subject, isOutOfDate: Bool, feedback: DevicesPresentation.Notice?, _ visit: Int) async {
        let result = await contents(of: subject, isOutOfDate: isOutOfDate)
        guard visit == self.visit else { return }
        switch result {
        case .success(let contents?):
            let isTheSame = sheet?.show(contents) ?? true
            sheet?.feedback = isTheSame ? feedback ?? contents.failure.map(Self.feedback) : Self.changed
        case .success(nil):
            close()
        case .failure(let error):
            // Nothing can be chosen that this sheet could not show.
            sheet?.sides = [:]
            sheet?.revealed = nil
            sheet?.feedback = Self.feedback(error)
            sheet?.work = nil
        }
    }

    /// The sides of what the sheet is about. If that has changed, it is read again, and nil says that it is decided.
    private func contents(of subject: Subject, isOutOfDate: Bool) async -> Result<SyncDecisionSheet.Contents?, any Error> {
        var (subject, isOutOfDate) = (subject, isOutOfDate)
        let calls = calls
        for _ in 0..<3 {
            if isOutOfDate {
                await refreshed()
                guard let current = decisions.current(subject) else { return .success(nil) }
                subject = current
            }
            let (asked, isInLibrary) = (subject, decisions.isInLibrary)
            let result = await Self.offMain { try calls.contents(of: asked, isInLibrary: isInLibrary) }
            switch result {
            case .success(let contents): return .success(contents)
            case .failure(SyncResolutionError.changed), .failure(SyncResolutionError.notOpen): isOutOfDate = true
            case .failure(let error): return .failure(error)
            }
        }
        return .failure(SyncResolutionError.changed)
    }

    private static func offMain<Value>(_ work: @escaping () throws -> Value) async -> Result<Value, any Error> {
        await Task.detached(priority: .userInitiated) { Result { try work() } }.value
    }

    // MARK: What failed

    static var changed: DevicesPresentation.Notice {
        .init(text: appLocalized("Something changed. Review it again."), isWarning: false)
    }

    static func feedback(_ result: ManagementAuthenticationResult) -> DevicesPresentation.Notice? {
        let feedback: PairingFeedback? = switch result {
        case .authenticated: nil
        case .cancelled: .authenticationCancelled
        case .failed: .authenticationFailed
        }
        return PairingSheetPresentation.authenticationFeedback(feedback).map { .init(text: $0, isWarning: true) }
    }

    static func feedback(_ error: any Error) -> DevicesPresentation.Notice {
        .init(text: error is VaultError ? UserFacingCopy.message(for: error) : appLocalized("That didn't work. Try again."),
              isWarning: true)
    }
}

extension SyncDecisions {
    /// The same matter as it is now, or nil if nothing of it is open.
    fileprivate func current(_ shown: SyncDecisionRow.Subject) -> SyncDecisionRow.Subject? {
        let credentialID: String? = if case .held(let changes) = shown { changes.credentialID } else { nil }
        let open = rows(of: credentialID).map(\.subject)
        // A newer version from that Mac takes the place of the one that was shown.
        return open.first { $0.isSame(as: shown) } ?? open.first { $0.isOfTheSameItem(as: shown) }
    }
}

extension SyncDecisionCalls {
    fileprivate func contents(of subject: SyncDecisionRow.Subject, isInLibrary: Bool) throws -> SyncDecisionSheet.Contents {
        var sides: [Data: SyncSides] = [:]
        var freeName: String?, failure: (any Error)?
        switch subject {
        case .conflict(let conflict): sides[conflict.token] = try conflictSides(conflict)
        case .held(let changes):
            for hold in changes.holds {
                do {
                    sides[hold.token] = try heldSides(hold)
                } catch let error as SyncResolutionError {
                    // For `notReady`, what stands here depends on the change that is decided first.
                    if error != .notReady { throw error }
                } catch {
                    // The others can still be decided.
                    failure = error
                }
            }
        case .collision(let collision): freeName = try self.freeName(collision)
        }
        return .init(subject: subject, isInLibrary: isInLibrary, sides: sides, freeName: freeName, failure: failure)
    }
}
