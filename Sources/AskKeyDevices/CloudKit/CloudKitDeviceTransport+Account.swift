import CloudKit
import Foundation
import os

/// The iCloud account as the device services see it. In every state but
/// `available` the caller shows every paired device as unreachable and keeps
/// the list (ADR 0013 → Removal and account changes).
public enum CloudKitAccountState: Hashable, Sendable {
    /// Signed in to the account whose user record name the caller stored, or
    /// signed in with no stored account yet.
    case available(userRecordName: String)
    /// Signed in to another account than the stored one, including a change
    /// while the App was not running. The caller's change token and inbox
    /// belong to the old account; a device with an identity prepares its
    /// inbox again in the new one.
    case accountChanged(userRecordName: String)
    case noAccount
    case restricted
    /// iCloud cannot answer now, or the account needs the person's attention.
    case temporarilyUnavailable
}

extension CloudKitDeviceTransport {
    /// `CKContainer`'s account calls take no operation timeout. A probe that has not answered by
    /// then reads as temporarily unavailable, so the caller's backoff checks again; a late answer
    /// is dropped, and the caller's newer check ticket ignores its authentication failure.
    public static let accountProbeDeadline: TimeInterval = 30

    /// The account state, compared with `storedUserRecordName`: the account
    /// the caller's stored change token belongs to, or nil when it has none.
    /// Call it at launch and whenever `accountChanges` yields. When it finds
    /// another account signed in than an earlier call found, the next
    /// `prepareInbox()` prepares the inbox again, in the new account.
    public func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void = {}) async -> CloudKitAccountState {
        guard !isRetired else { return .temporarilyUnavailable }
        accountQuery &+= 1
        let query = accountQuery
        let state = await boundedAccountState(storedUserRecordName: storedUserRecordName, onAuthenticationFailure: onAuthenticationFailure)
        guard !isRetired else { return .temporarilyUnavailable }
        guard query == accountQuery else { return .temporarilyUnavailable }
        switch state {
        case .available(let userRecordName), .accountChanged(let userRecordName):
            accountIsSignedIn(userRecordName)
        case .noAccount, .restricted, .temporarilyUnavailable:
            break
        }
        return state
    }

    /// Whichever comes first: the probe's answer or the deadline on the injected clock. Neither
    /// waits for the other, because CloudKit's account calls need not stop when cancelled.
    private nonisolated func boundedAccountState(storedUserRecordName: String?,
                                                 onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState {
        let deadline = clock.now().addingTimeInterval(Self.accountProbeDeadline)
        let clock = self.clock
        return await withCheckedContinuation { (continuation: CheckedContinuation<CloudKitAccountState, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (CloudKitAccountState) -> Void = { state in
                if answered.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: state) }
            }
            let timer = Task {
                do { try await clock.sleep(until: deadline) } catch { return }
                answer(.temporarilyUnavailable)
            }
            Task {
                let state = await self.currentAccountState(storedUserRecordName: storedUserRecordName,
                                                           onAuthenticationFailure: onAuthenticationFailure)
                timer.cancel()
                answer(state)
            }
        }
    }

    private nonisolated func currentAccountState(storedUserRecordName: String?, onAuthenticationFailure: @Sendable () -> Void) async -> CloudKitAccountState {
        let status: CKAccountStatus
        do {
            status = try await service.accountStatus()
        } catch {
            return Self.unavailableState(for: error, onAuthenticationFailure: onAuthenticationFailure)
        }
        switch status {
        case .available:
            let current: String
            do {
                current = try await service.userRecordName()
            } catch {
                return Self.unavailableState(for: error, onAuthenticationFailure: onAuthenticationFailure)
            }
            if let storedUserRecordName, storedUserRecordName != current {
                return .accountChanged(userRecordName: current)
            }
            return .available(userRecordName: current)
        case .noAccount:
            return .noAccount
        case .restricted:
            return .restricted
        case .couldNotDetermine, .temporarilyUnavailable:
            return .temporarilyUnavailable
        @unknown default:
            return .temporarilyUnavailable
        }
    }

    /// Yields whenever the system reports that the iCloud account changed
    /// (`CKAccountChanged`); the caller then asks for `accountState` again.
    public nonisolated static func accountChanges(notificationCenter: NotificationCenter = .default,
                                                  invalidate: @escaping @Sendable () -> Void = {}) -> AsyncStream<Void> {
        AsyncStream { continuation in
            let observer = notificationCenter.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { _ in
                invalidate()
                continuation.yield()
            }
            continuation.onTermination = { _ in notificationCenter.removeObserver(observer) }
        }
    }

    private static func unavailableState(for error: Error, onAuthenticationFailure: @Sendable () -> Void) -> CloudKitAccountState {
        if CloudKitErrorMapping.isAuthenticationFailure(error) { onAuthenticationFailure() }
        return CloudKitErrorMapping.cloudKitError(error)?.code == .notAuthenticated ? .noAccount : .temporarilyUnavailable
    }
}
