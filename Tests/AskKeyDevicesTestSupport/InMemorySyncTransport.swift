import AskKeyDevices
import Foundation

/// One device's `SyncTransport` on an `InMemorySyncServer`. Like the engine, a fetch commits each
/// page first and the transport state that covers it after. To restart a device, create another
/// transport with the same device name and the state its sink committed.
public final class InMemorySyncTransport: SyncTransport, @unchecked Sendable {
    public enum Call: Hashable, Sendable {
        case fetch, send, fetchRecords, scanZone, createZone, deleteZone, libraryZones
    }

    /// A call whose reply is on its way: the server has done its part, and the device has not
    /// heard. It ends when released, or when the call is cancelled.
    public final class Hold: Sendable {
        private let arrival = AsyncStream<Void>.makeStream()
        private let reply = AsyncStream<Void>.makeStream()

        /// Returns once the call waits here.
        public func reached() async { for await _ in arrival.stream {} }
        public func release() { reply.continuation.finish() }

        fileprivate func wait() async {
            arrival.continuation.finish()
            for await _ in reply.stream {}
        }
    }

    private struct Failure {
        let error: SyncTransportError
        let progress: Int
        let reported: Int
    }

    private struct Run {
        let failure: Failure?
        let hold: Hold?
        let cancellations: Int
    }

    private let server: InMemorySyncServer
    private let device: String
    private let lock = NSLock()
    private var state: Data?
    private var limit: Int?
    private var failures: [Call: [Failure]] = [:]
    private var holds: [Call: Hold] = [:]
    private var waiting: [Hold] = []
    private var cancellations = 0

    public init(server: InMemorySyncServer, device: String, state: Data? = nil) {
        self.server = server
        self.device = device
        self.state = state
    }

    /// The most changes in one page; nil puts them all in one.
    public var pageSize: Int? {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue } }
    }

    /// Ends the next such call with `error` once `progress` of its work is done: pages committed by
    /// a fetch or scan, records saved or deleted by a send. Of these, a send reports only the first
    /// `reported`. For an atomic batch or any other call, 0 means nothing was done, and more means
    /// all of it was and only the reply was lost. Repeated calls queue up.
    public func failNext(_ call: Call, with error: SyncTransportError, after progress: Int = 0, reporting reported: Int = 0) {
        lock.withLock { failures[call, default: []].append(Failure(error: error, progress: progress, reported: reported)) }
    }

    /// Holds back the server's first reply to the next such call.
    public func holdNext(_ call: Call) -> Hold {
        let hold = Hold()
        lock.withLock { holds[call] = hold }
        return hold
    }

    // MARK: SyncTransport

    public func fetch(zone: SyncID, permit: SyncPermit, sink: any SyncInboundSink) async throws(SyncTransportError) {
        try await read(.fetch, zone: zone, permit: permit.accountPermit(for: zone), sink: sink)
    }

    public func scanZone(zone: SyncID, permit: SyncAccountPermit, sink: any SyncInboundSink) async throws(SyncTransportError) {
        try await read(.scanZone, zone: zone, permit: permit, sink: sink)
    }

    public func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        let run = begin(.send)
        do throws(SyncTransportError) {
            var done: [(SyncRecordName, SyncSendOutcome)] = []
            if run.failure?.progress != 0 {
                done = try await roundTrip(run, permit.accountPermit) {
                    try self.server.apply(batch, first: run.failure?.progress ?? .max, in: permit.libraryID)
                }
            }
            guard let failure = run.failure else { return Dictionary(uniqueKeysWithValues: done) }
            return batch.outcomes(reported: Dictionary(uniqueKeysWithValues: done.prefix(failure.reported)), otherwise: failure.error)
        } catch {
            return batch.outcomes(reported: [:], otherwise: error)
        }
    }

    public func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                             permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        try await perform(.fetchRecords, permit.accountPermit(for: zone)) {
            try self.server.records(named: names, in: zone, for: self.device)
        }
    }

    public func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await perform(.createZone, permit.accountPermit(for: zone)) { self.server.createZone(zone) }
    }

    public func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await perform(.deleteZone, permit.accountPermit(for: zone)) { self.server.deleteZone(zone) }
    }

    public func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] {
        try await perform(.libraryZones, permit) { self.server.libraries }
    }

    public func cancelAll() {
        lock.withLock {
            cancellations += 1
            waiting.forEach { $0.release() }
        }
    }

    // MARK: Calls

    private func begin(_ call: Call) -> Run {
        lock.withLock {
            let failure = failures[call]?.isEmpty == false ? failures[call]!.removeFirst() : nil
            return Run(failure: failure, hold: holds.removeValue(forKey: call), cancellations: cancellations)
        }
    }

    private func perform<T>(_ call: Call, _ permit: SyncAccountPermit, _ work: () throws -> T) async throws(SyncTransportError) -> T {
        let run = begin(call)
        if let failure = run.failure, failure.progress == 0 { throw failure.error }
        let result = try await roundTrip(run, permit, work)
        if let failure = run.failure { throw failure.error }
        return result
    }

    /// The server does its work under the permit check. The reply is dropped if the call was
    /// cancelled, or the permit went stale, while it was on its way.
    private func roundTrip<T>(_ run: Run, _ permit: SyncAccountPermit, _ work: () throws -> T) async throws(SyncTransportError) -> T {
        try requireRunning(run)
        let result = try checked(permit, work)
        if let hold = run.hold {
            lock.withLock { waiting.append(hold) }
            await hold.wait()
            lock.withLock { waiting.removeAll { $0 === hold } }
        }
        try requireRunning(run)
        try checked(permit) {}
        return result
    }

    private func requireRunning(_ run: Run) throws(SyncTransportError) {
        if Task.isCancelled || lock.withLock({ cancellations != run.cancellations }) { throw .cancelled }
    }

    private func checked<T>(_ permit: SyncAccountPermit, _ body: () throws -> T) throws(SyncTransportError) -> T {
        do { return try permit.checked(body) } catch { throw error as? SyncTransportError ?? .other }
    }

    /// Only a fetch starts from, and commits, a transport state.
    private func read(_ call: Call, zone: SyncID, permit: SyncAccountPermit, sink: any SyncInboundSink) async throws(SyncTransportError) {
        let run = begin(call)
        var token = call == .fetch ? lock.withLock { state } : nil
        var pages = 0
        var moreComing = true
        while moreComing {
            if let failure = run.failure, failure.progress == pages { throw failure.error }
            guard let changes = try await roundTrip(run, permit, {
                try self.server.changes(in: zone, for: self.device, since: token, limit: self.pageSize)
            }) else {
                token = nil
                continue
            }
            if !changes.page.records.isEmpty || !changes.page.deletions.isEmpty {
                try checked(permit) { try sink.stage(changes.page) }
            }
            if call == .fetch {
                try checked(permit) { try sink.saveTransportState(changes.token) }
                lock.withLock { state = changes.token }
            }
            token = changes.token
            pages += 1
            moreComing = changes.moreComing
        }
        if let failure = run.failure { throw failure.error }
    }
}
