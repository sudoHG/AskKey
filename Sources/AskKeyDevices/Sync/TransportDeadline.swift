/// One engine call's or plain operation's right to have an effect: its permit, until the attempt
/// is stopped by its deadline, a cancel or a dropped event (credential-sync spec → Transport seam →
/// Timeouts). Every sink call, every recorded outcome and every batch handed out runs inside
/// `checked`, so what arrives after the stop is dropped, even while the permit still holds.
package final class SyncTransportAttempt: @unchecked Sendable {
    /// What `SyncTransportDeadline.run` throws for a stopped attempt.
    package struct Stopped: Error {
        /// `timedOut`, `cancelled`, or why an event was dropped.
        package let reason: SyncTransportError
        /// Nil when the call has returned. Otherwise it has not, 10 s after its cancel, and this
        /// ends when it does.
        package let stillRunning: Task<Void, Never>?
    }

    private let permit: SyncAccountPermit
    // Both under the gate lock.
    private var stopped: SyncTransportError?
    private var onStop: (@Sendable (SyncTransportError) -> Void)?

    package init(_ permit: SyncAccountPermit) { self.permit = permit }

    var gate: DeviceUpgradeAccess { permit.send.access }
    var hasEnded: Bool { gate.serialized { stopped != nil } }

    /// Runs `body` under the gate lock while the permit holds and the attempt is not stopped. If it
    /// cannot run, or throws, the attempt stops there, so that no transport state is committed over
    /// a page that was dropped.
    package func checked<T>(_ body: () throws -> T) throws -> T {
        try gate.serialized {
            do {
                return try permit.checked {
                    if let stopped { throw stopped }
                    return try body()
                }
            } catch {
                stop(error as? SyncTransportError ?? .other)
                throw error
            }
        }
    }

    /// Stops the attempt, for `SyncTransport.cancelAll()`.
    package func cancel() { stop(.cancelled) }

    fileprivate func stop(_ reason: SyncTransportError) {
        gate.serialized {
            guard stopped == nil else { return }
            stopped = reason
            onStop?(reason)
        }
    }

    fileprivate func whenStopped(_ handler: @escaping @Sendable (SyncTransportError) -> Void) {
        gate.serialized {
            if let stopped { handler(stopped) } else { onStop = handler }
        }
    }
}

/// The transport's own deadline for each `fetchChanges`, `sendChanges` and plain operation,
/// because CloudKit ignores its resource timeout while a large asset uploads.
package struct SyncTransportDeadline: Sendable {
    /// The limit of every call that is not given a longer one.
    package static let standard: Duration = .seconds(600)
    /// How long a cancelled call may take to return, from the cancel or, if that came later, from
    /// the deadline.
    static let grace: Duration = .seconds(10)

    let clock: any Clock<Duration>

    /// `clock` must not count sleep.
    package init(clock: any Clock<Duration> = SuspendingClock()) { self.clock = clock }

    private enum Event<Value: Sendable, Instant: Sendable>: Sendable {
        case returned(Result<Value, any Error>)
        case stopped(SyncTransportError, at: Instant)
        case graceOver
    }

    /// Runs `call` and returns its result, or throws its error. The attempt is stopped after
    /// `limit`, when the calling task is cancelled, or when an event is dropped. The call is then
    /// cancelled, its result no longer counts, and this throws `SyncTransportAttempt.Stopped` once
    /// the call has returned, or after 10 s if it has not. If the attempt has ended already, or the
    /// caller is already cancelled, the call does not start, and this throws the reason.
    package func run<Value: Sendable>(_ attempt: SyncTransportAttempt, limit: Duration = standard,
                                      _ call: @escaping @Sendable () async throws -> Value) async throws -> Value {
        // For a caller that is already cancelled, `onCancel` runs before the operation.
        try await withTaskCancellationHandler {
            try attempt.checked {}
            return try await start(clock, attempt, limit: limit, call).value
        } onCancel: { attempt.cancel() }
    }

    private func start<Value: Sendable, C: Clock<Duration>>(
        _ clock: C, _ attempt: SyncTransportAttempt, limit: Duration, _ call: @escaping @Sendable () async throws -> Value
    ) -> Task<Value, any Error> {
        let (events, signal) = AsyncStream<Event<Value, C.Instant>>.makeStream()
        let end = clock.now.advanced(by: limit)
        attempt.whenStopped { signal.yield(.stopped($0, at: min(clock.now, end))) }
        let deadline = Self.timer(clock, at: end) { attempt.stop(.timedOut) }
        let work = Task {
            do { signal.yield(.returned(.success(try await call()))) } catch { signal.yield(.returned(.failure(error))) }
        }
        // Its own task: the caller's cancellation would end the iteration at once.
        return Task {
            var stopped: SyncTransportError?
            var grace: Task<Void, Never>?
            defer {
                deadline.cancel()
                grace?.cancel()
            }
            for await event in events {
                switch event {
                case .returned(let result):
                    // The task still holds what the call used, the engine included, until it ends.
                    await work.value
                    if let stopped { throw SyncTransportAttempt.Stopped(reason: stopped, stillRunning: nil) }
                    return try result.get()
                case .stopped(let reason, let instant):
                    stopped = reason
                    work.cancel()
                    grace = Self.timer(clock, at: instant.advanced(by: Self.grace)) { signal.yield(.graceOver) }
                case .graceOver:
                    throw SyncTransportAttempt.Stopped(reason: stopped ?? .timedOut, stillRunning: work)
                }
            }
            throw CancellationError()
        }
    }

    private static func timer<C: Clock<Duration>>(_ clock: C, at instant: C.Instant,
                                                  _ fire: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        Task {
            do { try await clock.sleep(until: instant, tolerance: nil) } catch { return }
            // A cancel after the sleep has returned does not show as its error.
            if !Task.isCancelled { fire() }
        }
    }
}
