import Foundation

/// The awake time that a sync transport's deadlines count. It moves only when a test moves it.
public final class ManualAwakeClock: Clock, @unchecked Sendable {
    public struct Instant: InstantProtocol {
        let offset: Duration
        public func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        public func duration(to other: Instant) -> Duration { other.offset - offset }
        public static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Int: (deadline: Instant, wake: AsyncStream<Void>.Continuation)] = [:]
    private var lastSleeper = 0

    public init() {}

    public var now: Instant { lock.withLock { current } }
    public var minimumResolution: Duration { .zero }
    /// How many sleeps have neither ended nor been cancelled.
    public var sleeperCount: Int { lock.withLock { sleepers.count } }

    public func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let (stream, wake) = AsyncStream<Void>.makeStream()
        let id = lock.withLock {
            lastSleeper += 1
            if deadline <= current { wake.finish() } else { sleepers[lastSleeper] = (deadline, wake) }
            return lastSleeper
        }
        for await _ in stream {}
        lock.withLock { _ = sleepers.removeValue(forKey: id) }
        try Task.checkCancellation()
    }

    public func advance(by duration: Duration) {
        lock.withLock {
            current = current.advanced(by: duration)
            for sleeper in sleepers.values where sleeper.deadline <= current { sleeper.wake.finish() }
            sleepers = sleepers.filter { $0.value.deadline > current }
        }
    }
}
