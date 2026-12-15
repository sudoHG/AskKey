import Foundation
import AskKeyBroker

final class AgentAccessGate: @unchecked Sendable {
    /// Who holds an exclusive change (credential-sync spec → Receiving → Background gate).
    enum ChangeKind: Sendable {
        /// A local change: an agent operation that starts during it fails with
        /// `agent_access_paused`.
        case management
        /// A remote change applying: an agent operation that starts during it,
        /// while access was on, waits up to `backgroundWait` for it to end, then
        /// fails with `request_rejected`. It never lifts or reports a pause.
        case background
    }

    private enum State { case active, paused, invalid }

    let backgroundWait: TimeInterval
    private let condition = NSCondition()
    private var state: State = .paused
    private var activeOperations = 0
    private var changing = false
    /// Set while the exclusive change is a background one, with the state it found.
    private var backgroundChange = false
    private var backgroundChangeWasPaused = false
    private var policyReadPaused = false
    private var mayRetryPolicyReadAfterChange = false
    private var ownershipRevoked = false

    init(backgroundWait: TimeInterval = 10) {
        self.backgroundWait = backgroundWait
    }

    func beginAgentOperation(validating policy: () throws -> Void = {}) throws {
        condition.lock(); defer { condition.unlock() }
        let deadline = Date().addingTimeInterval(backgroundWait)
        var heldByBackground = false
        while backgroundChange, !backgroundChangeWasPaused, state != .invalid, Date() < deadline {
            heldByBackground = true
            _ = condition.wait(until: deadline)
        }
        guard state != .invalid else { throw invalidStateError }
        // Checked after the wait: an operation held past its deadline never
        // starts, even when the change ended meanwhile.
        if heldByBackground, Date() >= deadline { throw BrokerProviderError.requestRejected }
        // A transient policy-read pause may recover on the next request. An
        // exclusive mutation still owns its pause until endExclusiveChange.
        if !changing && (state == .active || policyReadPaused) { try policy() }
        switch state {
        case .active:
            activeOperations += 1
        case .paused: throw VaultError.agentAccessPaused
        case .invalid: throw invalidStateError
        }
    }

    func endAgentOperation() {
        condition.lock()
        if activeOperations > 0 { activeOperations -= 1 }
        condition.broadcast()
        condition.unlock()
    }

    /// Keeps the gate condition locked across the final expiry check and spawn.
    /// An exclusive mutation either marks the gate paused first or waits until
    /// the target exists; there is no check-then-spawn gap.
    func beginSpawnAuthorization(validating policy: () throws -> Void = {}, waitForExclusiveChange: TimeInterval = 0) throws {
        condition.lock()
        let deadline = Date().addingTimeInterval(waitForExclusiveChange)
        while changing, waitForExclusiveChange > 0 {
            if !condition.wait(until: deadline) { break }
        }
        guard !changing, state == .active else {
            condition.unlock()
            throw BrokerProviderError.requestRejected
        }
        do { try policy() }
        catch { condition.unlock(); throw error }
    }

    /// Only while the authorization caller holds the condition. This transition
    /// must not wait for active leases, including the lease doing this check.
    func setPausedDuringAuthorization(_ paused: Bool, retryPolicyRead: Bool = false) {
        state = paused || ownershipRevoked ? .paused : .active
        policyReadPaused = paused && retryPolicyRead && !ownershipRevoked
    }

    func setOwnershipRevoked(_ revoked: Bool) {
        condition.lock(); defer { condition.unlock() }
        setOwnershipRevokedDuringAuthorization(revoked)
    }

    /// Used only while the caller already owns the authorization condition.
    func setOwnershipRevokedDuringAuthorization(_ revoked: Bool) {
        ownershipRevoked = revoked
        if revoked { state = .paused; policyReadPaused = false }
    }

    func endSpawnAuthorization() {
        condition.unlock()
    }

    /// Agent writes share the spawn exclusion boundary without gaining the
    /// ability to operate while access was already paused.
    func beginExclusiveAgentChange() throws -> Bool {
        condition.lock()
        let deadline = Date().addingTimeInterval(backgroundWait)
        var heldByBackground = false
        while changing {
            guard backgroundChange else { condition.wait(); continue }
            heldByBackground = true
            guard Date() < deadline else { break }
            _ = condition.wait(until: deadline)
        }
        // Checked after the wait: a write held past its deadline never starts
        // its commit, even when the change ended meanwhile.
        if heldByBackground, Date() >= deadline {
            condition.unlock()
            throw BrokerProviderError.requestRejected
        }
        guard state == .active else {
            let error: Error = state == .paused ? VaultError.agentAccessPaused : invalidStateError
            condition.unlock()
            throw error
        }
        changing = true
        mayRetryPolicyReadAfterChange = true
        state = .paused
        while activeOperations > 0 { condition.wait() }
        condition.unlock()
        return false
    }

    func beginExclusiveChange(_ kind: ChangeKind = .management, reopening: Bool = false) throws -> Bool {
        condition.lock()
        while changing { condition.wait() }
        guard state != .invalid else {
            condition.unlock()
            throw invalidStateError
        }
        changing = true
        mayRetryPolicyReadAfterChange = reopening || state == .active || policyReadPaused
        let wasPaused = state == .paused
        backgroundChange = kind == .background
        backgroundChangeWasPaused = wasPaused
        state = .paused
        while activeOperations > 0 { condition.wait() }
        condition.unlock()
        return wasPaused
    }

    func endExclusiveChange(paused: Bool, retryPolicyRead: Bool = false) {
        condition.lock()
        state = paused || ownershipRevoked ? .paused : .active
        policyReadPaused = paused && retryPolicyRead && mayRetryPolicyReadAfterChange && !ownershipRevoked
        changing = false
        backgroundChange = false
        condition.broadcast()
        condition.unlock()
    }

    func invalidate() {
        condition.lock()
        state = .invalid
        condition.broadcast()
        condition.unlock()
    }

    func isPaused() throws -> Bool {
        condition.lock(); defer { condition.unlock() }
        switch state {
        case .active: return false
        case .paused: return !backgroundChange || backgroundChangeWasPaused || ownershipRevoked
        case .invalid: throw invalidStateError
        }
    }

    private var invalidStateError: VaultError {
        .databaseError("Agent access pause state is invalid.")
    }
}
