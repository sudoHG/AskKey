import Foundation

/// The one place for a sync engine (credential-sync spec → Transport seam → Retiring an engine).
/// Apple forbids two engines on one database, so the CloudKit transport shares one slot across the
/// process, whatever the library.
///
/// A call that ends early retires its engine, and so does the permit of its last call going stale,
/// because the committed state the engine was built from may be gone (an identity reset). Nothing
/// a retired engine delivers is committed, in a call or outside one. It is released once its call
/// has returned, and the next call builds a new one. Until then every call ends with
/// `notResponding`.
package final class SyncEngineSlot<Engine: Sendable>: @unchecked Sendable {
    private struct Occupant {
        let engine: Engine
        let delivery: SyncEngineDelivery
        let library: SyncID
        let userRecordName: String
    }

    private let deadline: SyncTransportDeadline
    private let lock = NSLock()
    private var running: SyncTransportAttempt?
    /// Set while an engine call that was given up has still not returned, and ends once it has.
    private var givenUp: Task<Void, Never>?
    /// Only the call that is `running` touches it.
    private var occupant: Occupant?

    package init(deadline: SyncTransportDeadline = SyncTransportDeadline()) { self.deadline = deadline }

    /// Whether an engine call was given up and has still not returned.
    package var isStuck: Bool { lock.withLock { givenUp != nil } }

    /// Returns once no engine call that was given up runs any more, so at once if there is none.
    package func stuckCallReturned() async {
        while let givenUp = lock.withLock({ givenUp }) { await givenUp.value }
    }

    /// Cancels the running engine call, if there is one.
    package func cancel() { lock.withLock { running }?.cancel() }

    /// Runs one engine call as one attempt, on the current engine or, if that is retired or belongs
    /// to another library or account, on a new one. `make` builds it from the last committed
    /// transport state, with the delivery that its delegate must make every commit through. A
    /// caller that is already cancelled leaves the engine as it is.
    package func run<Value: Sendable>(_ permit: SyncPermit, limit: Duration = SyncTransportDeadline.standard,
                                      make: (SyncEngineDelivery) throws -> Engine,
                                      _ call: @escaping @Sendable (Engine) async throws -> Value) async throws -> Value {
        let attempt = SyncTransportAttempt(permit.accountPermit)
        try lock.withLock {
            guard running == nil else { throw SyncTransportError.notResponding }
            running = attempt
        }
        if Task.isCancelled { attempt.cancel() }
        do {
            let engine = try attempt.checked { try self.currentEngine(for: permit, attempt, make) }
            let value = try await deadline.run(attempt, limit: limit) { try await call(engine) }
            callReturned()
            return value
        } catch let stop as SyncTransportAttempt.Stopped {
            if let stillRunning = stop.stillRunning {
                lock.withLock {
                    givenUp = Task {
                        await stillRunning.value
                        self.callReturned()
                    }
                }
            } else {
                callReturned()
            }
            throw stop.reason
        } catch {
            callReturned()
            throw error
        }
    }

    private func currentEngine(for permit: SyncPermit, _ attempt: SyncTransportAttempt,
                               _ make: (SyncEngineDelivery) throws -> Engine) rethrows -> Engine {
        let userRecordName = permit.accountPermit.userRecordName
        if let occupant, occupant.library == permit.libraryID, occupant.userRecordName == userRecordName,
           occupant.delivery.begin(attempt) {
            return occupant.engine
        }
        occupant?.delivery.retire()
        occupant = nil
        let delivery = SyncEngineDelivery(attempt), engine = try make(delivery)
        occupant = Occupant(engine: engine, delivery: delivery, library: permit.libraryID, userRecordName: userRecordName)
        return engine
    }

    private func callReturned() {
        if occupant?.delivery.isRetired == true { occupant = nil }
        lock.withLock {
            running = nil
            givenUp = nil
        }
    }
}

/// One engine's right to commit what it delivers. Between calls the last attempt still stands for
/// the engine, so a late transport state is committed after a call that ended well, while that
/// call's permit holds, and dropped otherwise.
package final class SyncEngineDelivery: @unchecked Sendable {
    private let gate: DeviceUpgradeAccess
    /// Under the gate lock.
    private var attempt: SyncTransportAttempt

    fileprivate init(_ attempt: SyncTransportAttempt) {
        gate = attempt.gate
        self.attempt = attempt
    }

    /// `SyncTransportAttempt.checked`, for every sink call, every recorded outcome and the batch
    /// handed to the engine.
    package func checked<T>(_ body: () throws -> T) throws -> T {
        try gate.serialized { try attempt.checked(body) }
    }

    fileprivate var isRetired: Bool { gate.serialized { attempt.hasEnded } }
    fileprivate func retire() { gate.serialized { attempt.cancel() } }

    /// False once the engine is retired, which a new attempt cannot undo. The last attempt is
    /// checked now, or what the engine still delivers under a stale permit would pass under the new.
    fileprivate func begin(_ next: SyncTransportAttempt) -> Bool {
        gate.serialized {
            guard next.gate === gate, (try? attempt.checked {}) != nil else { return false }
            attempt = next
            return true
        }
    }
}
