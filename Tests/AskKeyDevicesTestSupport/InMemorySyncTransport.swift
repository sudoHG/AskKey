import AskKeyDevices
import Foundation

/// One device's `SyncTransport` on an `InMemorySyncServer`, under the same attempts, deadline and
/// engine slot as the CloudKit one. A fetch commits each page first and the transport state that
/// covers it after. A scan is one operation. To restart a device, create another transport with the
/// same device name and the state its sink committed.
public final class InMemorySyncTransport: SyncTransport, @unchecked Sendable {
    public enum Call: Hashable, Sendable {
        case fetch, send, fetchRecords, scanZone, createZone, deleteZone, libraryZones
    }

    /// A call that waits until it is released or, unless it ignores that, cancelled.
    public final class Hold: Sendable {
        public enum Point: Sendable {
            /// The server has not heard of the call yet.
            case request
            /// The server has done its part, and the device has not heard yet.
            case reply
        }

        fileprivate let point: Point
        private let ignoresCancel: Bool
        private let arrival = AsyncStream<Void>.makeStream()
        private let cancel = AsyncStream<Void>.makeStream()
        private let gate = AsyncStream<Void>.makeStream()
        private let end = AsyncStream<Void>.makeStream()
        private let engineIsStuck: @Sendable () -> Bool

        fileprivate init(_ point: Point, ignoresCancel: Bool, engineIsStuck: @escaping @Sendable () -> Bool) {
            self.point = point
            self.ignoresCancel = ignoresCancel
            self.engineIsStuck = engineIsStuck
        }

        /// Returns once the call waits here.
        public func reached() async { for await _ in arrival.stream {} }
        /// Returns once the waiting call was cancelled, by its deadline or anyone else.
        public func cancelled() async { for await _ in cancel.stream {} }
        /// Lets the call go on, and returns once it has ended, also if it was given up before.
        public func release() async {
            gate.continuation.finish()
            for await _ in end.stream {}
            while engineIsStuck() { await Task.yield() }
        }

        fileprivate func wait() async {
            arrival.continuation.finish()
            let released = Task { [gate] in for await _ in gate.stream {} }
            await withTaskCancellationHandler { await released.value } onCancel: {
                cancel.continuation.finish()
                if !ignoresCancel { gate.continuation.finish() }
            }
        }

        fileprivate func callEnded() { end.continuation.finish() }
    }

    private struct Failure {
        let error: SyncTransportError
        let progress: Int
        let reported: Int
    }

    private struct Run: Sendable {
        let authority: any Authority
        let failure: Failure?
        let hold: Hold?

        /// One round trip: the server does its work only while the call has its authority, and its
        /// answer is dropped if that has ended by the time it arrives.
        func roundTrip<T>(_ work: () throws -> T) async throws -> T {
            if let hold, hold.point == .request { await hold.wait() }
            let result = try authority.checked { Result(catching: work) }
            if let hold, hold.point == .reply { await hold.wait() }
            return try authority.checked { result }.get()
        }

        func stage(_ page: SyncInboundPage, in sink: any SyncInboundSink) throws {
            guard !page.records.isEmpty || !page.deletions.isEmpty else { return }
            try authority.checked { try sink.stage(page) }
        }
    }

    /// Like CKSyncEngine, it remembers what it delivered, whether or not that was committed.
    private final class Engine: @unchecked Sendable {
        let delivery: SyncEngineDelivery
        var position: Data?
        var sink: (any SyncInboundSink)?

        init(_ delivery: SyncEngineDelivery, position: Data?) {
            self.delivery = delivery
            self.position = position
        }
    }

    private let server: InMemorySyncServer
    private let device: String
    private let deadline: SyncTransportDeadline
    private let slot: SyncEngineSlot<Engine>
    private let lock = NSLock()
    private var committed: Data?
    private var lastEngine: Engine?
    private var limit: Int?
    private var unreadable: [String: SyncTransportError] = [:]
    private var failures: [Call: [Failure]] = [:]
    private var holds: [Call: Hold] = [:]
    private var operations: [ObjectIdentifier: SyncTransportAttempt] = [:]

    public init(server: InMemorySyncServer, device: String, state: Data? = nil, clock: any Clock<Duration> = SuspendingClock()) {
        self.server = server
        self.device = device
        committed = state
        deadline = SyncTransportDeadline(clock: clock)
        slot = SyncEngineSlot(deadline: deadline)
    }

    /// The most changes in one page; nil puts them all in one.
    public var pageSize: Int? {
        get { lock.withLock { limit } }
        set { lock.withLock { limit = newValue } }
    }

    /// Records that this device's plain operations fail to read, by name. A scan leaves them out of
    /// their page and goes on. Fetching one by name fails, as does the look at the server's record
    /// that a refused save needs when its body is in an asset.
    public var unreadableRecords: [String: SyncTransportError] {
        get { lock.withLock { unreadable } }
        set { lock.withLock { unreadable = newValue } }
    }

    /// Ends the next such call with `error` once `progress` of its work is done: pages committed by
    /// a fetch or scan, records saved or deleted by a send. Of these, a send reports only the first
    /// `reported`. For an atomic batch or any other call, 0 means nothing was done, and more means
    /// all of it was and only the reply was lost. Repeated calls queue up.
    public func failNext(_ call: Call, with error: SyncTransportError, after progress: Int = 0, reporting reported: Int = 0) {
        lock.withLock { failures[call, default: []].append(Failure(error: error, progress: progress, reported: reported)) }
    }

    /// Makes the next such call wait, a fetch or scan at its first page.
    public func holdNext(_ call: Call, at point: Hold.Point = .reply, ignoringCancel: Bool = false) -> Hold {
        let hold = Hold(point, ignoresCancel: ignoringCancel) { [slot] in slot.isStuck }
        lock.withLock { holds[call] = hold }
        return hold
    }

    /// The last engine that fetched, retired or not, reports its state between calls.
    public func reportEngineState() {
        guard let engine = lock.withLock({ lastEngine }) else { return }
        try? saveState(of: engine)
    }

    // MARK: SyncTransport

    public func fetch(zone: SyncID, permit: SyncPermit, limit: Duration,
                      sink: any SyncInboundSink) async throws(SyncTransportError) {
        _ = try permit.accountPermit(for: zone)
        try await onEngine(.fetch, permit, limit: limit) { run, engine in
            engine.sink = sink
            self.lock.withLock { self.lastEngine = engine }
            try await self.read(run, zone: zone, engine: engine) { page in
                try run.stage(page, in: sink)
                try self.saveState(of: engine)
            }
        }
    }

    public func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                         sink: any SyncInboundSink) async throws(SyncTransportError) {
        let unreadable = unreadableRecords
        try await plain(.scanZone, permit, limit: limit) { run in
            var failed: SyncTransportError?
            try await self.read(run, zone: zone) { page in
                var page = page
                failed = failed ?? page.records.lazy.compactMap { unreadable[$0.name] }.first
                page.records.removeAll { unreadable[$0.name] != nil }
                try run.stage(page, in: sink)
            }
            if let failed { throw failed }
        }
    }

    public func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        let unreadable = unreadableRecords
        do {
            return try await onEngine(.send, permit) { run, _ in
                let count = run.failure?.progress ?? .max
                let done = count == 0 ? [] : try await run.roundTrip { try self.server.apply(batch, first: count, in: permit.libraryID) }
                let reported = done.prefix(run.failure?.reported ?? .max).map { name, outcome in
                    guard case .changedOnServer(let record) = outcome, SyncSealing.usesAsset(sealedCount: record.body?.count ?? 0),
                          let error = unreadable[record.name] else { return (name, outcome) }
                    return (name, SyncSendOutcome.failed(error))
                }
                return batch.outcomes(reported: Dictionary(uniqueKeysWithValues: reported), otherwise: run.failure?.error ?? .other)
            }
        } catch {
            return batch.outcomes(reported: [:], otherwise: error)
        }
    }

    public func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                             permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        let unreadable = unreadableRecords
        return try await request(.fetchRecords, permit.accountPermit(for: zone)) {
            if let error = names.lazy.compactMap({ unreadable[$0.text] }).first { throw error }
            return try self.server.records(named: names, in: zone, for: self.device)
        }
    }

    public func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await request(.createZone, permit.accountPermit(for: zone)) { self.server.createZone(zone) }
    }

    public func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await request(.deleteZone, permit.accountPermit(for: zone)) { self.server.deleteZone(zone) }
    }

    public func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] {
        try await request(.libraryZones, permit) { self.server.libraries }
    }

    public func cancelAll() {
        slot.cancel()
        for attempt in lock.withLock({ Array(operations.values) }) { attempt.cancel() }
    }

    // MARK: Calls

    private func onEngine<T: Sendable>(
        _ call: Call, _ permit: SyncPermit, limit: Duration = SyncTransportDeadline.standard,
        _ work: @escaping @Sendable (Run, Engine) async throws -> T
    ) async throws(SyncTransportError) -> T {
        do {
            return try await slot.run(permit, limit: limit, make: { Engine($0, position: lock.withLock { committed }) }) { engine in
                try await self.start(call, under: engine.delivery) { try await work($0, engine) }
            }
        } catch { throw error as? SyncTransportError ?? .other }
    }

    private func plain<T: Sendable>(
        _ call: Call, _ permit: SyncAccountPermit, limit: Duration = SyncTransportDeadline.standard,
        _ work: @escaping @Sendable (Run) async throws -> T
    ) async throws(SyncTransportError) -> T {
        guard !slot.isStuck else { throw .notResponding }
        let attempt = SyncTransportAttempt(permit)
        lock.withLock { operations[ObjectIdentifier(attempt)] = attempt }
        defer { lock.withLock { _ = operations.removeValue(forKey: ObjectIdentifier(attempt)) } }
        do {
            return try await deadline.run(attempt, limit: limit) { try await self.start(call, under: attempt, work) }
        } catch let stop as SyncTransportAttempt.Stopped {
            throw stop.reason
        } catch { throw error as? SyncTransportError ?? .other }
    }

    /// A plain operation of one round trip.
    private func request<T: Sendable>(_ call: Call, _ permit: SyncAccountPermit,
                                      _ work: @escaping @Sendable () throws -> T) async throws(SyncTransportError) -> T {
        try await plain(call, permit) { run in
            if let failure = run.failure, failure.progress == 0 { throw failure.error }
            let result = try await run.roundTrip(work)
            if let failure = run.failure { throw failure.error }
            return result
        }
    }

    private func start<T>(_ call: Call, under authority: any Authority, _ work: (Run) async throws -> T) async throws -> T {
        let run = lock.withLock {
            Run(authority: authority, failure: failures[call]?.isEmpty == false ? failures[call]!.removeFirst() : nil,
                hold: holds.removeValue(forKey: call))
        }
        defer { run.hold?.callEnded() }
        return try await work(run)
    }

    private func saveState(of engine: Engine) throws {
        try engine.delivery.checked {
            guard let sink = engine.sink, let position = engine.position else { return }
            try sink.saveTransportState(position)
            lock.withLock { committed = position }
        }
    }

    /// Reads the zone's changes since the engine's position, page by page, starting over when that
    /// token expired. Without an engine it reads the whole zone.
    private func read(_ run: Run, zone: SyncID, engine: Engine? = nil, commit: (SyncInboundPage) throws -> Void) async throws {
        var token = engine?.position
        var pages = 0
        var moreComing = true
        while moreComing {
            if let failure = run.failure, failure.progress == pages { throw failure.error }
            guard let changes = try await run.roundTrip({
                let changes = try server.changes(in: zone, for: device, since: token, limit: pageSize)
                if let changes { engine?.position = changes.token }
                return changes
            }) else {
                token = nil
                continue
            }
            try commit(changes.page)
            token = changes.token
            pages += 1
            moreComing = changes.moreComing
        }
        if let failure = run.failure { throw failure.error }
    }
}

private protocol Authority: Sendable {
    func checked<T>(_ body: () throws -> T) throws -> T
}

extension SyncTransportAttempt: Authority {}
extension SyncEngineDelivery: Authority {}
