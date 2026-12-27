@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

/// When an engine may commit, and when another may be built (credential-sync spec → Transport seam →
/// Retiring an engine).
final class SyncTransportEngineSlotTests: XCTestCase {
    private final class Engine: Sendable {
        let delivery: SyncEngineDelivery
        init(_ delivery: SyncEngineDelivery) { self.delivery = delivery }
    }

    private static let library = SyncID(rawValue: Data(repeating: 7, count: 16))!
    private let access = DeviceUpgradeAccess(enabled: true)
    private let clock = ManualAwakeClock()
    private lazy var slot = SyncEngineSlot<Engine>(deadline: SyncTransportDeadline(clock: clock))
    private weak var engine: Engine?
    private var delivery: SyncEngineDelivery?
    private var built = 0

    override func setUp() {
        // A call that never returns must fail the run, not hang it.
        let watchdog = Task {
            try await Task.sleep(for: .seconds(60))
            fatalError("a call is still running")
        }
        addTeardownBlock { watchdog.cancel() }
    }

    private func run(_ library: SyncID = library, account: String = "synthetic-account", sending: DeviceSendPermit? = nil,
                     _ call: @escaping @Sendable (Engine) async throws -> Void = { _ in }) async -> SyncTransportError? {
        do {
            let permit = SyncPermit(try sending ?? access.permit(), libraryID: library, userRecordName: account)
            try await slot.run(permit, make: { delivery in
                XCTAssertNil(engine, "two engines at once")
                let new = Engine(delivery)
                engine = new
                self.delivery = delivery
                built += 1
                return new
            }, call)
            return nil
        } catch { return error as? SyncTransportError ?? .other }
    }

    private func mayCommit() throws -> Bool { (try? XCTUnwrap(delivery).checked { true }) ?? false }

    private func reopenGate() {
        access.setAvailable(false)
        access.setAvailable(true)
    }

    private static func untilCancelled() async { while !Task.isCancelled { await Task.yield() } }

    func testAnEngineServesOnUntilACallEndsEarly() async throws {
        let failed = await run { _ in throw SyncTransportError.quotaExceeded }
        XCTAssertEqual(failed, .quotaExceeded)
        XCTAssertTrue(try mayCommit(), "a state between calls")
        let next = await run { try $0.delivery.checked {} }
        XCTAssertNil(next)
        XCTAssertEqual(built, 1)
    }

    /// Each call then returns as if nothing had happened, as CloudKit does.
    func testACallThatEndsEarlyRetiresItsEngine() async throws {
        let ends: [(SyncTransportError, @Sendable (Engine) async -> Void)] = [
            (.timedOut, { [clock] _ in
                clock.advance(by: .seconds(600))
                await Self.untilCancelled()
            }),
            (.cancelled, { [slot] _ in slot.cancel() }),
            (.stalePermit, { [access] engine in
                access.setAvailable(false)
                try? engine.delivery.checked {}
                access.setAvailable(true)
            }),
            (.other, { engine in try? engine.delivery.checked { throw CocoaError(.fileWriteOutOfSpace) } }),
        ]
        for (count, (reason, end)) in ends.enumerated() {
            let ended = await run { await end($0) }
            XCTAssertEqual(ended, reason)
            XCTAssertFalse(try mayCommit(), "\(reason)")
            XCTAssertEqual(built, count + 1)
            XCTAssertNil(engine, "\(reason): released once its call has returned")
        }
        let next = await run()
        XCTAssertNil(next)
        XCTAssertTrue(try mayCommit())
    }

    /// Whether or not the old engine delivered something while its permit was stale.
    func testAnEngineDoesNotOutliveItsPermit() async throws {
        for deliversBetweenCalls in [false, true] {
            _ = await run()
            let old = try XCTUnwrap(delivery), count = built
            reopenGate()
            if deliversBetweenCalls { XCTAssertThrowsError(try old.checked {}) }
            let next = await run { _ in XCTAssertThrowsError(try old.checked {}, "under the new permit") }
            XCTAssertNil(next)
            XCTAssertEqual(built, count + 1)
            XCTAssertThrowsError(try old.checked {})
            XCTAssertTrue(try mayCommit())
        }
    }

    /// The gate stays open: only the binding that the permit was issued under is gone.
    func testAnEngineDoesNotOutliveItsBinding() async throws {
        final class Binding: @unchecked Sendable { var stands = true }
        let binding = Binding()
        let bound = await run(sending: try access.permit { binding.stands })
        XCTAssertNil(bound)
        let old = try XCTUnwrap(delivery)
        binding.stands = false
        XCTAssertNoThrow(try access.permit(), "the gate is open")
        // The same library is joined again, under a permit of the new binding.
        let next = await run { _ in XCTAssertThrowsError(try old.checked {}) }
        XCTAssertNil(next)
        XCTAssertEqual(built, 2)
        XCTAssertTrue(try mayCommit())
    }

    func testACallerThatIsAlreadyCancelledLeavesTheEngineAsItIs() async throws {
        _ = await run()
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await run { _ in XCTFail("started") }
        }
        let reason = await cancelled.value
        XCTAssertEqual(reason, .cancelled)
        XCTAssertTrue(try mayCommit())
        _ = await run()
        XCTAssertEqual(built, 1)
    }

    func testNoEngineIsBuiltBeforeTheLastOnesCallReturned() async throws {
        let (held, release) = AsyncStream<Void>.makeStream()
        let (started, start) = AsyncStream<Void>.makeStream()
        let ended = Task {
            await run { _ in
                start.finish()
                await Task { for await _ in held {} }.value
            }
        }
        for await _ in started {}
        let second = await run()
        XCTAssertEqual(second, .notResponding, "one engine call at a time")
        XCTAssertFalse(slot.isStuck)
        clock.advance(by: .seconds(610))
        let reason = await ended.value
        XCTAssertEqual(reason, .timedOut)
        XCTAssertTrue(slot.isStuck)
        let refused = await run(SyncID(rawValue: Data(repeating: 9, count: 16))!)
        XCTAssertEqual(refused, .notResponding, "whatever the library")
        XCTAssertEqual(built, 1)
        let returned = Task { [slot] in
            await slot.stuckCallReturned()
            return slot.isStuck
        }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertTrue(slot.isStuck)
        release.finish()
        let isStuck = await returned.value
        XCTAssertFalse(isStuck, "it waits for the call")
        await slot.stuckCallReturned()
        let next = await run()
        XCTAssertNil(next)
        XCTAssertEqual(built, 2)
    }

    func testAnotherLibraryTakesAnotherEngineAndAStalePermitNone() async throws {
        _ = await run()
        let old = try XCTUnwrap(delivery)
        let stale = await run(account: "another-account")
        XCTAssertEqual(stale, .stalePermit)
        XCTAssertEqual(built, 1)
        let other = await run(SyncID(rawValue: Data(repeating: 9, count: 16))!)
        XCTAssertNil(other)
        XCTAssertEqual(built, 2)
        XCTAssertThrowsError(try old.checked {})
        XCTAssertTrue(try mayCommit())
    }
}
