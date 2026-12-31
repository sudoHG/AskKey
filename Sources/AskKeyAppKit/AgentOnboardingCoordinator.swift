import Foundation
import Observation

@Observable
@MainActor
final class AgentOnboardingCoordinator {
    private(set) var sessions: [AgentClient: AgentClientOnboardingSession]
    var expandedClient: AgentClient?
    private var pinnedGroup: AgentAccessStatus?
    @ObservationIgnored private var refreshID = UUID()
    var operations: AgentOnboardingOperations
    var writeSettledHandler: (() -> Void)?

    private let clock: () -> Date
    private var cancellations: [AgentClient: AgentCheckCancellation] = [:]
    private var authenticationOperationID: UUID?
    private var authenticationTasks: [AgentClient: Task<AgentAuthenticationOutcome, Never>] = [:]

    init(
        operations: AgentOnboardingOperations = .inactive,
        clock: @escaping () -> Date = Date.init,
        initialSessions: [AgentClient: AgentClientOnboardingSession] = [:]
    ) {
        self.operations = operations
        self.clock = clock
        var sessions: [AgentClient: AgentClientOnboardingSession] = [:]
        for client in AgentClient.allCases {
            sessions[client] = initialSessions[client] ?? .idle
        }
        self.sessions = sessions
    }

    func session(for client: AgentClient) -> AgentClientOnboardingSession {
        sessions[client] ?? .idle
    }

    var hasInFlightWrite: Bool {
        sessions.values.contains { $0.attempt.phase.isWriteInFlight }
    }

    func appear() {
        refreshSettings()
    }

    func disappear() {
        refreshID = UUID()
        for client in AgentClient.allCases {
            cancelCheck(client)
            cancelAuthentication(client)
        }
        if let client = expandedClient, !session(for: client).blocksLook { collapse() }
    }

    func explain(_ client: AgentClient) {
        if expandedClient != client {
            pinnedGroup = group(for: client)
        }
        expandedClient = client
        var session = session(for: client)
        if session.attempt.phase == .idle {
            session.attempt.phase = .explanation
            sessions[client] = session
        }
    }

    func collapse() {
        if let client = expandedClient {
            cancelCheck(client)
            cancelAuthentication(client)
            if sessions[client]?.attempt.phase == .readyToConfirm {
                sessions[client]?.plan = nil
                sessions[client]?.attempt = .idle
                refreshSettings()
            }
            if let pending = sessions[client]?.pendingSettings {
                accept(pending, for: client)
            }
        }
        expandedClient = nil
        pinnedGroup = nil
    }

    func startCheck(_ client: AgentClient) async {
        var session = session(for: client)
        if session.attempt.phase.isInFlight { return }
        if expandedClient != client { explain(client) }
        let operationID = UUID()
        let cancellation = AgentCheckCancellation()
        session.operationID = operationID
        session.attempt.phase = .checking
        session.attempt.failure = nil
        session.attempt.message = ""
        sessions[client] = session
        cancellations[client] = cancellation
        expandedClient = client

        let before = await operations.look?(client)
        guard sessions[client]?.operationID == operationID else { return }
        let result: Result<AgentCheckReport, Error>
        do {
            result = .success(try await operations.check(client, cancellation))
        } catch {
            result = .failure(error)
        }
        guard await captureSettings(client, operationID: operationID) else { return }
        if let before, let after = sessions[client]?.settings, !before.sameFiles(as: after),
           sessions[client]?.attempt.changeStatus != .restoreFailed {
            cancellations[client] = nil
            var fresh = AgentClientOnboardingSession.idle
            fresh.settings = after
            sessions[client] = fresh
            if expandedClient == client { collapse() }
            refreshSettings(excluding: client)
            return
        }
        switch result {
        case .success(var report):
            if let settings = sessions[client]?.settings {
                report.plan?.backsUpSettings = settings.backsUpSettings
            }
            applyCheckReport(client, report, cancelled: cancellation.isCancelled)
        case .failure(let error):
            applyCheckFailure(client, error, cancelled: cancellation.isCancelled)
        }
        finishedOperation(client)
    }

    func cancelCheck(_ client: AgentClient) {
        let session = session(for: client)
        guard session.attempt.phase.isReadonlyInFlight else { return }
        cancellations[client]?.cancel()
        if recoveryLock(session.attempt.changeStatus) != nil {
            abandonOperation(for: client, returningTo: .recoveryRequired)
        } else {
            abandonOperation(for: client, returningTo: session.plan == nil ? .explanation : .readyToConfirm)
        }
    }

    func abandonOperation(for client: AgentClient, returningTo phase: AgentOnboardingPhase = .explanation) {
        cancellations[client]?.cancel()
        var session = session(for: client)
        let wasAuthenticating = session.attempt.phase == .authenticating
        if wasAuthenticating {
            authenticationTasks.removeValue(forKey: client)?.cancel()
            authenticationOperationID = nil
        }
        session.operationID = UUID()
        if session.attempt.phase.isReadonlyInFlight || session.attempt.phase == .authenticating {
            if let locked = recoveryLock(session.attempt.changeStatus),
               session.attempt.phase.isReadonlyInFlight {
                session.attempt.phase = .recoveryRequired
                session.attempt.failure = recoveryFailure(locked)
                session.attempt.message = ""
            } else {
                session.attempt.phase = phase
                session.attempt.failure = nil
                session.attempt.message = ""
            }
        }
        sessions[client] = session
        if wasAuthenticating {
            notifyWriteSettledIfNeeded()
        }
    }

    func notifyWriteSettledIfNeeded() {
        guard !hasInFlightWrite else { return }
        let handler = writeSettledHandler
        writeSettledHandler = nil
        handler?()
    }

    func confirm(_ client: AgentClient) async {
        var session = session(for: client)
        guard let plan = session.plan else { return }
        guard session.attempt.phase == .readyToConfirm || session.attempt.phase == .needsAction else { return }
        guard session.attempt.changeStatus != .restoreFailed else { return }
        if session.attempt.phase.isInFlight { return }

        let operationID = UUID()
        session.operationID = operationID
        session.attempt.phase = .authenticating
        session.attempt.failure = nil
        sessions[client] = session

        if authenticationOperationID != nil {
            session.attempt.phase = .readyToConfirm
            sessions[client] = session
            notifyWriteSettledIfNeeded()
            return
        }
        authenticationOperationID = operationID
        let authenticate = operations.authenticate
        let task = Task { await authenticate() }
        authenticationTasks[client] = task
        let auth = await task.value
        if authenticationOperationID == operationID {
            authenticationOperationID = nil
            authenticationTasks[client] = nil
        }
        guard sessions[client]?.operationID == operationID else {
            notifyWriteSettledIfNeeded()
            return
        }

        switch auth {
        case .cancelled:
            dismissAuthentication(client)
            notifyWriteSettledIfNeeded()
            return
        case .failed:
            session.attempt.phase = .needsAction
            session.attempt.failure = .permissionDenied
            sessions[client] = session
            notifyWriteSettledIfNeeded()
            return
        case .confirmed:
            break
        }

        guard await operations.revalidateWriteSession() else {
            guard sessions[client]?.operationID == operationID else {
                notifyWriteSettledIfNeeded()
                return
            }
            session.attempt.phase = .needsAction
            session.attempt.failure = .permissionDenied
            sessions[client] = session
            notifyWriteSettledIfNeeded()
            return
        }
        guard sessions[client]?.operationID == operationID else {
            notifyWriteSettledIfNeeded()
            return
        }

        session.attempt.phase = .applying
        sessions[client] = session
        do {
            let report = try await operations.apply(client, plan, AgentCheckCancellation())
            guard await captureSettings(client, operationID: operationID) else {
                notifyWriteSettledIfNeeded()
                return
            }
            applyApplyReport(client, report)
        } catch {
            guard await captureSettings(client, operationID: operationID) else {
                notifyWriteSettledIfNeeded()
                return
            }
            applyApplyFailure(client, error)
        }
        finishedOperation(client)
        notifyWriteSettledIfNeeded()
    }

    func cancelAuthentication(_ client: AgentClient) {
        let session = session(for: client)
        guard session.attempt.phase == .authenticating else { return }
        abandonOperation(for: client)
        dismissAuthentication(client)
    }

    private func dismissAuthentication(_ client: AgentClient) {
        sessions[client]?.attempt = .idle
        sessions[client]?.plan = nil
        if expandedClient == client {
            expandedClient = nil
            pinnedGroup = nil
        }
        refreshSettings()
    }

    func adoptRecovery(
        _ client: AgentClient,
        result: AgentLastKnownResult,
        failure: AgentOnboardingFailure,
        change: AgentChangeStatus
    ) {
        var session = session(for: client)
        session.lastKnownResult = result
        session.attempt.phase = .recoveryRequired
        session.attempt.failure = failure
        session.attempt.changeStatus = change
        sessions[client] = session
    }

    private func applyCheckReport(
        _ client: AgentClient,
        _ report: AgentCheckReport,
        cancelled: Bool
    ) {
        var session = session(for: client)
        cancellations[client] = nil
        let lockedChange = recoveryLock(session.attempt.changeStatus)
        if cancelled || report.failure == .cancelled {
            session.attempt.phase = lockedChange != nil
                ? .recoveryRequired
                : (session.plan == nil ? .explanation : .readyToConfirm)
            session.attempt.failure = lockedChange.flatMap(recoveryFailure)
            sessions[client] = session
            return
        }
        // An inconclusive failure keeps an earlier result; a definitive one
        // is the client's real answer and replaces it.
        if report.replacesLastKnownResult || session.lastKnownResult == nil {
            session.lastKnownResult = report.lastKnownResult(checkedAt: clock())
        }
        if let lockedChange {
            session.plan = nil
            session.attempt.phase = .recoveryRequired
            session.attempt.changeStatus = lockedChange
            session.attempt.failure = report.failure ?? recoveryFailure(lockedChange)
            sessions[client] = session
            return
        }
        session.plan = report.plan
        if let failure = report.failure {
            session.attempt.phase = .needsAction
            session.attempt.failure = failure
            sessions[client] = session
            return
        }
        if report.outcome == .verifiedConnected {
            session.attempt.phase = .completed
            session.attempt.changeStatus = .notWritten
        } else if report.plan != nil {
            session.attempt.phase = .readyToConfirm
            session.attempt.changeStatus = .notWritten
        } else {
            session.attempt.phase = .needsAction
            session.attempt.changeStatus = .notWritten
        }
        session.attempt.failure = nil
        sessions[client] = session
    }

    private func applyCheckFailure(_ client: AgentClient, _ error: Error, cancelled: Bool) {
        var session = session(for: client)
        cancellations[client] = nil
        let failure = AgentOnboardingFailure.from(error)
        let lockedChange = recoveryLock(session.attempt.changeStatus)
        if cancelled || failure == .cancelled {
            session.attempt.phase = lockedChange != nil
                ? .recoveryRequired
                : (session.plan == nil ? .explanation : .readyToConfirm)
            session.attempt.failure = lockedChange.flatMap(recoveryFailure)
            sessions[client] = session
            return
        }
        if failure.isDefinitiveCheckResult {
            // Without a report, a definitive failure still means Ask Key
            // found an existing configuration it does not accept.
            session.lastKnownResult = AgentLastKnownResult(
                outcome: .existingConfigUnverified,
                checkedAt: clock(),
                targetSummary: session.lastKnownResult?.targetSummary ?? client.rawValue
            )
        }
        session.attempt.phase = lockedChange != nil ? .recoveryRequired : .needsAction
        session.attempt.failure = failure
        if let lockedChange {
            session.attempt.changeStatus = lockedChange
            session.plan = nil
        }
        sessions[client] = session
    }

    private func recoveryLock(_ change: AgentChangeStatus) -> AgentChangeStatus? {
        switch change {
        case .restoreFailed: return change
        default: return nil
        }
    }

    private func recoveryFailure(_ change: AgentChangeStatus) -> AgentOnboardingFailure {
        switch change {
        default: return .restoreFailed
        }
    }

    private func applyApplyReport(_ client: AgentClient, _ report: AgentApplyReport) {
        var session = session(for: client)
        if let failure = report.failure {
            if client == .codex || client == .cursor || client == .grok || client == .copilot
                || client == .antigravity || client == .opencode,
               report.discovery != nil {
                // A local write may have succeeded before a lost response.
                // Discard the old approval plan: only a fresh read can offer
                // a new configuration action.
                session.plan = nil
            }
            session.attempt.failure = failure
            session.attempt.changeStatus = report.changeStatus
            session.attempt.recoveryFiles = report.recoveryFiles
            switch report.changeStatus {
            case .restoreFailed:
                session.attempt.phase = .recoveryRequired
            case .restored:
                session.attempt.phase = .rolledBack
            case .verifiedAndKept, .writtenUnverified, .uncertain:
                session.attempt.phase = .needsAction
            case .notWritten:
                session.attempt.phase = .needsAction
                if failure == .planChanged {
                    session.plan = nil
                }
            }
            if case .claudeWriteTimedOut = failure {
                // The approved plan predates an indeterminate write. Require
                // a fresh check and discard any earlier connection success.
                session.plan = nil
                session.lastKnownResult = report.changeStatus == .writtenUnverified
                    ? AgentLastKnownResult(outcome: .configuredUnverified, checkedAt: clock(),
                        targetSummary: report.targetSummary)
                    : nil
            } else if report.changeStatus == .verifiedAndKept || report.outcome == .verifiedConnected {
                session.lastKnownResult = AgentLastKnownResult(
                    outcome: report.outcome,
                    checkedAt: clock(),
                    targetSummary: report.targetSummary,
                    discovery: report.discovery
                )
            }
            sessions[client] = session
            return
        }
        session.lastKnownResult = AgentLastKnownResult(
            outcome: report.outcome,
            checkedAt: clock(),
            targetSummary: report.targetSummary,
            discovery: report.discovery
        )
        session.attempt.phase = report.changeStatus == .restored ? .rolledBack : .completed
        session.attempt.changeStatus = report.changeStatus
        session.attempt.failure = nil
        if report.changeStatus == .verifiedAndKept {
            session.plan = nil
        }
        sessions[client] = session
    }

    private func applyApplyFailure(_ client: AgentClient, _ error: Error) {
        let failure = AgentOnboardingFailure.from(error)
        let change: AgentChangeStatus
        switch failure {
        case .restoreFailed: change = .restoreFailed
        case .claudeWriteTimedOut(let outcome): change = AgentChangeStatus(outcome)
        case .planChanged: change = .notWritten
        default: change = .notWritten
        }
        applyApplyReport(
            client,
            AgentApplyReport(
                outcome: session(for: client).lastKnownResult?.outcome ?? .notConfigured,
                changeStatus: change,
                failure: failure,
                targetSummary: session(for: client).lastKnownResult?.targetSummary ?? ""
            )
        )
    }
}

extension AgentOnboardingCoordinator {
    func group(for client: AgentClient) -> AgentAccessStatus? {
        let session = session(for: client)
        if session.attempt.changeStatus == .restoreFailed { return .needsAttention }
        if expandedClient == client, let pinnedGroup { return pinnedGroup }
        if let status = session.checkedStatus ?? session.settings?.status { return status }
        if operations.look != nil && session.attempt.phase == .idle { return nil }
        return AgentAccessPresentation(client: client, session: session).status
    }

    func clients(in group: AgentAccessStatus) -> [AgentClient] {
        AgentClient.allCases.filter { self.group(for: $0) == group }
    }

    func activate(_ client: AgentClient) async {
        if expandedClient == client {
            collapse()
            return
        }
        collapse()
        let status = group(for: client)
        let attempt = session(for: client).attempt
        if status == .connected || attempt.changeStatus == .restoreFailed
            || (status == .needsAttention && attempt.failure != nil) {
            explain(client)
        } else {
            await startCheck(client)
        }
    }

    /// Bind the result to files observed at completion, before the next
    /// activation can mistake a later edit for the checked configuration.
    private func captureSettings(_ client: AgentClient, operationID: UUID) async -> Bool {
        guard sessions[client]?.operationID == operationID else { return false }
        guard let look = operations.look else { return true }
        let settings = await look(client)
        guard sessions[client]?.operationID == operationID else { return false }
        if let old = sessions[client]?.settings, !old.sameFiles(as: settings) {
            sessions[client]?.checkedStatus = nil
            sessions[client]?.lastKnownResult = nil
            if sessions[client]?.attempt.changeStatus != .restoreFailed {
                sessions[client]?.attempt.changeStatus = .notWritten
                sessions[client]?.plan = nil
            }
        }
        sessions[client]?.settings = settings
        sessions[client]?.pendingSettings = nil
        return true
    }

    private func finishedOperation(_ client: AgentClient) {
        var session = session(for: client)
        let attempt = session.attempt
        let connected = session.lastKnownResult.map { AgentOnboardingCopy.isConnected(client, result: $0) } == true
        // A write can time out after the entry reached disk. Only a full
        // check can establish that this setup succeeded.
        let unverifiedWrite = attempt.changeStatus == .writtenUnverified || attempt.changeStatus == .uncertain
        if unverifiedWrite || attempt.changeStatus == .restoreFailed || attempt.failure?.isDefinitiveCheckResult == true
            || (attempt.failure != nil && session.lastKnownResult?.discovery?.isObservedGap == true)
            || (attempt.phase == .completed && !connected)
            || (attempt.changeStatus == .verifiedAndKept && !connected) {
            session.checkedStatus = .needsAttention
        } else if attempt.phase == .completed && connected {
            session.checkedStatus = .connected
        } else if attempt.phase == .readyToConfirm {
            session.checkedStatus = session.plan?.configurationPresent == true ? .needsAttention : nil
        }
        if session.settings?.complete == false { session.checkedStatus = nil }
        if expandedClient == client {
            if let status = session.checkedStatus {
                pinnedGroup = status
            } else if attempt.phase == .readyToConfirm {
                pinnedGroup = .notConnected
            } else if let settings = session.settings {
                pinnedGroup = settings.status
            }
        }
        sessions[client] = session
        refreshSettings(excluding: client)
    }

    private func accept(_ settings: AgentSettingsLook, for client: AgentClient) {
        var session = session(for: client)
        if let old = session.settings, !old.sameFiles(as: settings) {
            session = .idle
        }
        session.pendingSettings = nil
        session.settings = settings
        if sessions[client] != session { sessions[client] = session }
    }

    /// Publish each finished read without waiting for the slowest file. A
    /// later refresh supersedes all outstanding reads, even on re-entry.
    @discardableResult
    func refreshSettings(excluding completed: AgentClient? = nil) -> Task<Void, Never>? {
        guard let look = operations.look else { return nil }
        let id = UUID()
        refreshID = id
        let eligible = AgentClient.allCases.filter { $0 != completed && !session(for: $0).blocksLook }
        return Task {
            await withTaskGroup(of: (AgentClient, AgentSettingsLook).self) { group in
                for client in eligible {
                    group.addTask { (client, await look(client)) }
                }
                for await (client, settings) in group {
                    guard id == refreshID else { group.cancelAll(); return }
                    let session = session(for: client)
                    guard !session.blocksLook else { continue }
                    if expandedClient == client && session.settings != nil {
                        let pending = settings == session.settings ? nil : settings
                        if pending != session.pendingSettings { sessions[client]?.pendingSettings = pending }
                    } else {
                        accept(settings, for: client)
                    }
                }
            }
        }
    }
}

private extension AgentClientOnboardingSession {
    var blocksLook: Bool {
        attempt.phase.isInFlight || attempt.changeStatus == .restoreFailed || attempt.phase == .readyToConfirm
    }
}
