import AskKeyDevices
import Foundation

/// The one wait of a library's transport (credential-sync spec → Sending → Schedule): CloudKit's retry-after, or a short
/// one after the network was not there. Whatever call meets it, it holds back every other: a fetch, an append, a read by
/// name and a send. None of them tries before its end, and each says the reason instead.
final class SyncTransportWait: @unchecked Sendable {
    /// After `networkUnavailable`, and where CloudKit asks for a wait without saying how long.
    static let standard: TimeInterval = 30

    private let lock = NSLock()
    private var hold: (end: Date, reason: SyncTransportError)?

    /// When the last wait ends, also once it is over.
    var end: Date? { lock.withLock { hold?.end } }

    /// Why nothing may start at `now`; nil when something may.
    func reason(at now: Date) -> SyncTransportError? { lock.withLock { hold.flatMap { $0.end > now ? $0.reason : nil } } }

    func check(at now: Date) throws {
        if let reason = reason(at: now) { throw reason }
    }

    /// A call ended with `error`. A shorter wait never ends a longer one.
    func note(_ error: any Error, at now: Date) {
        let length: TimeInterval
        switch error as? SyncTransportError {
        // Without a wait at all, the same batch would go again and again.
        case .rateLimited(let asked)?: length = asked.flatMap { $0.isFinite ? max($0, 1) : nil } ?? Self.standard
        case .networkUnavailable?: length = Self.standard
        default: return
        }
        lock.withLock {
            if hold.map({ $0.end < now + length }) ?? true { hold = (now + length, error as? SyncTransportError ?? .other) }
        }
    }
}

/// A fetch that never started: another call met the wait while this one waited for its turn.
struct SyncHeldBack: Error {
    let reason: SyncTransportError
}

extension SyncCoordinator {
    /// A wait holds back every call of the transport now.
    var isWaiting: Bool { isWaiting(at: clock.now()) }
    nonisolated func isWaiting(at now: Date) -> Bool { wait.reason(at: now) != nil }

    /// Runs one call of the transport outside a fetch and a send, unless a wait is on, and notes what its error says for
    /// the others.
    func call<T>(_ body: () async throws -> T) async throws -> T {
        try wait.check(at: clock.now())
        do { return try await body() } catch {
            note(error)
            throw error
        }
    }
}
