/// The transport's own deadline for one `fetchChanges`, `sendChanges` or plain operation, because
/// CloudKit ignores its resource timeout while a large asset uploads (credential-sync spec →
/// Transport seam → Timeouts).
struct SyncTransportDeadline: Sendable {
    static let limit: Duration = .seconds(600)
    /// How long a cancelled call may take to return.
    static let grace: Duration = .seconds(10)

    let clock: any Clock<Duration>

    /// `clock` must not count sleep.
    init(clock: any Clock<Duration> = SuspendingClock()) {
        self.clock = clock
    }

    private enum Event<Value: Sendable>: Sendable {
        case returned(Result<Value, any Error>)
        case stop(SyncTransportError)
        case graceOver
    }

    /// Runs `call` and returns its result, or throws its error. After `limit` it cancels the call
    /// and throws `timedOut`, whatever the call then returns; if the calling task is cancelled it
    /// cancels the call and throws `cancelled`, unless the call still succeeds. A cancelled call
    /// that has not returned after `grace` is left behind and its result dropped: `abandon` runs
    /// before this throws, and the caller must discard the engine there.
    func run<Value: Sendable>(_ call: @escaping @Sendable () async throws -> Value,
                              abandon: @escaping @Sendable () -> Void) async throws -> Value {
        let (events, signal) = AsyncStream<Event<Value>>.makeStream()
        let limit = Self.timer(clock, after: Self.limit) { signal.yield(.stop(.timedOut)) }
        let work = Task {
            do { signal.yield(.returned(.success(try await call()))) } catch { signal.yield(.returned(.failure(error))) }
        }
        // Its own task: the caller's cancellation would end the iteration at once.
        let ending = Task {
            var stopped: SyncTransportError?
            var grace: Task<Void, Never>?
            defer {
                limit.cancel()
                grace?.cancel()
            }
            for await event in events {
                switch event {
                case .returned(.success(let value)) where stopped != .timedOut:
                    return value
                case .returned(.success):
                    throw SyncTransportError.timedOut
                case .returned(.failure(let error)):
                    throw stopped ?? error
                case .stop(let reason) where stopped == nil:
                    stopped = reason
                    grace = Self.timer(clock, after: Self.grace) { signal.yield(.graceOver) }
                    work.cancel()
                case .stop:
                    continue
                case .graceOver:
                    abandon()
                    throw stopped ?? .timedOut
                }
            }
            throw SyncTransportError.cancelled
        }
        return try await withTaskCancellationHandler { try await ending.value } onCancel: { signal.yield(.stop(.cancelled)) }
    }

    /// Starts counting now, not when its task first runs.
    private static func timer<C: Clock<Duration>>(_ clock: C, after interval: Duration,
                                                  _ fire: @escaping @Sendable () -> Void) -> Task<Void, Never> {
        let deadline = clock.now.advanced(by: interval)
        return Task {
            do { try await clock.sleep(until: deadline, tolerance: nil) } catch { return }
            fire()
        }
    }
}
