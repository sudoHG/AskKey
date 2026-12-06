import Foundation
import os

/// What handling a background push, or an inbox pass, found, for the system's fetch completion handler.
public enum BackgroundPushOutcome: Hashable, Sendable {
    /// A message was received, or the wake saved an upgrade step, and nothing was left unfinished.
    case newData
    /// The inbox was fetched and nothing new came or went; also a push not for this device's identity,
    /// or with no identity to fetch for.
    case noData
    /// The inbox could not be fetched, the identity could not be restored yet, or work was still out at
    /// the deadline; the next wake retries.
    case failed
}

/// Completes one background push exactly once. A timer armed when the push arrives, on its own queue,
/// completes it with `.failed` at the deadline even while the main actor is still busy, for example in
/// a slow synchronous keychain call; the handling's own outcome completes it if it comes first.
public final class BackgroundPushCompletion: Sendable {
    private let handler: OSAllocatedUnfairLock<(@Sendable (BackgroundPushOutcome) -> Void)?>

    public init(budget: TimeInterval, queue: DispatchQueue = .global(qos: .userInitiated),
                handler: @escaping @Sendable (BackgroundPushOutcome) -> Void) {
        let slot = OSAllocatedUnfairLock<(@Sendable (BackgroundPushOutcome) -> Void)?>(initialState: handler)
        self.handler = slot
        queue.asyncAfter(deadline: .now() + budget) { Self.claim(slot)?(.failed) }
    }

    /// Completes the push with `outcome`, unless the deadline already completed it.
    public func finish(_ outcome: BackgroundPushOutcome) {
        Self.claim(handler)?(outcome)
    }

    /// The handler, taken out so that only its first claimant calls it.
    private static func claim(_ slot: OSAllocatedUnfairLock<(@Sendable (BackgroundPushOutcome) -> Void)?>)
        -> (@Sendable (BackgroundPushOutcome) -> Void)? {
        slot.withLock { handler in defer { handler = nil }; return handler }
    }
}
