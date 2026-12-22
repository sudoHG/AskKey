@testable import AskKeyDevices
import os
import XCTest

/// The transport's own deadline (credential-sync spec → Transport seam → Timeouts), on a clock
/// that moves only when a test moves it.
final class SyncTransportDeadlineTests: XCTestCase {
    private final class ManualClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }

        private let lock = NSLock()
        private var current = Instant(offset: .zero)
        private var sleepers: [(deadline: Instant, wake: AsyncStream<Void>.Continuation)] = []

        var now: Instant { lock.withLock { current } }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            let (stream, wake) = AsyncStream<Void>.makeStream()
            lock.withLock {
                if deadline <= current { wake.finish() } else { sleepers.append((deadline, wake)) }
            }
            for await _ in stream {}
            try Task.checkCancellation()
        }

        func advance(by duration: Duration) {
            lock.withLock {
                current = current.advanced(by: duration)
                for sleeper in sleepers where sleeper.deadline <= current { sleeper.wake.finish() }
            }
        }
    }

    /// An engine call that ends when told to, or at a cancel if it honors one.
    private final class EngineCall: Sendable {
        let started = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream()
        let ending = AsyncStream<Result<String, any Error>>.makeStream()
        let finished = AsyncStream<Void>.makeStream()
        let honorsCancel: Bool

        init(honorsCancel: Bool) { self.honorsCancel = honorsCancel }

        func run() async throws -> String {
            started.continuation.finish()
            defer { finished.continuation.finish() }
            // Its own task, so that the iteration outlives the cancel, as CloudKit's callback does.
            let result = Task { () -> Result<String, any Error> in
                for await result in ending.stream { return result }
                return .failure(CancellationError())
            }
            return try await withTaskCancellationHandler { try await result.value.get() } onCancel: {
                cancelled.continuation.finish()
                if honorsCancel { end(.failure(CocoaError(.userCancelled))) }
            }
        }

        func end(_ result: Result<String, any Error>) { ending.continuation.yield(result) }
    }

    private let clock = ManualClock()
    private let abandoned = OSAllocatedUnfairLock(initialState: 0)

    private func start(_ call: EngineCall) async -> Task<String, any Error> {
        let task = Task { [clock, abandoned] in
            try await SyncTransportDeadline(clock: clock).run({ try await call.run() }, abandon: { abandoned.withLock { $0 += 1 } })
        }
        await reached(call.started)
        // A broken deadline must fail its test, not hang it.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(30))
            XCTFail("the call is still running")
            call.cancelled.continuation.finish()
            call.end(.failure(CancellationError()))
        }
        addTeardownBlock { watchdog.cancel() }
        return task
    }

    private func reached(_ signal: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)) async {
        for await _ in signal.stream {}
    }

    private func error(of task: Task<String, any Error>) async -> SyncTransportError? {
        do {
            let value = try await task.value
            XCTFail("returned \(value)")
            return nil
        } catch { return error as? SyncTransportError }
    }

    private func assertAbandoned(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(abandoned.withLock { $0 }, count, file: file, line: line)
    }

    func testACallThatFinishesInTimeKeepsItsResult() async throws {
        let success = EngineCall(honorsCancel: true)
        let first = await start(success)
        clock.advance(by: .seconds(599))
        success.end(.success("fetched"))
        let value = try await first.value
        XCTAssertEqual(value, "fetched")
        let failure = EngineCall(honorsCancel: true)
        let second = await start(failure)
        failure.end(.failure(SyncTransportError.quotaExceeded))
        let thrown = await error(of: second)
        XCTAssertEqual(thrown, .quotaExceeded)
        assertAbandoned(0)
    }

    func testACallIsCancelledAtTheDeadlineAndReportedAsTimedOut() async {
        let call = EngineCall(honorsCancel: true)
        let task = await start(call)
        clock.advance(by: .seconds(600))
        let thrown = await error(of: task)
        XCTAssertEqual(thrown, .timedOut)
        assertAbandoned(0)
    }

    func testACallThatReturnsWithinTheGraceStillTimedOut() async {
        let call = EngineCall(honorsCancel: false)
        let task = await start(call)
        clock.advance(by: .seconds(600))
        await reached(call.cancelled)
        clock.advance(by: .seconds(9))
        call.end(.success("late"))
        let thrown = await error(of: task)
        XCTAssertEqual(thrown, .timedOut)
        assertAbandoned(0)
    }

    func testACallThatIgnoresTheCancelIsAbandonedAndItsResultDropped() async {
        let call = EngineCall(honorsCancel: false)
        let task = await start(call)
        clock.advance(by: .seconds(600))
        await reached(call.cancelled)
        clock.advance(by: .seconds(10))
        let thrown = await error(of: task)
        XCTAssertEqual(thrown, .timedOut)
        assertAbandoned(1)
        call.end(.success("later"))
        await reached(call.finished)
        let again = await error(of: task)
        XCTAssertEqual(again, .timedOut)
        assertAbandoned(1)
    }

    func testTheCallersOwnCancellationIsNotATimeout() async {
        let prompt = EngineCall(honorsCancel: true)
        let first = await start(prompt)
        first.cancel()
        let thrown = await error(of: first)
        XCTAssertEqual(thrown, .cancelled)
        assertAbandoned(0)
        // One that never returns is still given up after the grace, and the deadline passing
        // meanwhile changes nothing.
        let stuck = EngineCall(honorsCancel: false)
        let second = await start(stuck)
        clock.advance(by: .seconds(595))
        second.cancel()
        await reached(stuck.cancelled)
        clock.advance(by: .seconds(10))
        let given = await error(of: second)
        XCTAssertEqual(given, .cancelled)
        assertAbandoned(1)
    }

    func testTheDefaultClockStopsWhileTheMacSleeps() {
        XCTAssertTrue(SyncTransportDeadline().clock is SuspendingClock)
    }
}
