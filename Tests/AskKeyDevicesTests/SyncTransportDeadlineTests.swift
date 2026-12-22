@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// The transport's own deadline (credential-sync spec → Transport seam → Timeouts), on a clock
/// that moves only when a test moves it.
final class SyncTransportDeadlineTests: XCTestCase {
    /// An engine call that ends when told to, or at a cancel if it honors one.
    private final class EngineCall: Sendable {
        let started = AsyncStream<Void>.makeStream()
        let cancelled = AsyncStream<Void>.makeStream()
        let ending = AsyncStream<Result<String, any Error>>.makeStream()
        let honorsCancel: Bool

        init(honorsCancel: Bool) { self.honorsCancel = honorsCancel }

        func run() async throws -> String {
            started.continuation.finish()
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

    private let clock = ManualAwakeClock()
    private let access = DeviceUpgradeAccess(enabled: true)

    private func attempt() throws -> SyncTransportAttempt {
        SyncTransportAttempt(SyncAccountPermit(try access.permit(), userRecordName: "synthetic-account"))
    }

    private func start(_ call: EngineCall, _ attempt: SyncTransportAttempt? = nil,
                       limit: Duration = SyncTransportDeadline.standard) async throws -> Task<String, any Error> {
        let attempt = try attempt ?? self.attempt()
        let task = Task { [clock] in try await SyncTransportDeadline(clock: clock).run(attempt, limit: limit) { try await call.run() } }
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

    /// Requires the attempt to have been stopped, and says whether its call had returned.
    @discardableResult
    private func assertStopped(_ task: Task<String, any Error>, _ reason: SyncTransportError, returned: Bool,
                               file: StaticString = #filePath, line: UInt = #line) async -> Task<Void, Never>? {
        do {
            XCTFail("returned \(try await task.value)", file: file, line: line)
        } catch let stop as SyncTransportAttempt.Stopped {
            XCTAssertEqual(stop.reason, reason, file: file, line: line)
            XCTAssertEqual(stop.stillRunning == nil, returned, file: file, line: line)
            return stop.stillRunning
        } catch {
            XCTFail("threw \(error)", file: file, line: line)
        }
        return nil
    }

    private func assertEnded(_ attempt: SyncTransportAttempt, _ reason: SyncTransportError, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try attempt.checked { XCTFail("ran", file: file, line: line) }, file: file, line: line) {
            XCTAssertEqual($0 as? SyncTransportError, reason, file: file, line: line)
        }
    }

    func testACallThatFinishesInTimeKeepsItsResult() async throws {
        let success = EngineCall(honorsCancel: true)
        let first = try await start(success)
        clock.advance(by: .seconds(599))
        success.end(.success("fetched"))
        let value = try await first.value
        XCTAssertEqual(value, "fetched")
        let failure = EngineCall(honorsCancel: true)
        let second = try await start(failure)
        failure.end(.failure(SyncTransportError.quotaExceeded))
        do {
            _ = try await second.value
            XCTFail("expected its own error")
        } catch { XCTAssertEqual(error as? SyncTransportError, .quotaExceeded) }
    }

    func testACallIsCancelledAtItsLimit() async throws {
        let call = EngineCall(honorsCancel: true)
        let task = try await start(call)
        clock.advance(by: .seconds(600))
        await assertStopped(task, .timedOut, returned: true)
        let longer = EngineCall(honorsCancel: true)
        let slow = try await start(longer, limit: .seconds(1200))
        clock.advance(by: .seconds(1199))
        longer.end(.success("fetched"))
        let value = try await slow.value
        XCTAssertEqual(value, "fetched")
    }

    func testTheAttemptEndsAtTheLimitEvenIfTheCallThenSucceeds() async throws {
        let call = EngineCall(honorsCancel: false), attempt = try attempt()
        let task = try await start(call, attempt)
        XCTAssertTrue(try attempt.checked { true })
        clock.advance(by: .seconds(600))
        await reached(call.cancelled)
        assertEnded(attempt, .timedOut)
        clock.advance(by: .seconds(9))
        call.end(.success("late"))
        await assertStopped(task, .timedOut, returned: true)
        XCTAssertNoThrow(try access.permit(), "the gate itself is still open")
    }

    func testACallThatIgnoresTheCancelIsGivenUpAndItsReturnIsReported() async throws {
        let call = EngineCall(honorsCancel: false), attempt = try attempt()
        let task = try await start(call, attempt)
        clock.advance(by: .seconds(600))
        await reached(call.cancelled)
        clock.advance(by: .seconds(10))
        let stillRunning = await assertStopped(task, .timedOut, returned: false)
        call.end(.success("later"))
        await stillRunning?.value
        assertEnded(attempt, .timedOut)
    }

    /// However late the deadline is noticed.
    func testTheGraceCountsFromTheDeadline() async throws {
        let call = EngineCall(honorsCancel: false)
        let task = try await start(call)
        clock.advance(by: .seconds(610))
        await assertStopped(task, .timedOut, returned: false)
        call.end(.success("later"))
    }

    func testACancelIsNotATimeout() async throws {
        let first = EngineCall(honorsCancel: true)
        let byCaller = try await start(first)
        byCaller.cancel()
        await assertStopped(byCaller, .cancelled, returned: true)
        // One that ignores the cancel is given up after the same 10 s, and passing its limit
        // meanwhile changes nothing.
        let second = EngineCall(honorsCancel: false), attempt = try attempt()
        let byTransport = try await start(second, attempt)
        clock.advance(by: .seconds(595))
        attempt.cancel()
        await reached(second.cancelled)
        clock.advance(by: .seconds(10))
        await assertStopped(byTransport, .cancelled, returned: false)
        assertEnded(attempt, .cancelled)
        second.end(.success("later"))
    }

    func testAnAttemptEndsWithItsPermit() throws {
        let attempt = try attempt()
        access.setAvailable(false)
        access.setAvailable(true)
        assertEnded(attempt, .stalePermit)
    }

    func testNothingStartsForAnEndedAttemptOrACancelledCaller() async throws {
        for byCaller in [false, true] {
            let attempt = try attempt()
            let task = Task { [clock] in
                if byCaller { withUnsafeCurrentTask { $0?.cancel() } } else { attempt.cancel() }
                try await SyncTransportDeadline(clock: clock).run(attempt) { XCTFail("started") }
            }
            do {
                try await task.value
                XCTFail("expected a cancel")
            } catch { XCTAssertEqual(error as? SyncTransportError, .cancelled) }
        }
    }

    /// Its sleeps end when they are cancelled, but not with an error, as if they had just run out.
    private struct LateClock: Clock {
        let base = ManualAwakeClock()
        let slept = AsyncStream<Void>.makeStream()
        var now: ManualAwakeClock.Instant { base.now }
        var minimumResolution: Duration { .zero }
        func sleep(until deadline: ManualAwakeClock.Instant, tolerance: Duration?) async throws {
            try? await base.sleep(until: deadline, tolerance: tolerance)
            slept.continuation.finish()
        }
    }

    func testATimerCancelledAsItRunsOutDoesNotFire() async throws {
        let clock = LateClock(), attempt = try attempt()
        try await SyncTransportDeadline(clock: clock).run(attempt) {}
        await reached(clock.slept)
        for _ in 0..<1000 { await Task.yield() }
        XCTAssertNoThrow(try attempt.checked {}, "the call had returned in time")
    }

    func testTheManualClockForgetsACancelledSleep() async throws {
        let sleep = Task { [clock] in try await clock.sleep(for: .seconds(1)) }
        while clock.sleeperCount == 0 { await Task.yield() }
        sleep.cancel()
        _ = await sleep.result
        XCTAssertEqual(clock.sleeperCount, 0)
    }

    func testTheDefaultClockStopsWhileTheMacSleeps() {
        XCTAssertTrue(SyncTransportDeadline().clock is SuspendingClock)
    }
}
