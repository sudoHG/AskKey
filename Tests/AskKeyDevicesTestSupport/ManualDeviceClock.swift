import AskKeyDevices
import Foundation

/// A clock that moves only when a test moves it.
public final class ManualDeviceClock: DeviceClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var sleepers: [UUID: (Date, AsyncStream<Void>.Continuation)] = [:]
    private var beforeNow: (@Sendable () -> Void)?

    public init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = start
    }

    public func now() -> Date {
        lock.withLock { beforeNow }?()
        return lock.withLock { current }
    }

    /// Runs each time somebody asks for the time, on whatever asks.
    public func onNow(_ body: (@Sendable () -> Void)?) { lock.withLock { beforeNow = body } }

    /// The time that somebody waits for next. It has passed until whoever waited goes on.
    public var nextWake: Date? { lock.withLock { sleepers.values.map(\.0).min() } }

    public func sleep(for interval: TimeInterval) async throws { advance(by: interval) }

    public func sleep(until deadline: Date) async throws {
        let id = UUID()
        let (stream, signal) = AsyncStream<Void>.makeStream()
        lock.withLock {
            if current >= deadline { signal.finish() }
            else { sleepers[id] = (deadline, signal) }
        }
        for await _ in stream {}
        _ = lock.withLock { sleepers.removeValue(forKey: id) }
        try Task.checkCancellation()
    }

    public func advance(by interval: TimeInterval) {
        lock.withLock {
            current = current.addingTimeInterval(interval)
            for (deadline, signal) in sleepers.values where deadline <= current { signal.finish() }
        }
    }
}
