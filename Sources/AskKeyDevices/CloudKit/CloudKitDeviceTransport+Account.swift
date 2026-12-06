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
    /// `CKContainer`'s account calls take no operation timeout. A caller whose probe has not answered by
    /// then reads the account as temporarily unavailable, so its backoff checks again. At most one probe
    /// is out per transport: later callers join it, each with its own deadline, and a status that comes
    /// back after every caller gave up does not start the user record call.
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
        let state = Self.state(of: await joinAccountProbe(until: clock.now().addingTimeInterval(Self.accountProbeDeadline)),
                               storedUserRecordName: storedUserRecordName, onAuthenticationFailure: onAuthenticationFailure)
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

    /// Whichever comes first: the outstanding probe's answer or this caller's deadline on the injected
    /// clock. Neither waits for the other, because CloudKit's account calls need not stop when cancelled.
    private func joinAccountProbe(until deadline: Date) async -> AccountCheckAnswer {
        accountProbeDeadline = max(accountProbeDeadline ?? deadline, deadline)
        let probe = accountProbe ?? startAccountProbe()
        let clock = self.clock
        return await withCheckedContinuation { (continuation: CheckedContinuation<AccountCheckAnswer, Never>) in
            let answered = OSAllocatedUnfairLock(initialState: false)
            let answer: @Sendable (AccountCheckAnswer) -> Void = { result in
                if answered.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: result) }
            }
            let timer = Task {
                do { try await clock.sleep(until: deadline) } catch { return }
                answer(.expired)
            }
            Task {
                let result = await probe.value
                timer.cancel()
                answer(result)
            }
        }
    }

    private func startAccountProbe() -> Task<AccountCheckAnswer, Never> {
        let service = self.service
        let probe = Task {
            let answer = await Self.probeAccount(service: service) { await self.accountProbeIsWanted() }
            accountProbeFinished()
            return answer
        }
        accountProbe = probe
        return probe
    }

    private func accountProbeIsWanted() -> Bool {
        accountProbeDeadline.map { clock.now() < $0 } ?? false
    }

    private func accountProbeFinished() {
        accountProbe = nil
        accountProbeDeadline = nil
    }

    private static func probeAccount(service: any CloudKitInboxService,
                                     isWanted: @Sendable () async -> Bool) async -> AccountCheckAnswer {
        let status: CKAccountStatus
        do {
            status = try await service.accountStatus()
        } catch {
            return .failure(error)
        }
        guard status == .available else { return .status(status) }
        guard await isWanted() else { return .expired }
        do {
            return .signedIn(try await service.userRecordName())
        } catch {
            return .failure(error)
        }
    }

    private static func state(of answer: AccountCheckAnswer, storedUserRecordName: String?,
                              onAuthenticationFailure: @Sendable () -> Void) -> CloudKitAccountState {
        switch answer {
        case .signedIn(let current):
            if let storedUserRecordName, storedUserRecordName != current {
                return .accountChanged(userRecordName: current)
            }
            return .available(userRecordName: current)
        case .status(.noAccount):
            return .noAccount
        case .status(.restricted):
            return .restricted
        case .status, .expired:
            return .temporarilyUnavailable
        case .failed(let failure):
            if failure.isAuthenticationFailure { onAuthenticationFailure() }
            return failure.isNotAuthenticated ? .noAccount : .temporarilyUnavailable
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
}

/// What one shared account probe found, before each caller compares it with its own stored account.
enum AccountCheckAnswer: Sendable {
    case signedIn(String)
    /// Any status but available.
    case status(CKAccountStatus)
    case failed(AccountCheckFailure)
    /// No caller still waited, or this caller's deadline passed first.
    case expired

    static func failure(_ error: Error) -> AccountCheckAnswer {
        .failed(AccountCheckFailure(isAuthenticationFailure: CloudKitErrorMapping.isAuthenticationFailure(error),
                                    isNotAuthenticated: CloudKitErrorMapping.cloudKitError(error)?.code == .notAuthenticated))
    }
}

struct AccountCheckFailure: Sendable {
    let isAuthenticationFailure: Bool
    let isNotAuthenticated: Bool
}
