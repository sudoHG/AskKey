import AskKeyDevices
import Foundation

/// A clock that moves only when a test moves it.
public final class ManualDeviceClock: DeviceClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var sleepers: [UUID: (Date, AsyncStream<Void>.Continuation)] = [:]

    public init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        current = start
    }

    public func now() -> Date { lock.withLock { current } }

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
