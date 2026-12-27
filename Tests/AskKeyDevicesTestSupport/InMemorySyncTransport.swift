import AskKeyDevices
import Foundation
import os

/// One device's `SyncTransport` on an `InMemorySyncServer`, under the same attempts, deadline and
/// engine slot as the CloudKit one. A fetch commits each page first and the transport state that
/// covers it after. A scan is one operation. To restart a device, create another transport with the
/// same device name and the state its sink committed.
public final class InMemorySyncTransport: SyncTransport, @unchecked Sendable {
    public enum Call: Hashable, Sendable {
        case fetch, send, fetchRecords, missingRecords, scanZone, createZone, deleteZone, libraryZones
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
        private let passes: OSAllocatedUnfairLock<Int>
        private let arrival = AsyncStream<Void>.makeStream()
        private let cancel = AsyncStream<Void>.makeStream()
        private let gate = AsyncStream<Void>.makeStream()
        private let end = AsyncStream<Void>.makeStream()
        private let engineIsStuck: @Sendable () -> Bool

        fileprivate init(_ point: Point, after passes: Int, ignoresCancel: Bool, engineIsStuck: @escaping @Sendable () -> Bool) {
            self.point = point
            self.passes = OSAllocatedUnfairLock(initialState: passes)
            self.ignoresCancel = ignoresCancel
            self.engineIsStuck = engineIsStuck
        }

        /// Returns once the call waits here, or has ended without.
        public func reached() async { for await _ in arrival.stream {} }
        /// Returns once the waiting call was cancelled, by its deadline or anyone else, or has ended.
        public func cancelled() async { for await _ in cancel.stream {} }
        /// Lets the call go on, and returns once it has ended, also if it was given up before.
        public func release() async {
            gate.continuation.finish()
            for await _ in end.stream {}
            while engineIsStuck() { await Task.yield() }
        }

        fileprivate func wait() async {
            let passes = passes.withLock { count in
                count -= 1
                return count >= 0
            }
            if passes { return }
            arrival.continuation.finish()
            let released = Task { [gate] in for await _ in gate.stream {} }
            await withTaskCancellationHandler { await released.value } onCancel: {
                cancel.continuation.finish()
                if !ignoresCancel { gate.continuation.finish() }
            }
        }

        fileprivate func callEnded() { for signal in [arrival, cancel, end] { signal.continuation.finish() } }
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

        /// One round trip. The server does its work only while the call has its authority, which may
        /// have ended before the reply: an error is checked here, and the caller must take an answer
        /// under the authority too.
        func roundTrip<T>(_ work: () throws -> T) async throws -> T {
            if let hold, hold.point == .request { await hold.wait() }
            let result = try authority.checked { Result(catching: work) }
            if let hold, hold.point == .reply { await hold.wait() }
            if case .failure = result { try authority.checked {} }
            return try result.get()
        }

        func stage(_ page: SyncInboundPage, in sink: any SyncInboundSink) throws {
            try authority.checked {
                if !page.records.isEmpty || !page.deletions.isEmpty { try sink.stage(page) }
            }
        }

        /// Ends the call if it is to fail, after `progress` or at all. A timeout, a cancel or a stale
        /// permit ends its authority as well, as a real one does.
        func failIfAsked(after progress: Int? = nil) throws {
            guard let failure, progress == nil || progress == failure.progress else { return }
            try authority.checked {
                if [.timedOut, .cancelled, .stalePermit].contains(failure.error) { throw failure.error }
            }
            throw failure.error
        }
    }

    /// Its state covers every page it has delivered, whether or not that was committed, as
    /// CKSyncEngine's does.
    private final class Engine: @unchecked Sendable {
        let delivery: SyncEngineDelivery
        // Both under the transport's lock.
        var state: Data?
        weak var sink: (any SyncInboundSink)?

        init(_ delivery: SyncEngineDelivery, state: Data?) {
            self.delivery = delivery
            self.state = state
        }
    }

    /// What a send was told before it ended, written only under its authority.
    private final class Reported: @unchecked Sendable {
        var outcomes: [SyncRecordName: SyncSendOutcome] = [:]
    }

    private let server: InMemorySyncServer
    private let device: String
    private let deadline: SyncTransportDeadline
    private let slot: SyncEngineSlot<Engine>
    private let lock = NSLock()
    private var committed: Data?
    private var lastEngine: Engine?
    private var hasFetched = false
    private var limit: Int?
    private var omitsOwn = false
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

    /// Leaves out of a fetch what this device saved itself since the change token, as CKSyncEngine does.
    public var leavesOutOwnSaves: Bool {
        get { lock.withLock { omitsOwn } }
        set { lock.withLock { omitsOwn = newValue } }
    }

    /// Records that this device's plain operations fail to read, by name. A scan leaves them out of
    /// their page, goes on and says so. Fetching one by name fails, as does the look at the server's record
    /// that a refused save needs when its body is in an asset. Asking whether one is missing has no
    /// answer for it.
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

    /// Makes the next such call wait, a fetch or scan at the page that follows the first `pages`.
    public func holdNext(_ call: Call, at point: Hold.Point = .reply, after pages: Int = 0, ignoringCancel: Bool = false) -> Hold {
        let hold = Hold(point, after: pages, ignoresCancel: ignoringCancel) { [slot] in slot.isStuck }
        lock.withLock { holds[call] = hold }
        return hold
    }

    /// The last engine that fetched, retired or not, reports its state outside any call, to the sink
    /// of that fetch if it still exists.
    public func reportEngineState() {
        guard let engine = lock.withLock({ lastEngine }) else { return }
        try? saveState(of: engine)
    }

    // MARK: SyncTransport

    public func fetch(zone: SyncID, permit: SyncPermit, limit: Duration,
                      sink: any SyncInboundSink) async throws(SyncTransportError) -> SyncFetchExtent {
        _ = try permit.accountPermit(for: zone)
        return try await onEngine(.fetch, permit, limit: limit) { run, engine in
            let state = self.lock.withLock {
                self.hasFetched = true
                engine.sink = sink
                self.lastEngine = engine
                return engine.state
            }
            return try await self.read(run, zone: zone, from: state, restarts: true, leavingOutOwn: self.leavesOutOwnSaves) { page, state in
                let staged = Result { try run.stage(page, in: sink) }
                // It moves past a page that was dropped as well, and is then refused itself.
                self.lock.withLock { engine.state = state }
                try staged.get()
                try self.saveState(of: engine, in: sink)
            }
        }
    }

    public func scanZone(zone: SyncID, permit: SyncAccountPermit, limit: Duration,
                         sink: any SyncInboundSink) async throws(SyncTransportError) -> [SyncUnreadRecord] {
        let unreadable = unreadableRecords
        return try await plain(.scanZone, permit, limit: limit) { run in
            var unread: [SyncUnreadRecord] = []
            _ = try await self.read(run, zone: zone, from: nil) { page, _ in
                var page = page
                unread += page.records.compactMap { record in unreadable[record.name].map { .init(name: record.name, error: $0) } }
                page.records.removeAll { unreadable[$0.name] != nil }
                try run.stage(page, in: sink)
            }
            return unread
        }
    }

    public func send(_ batch: SyncOutboundBatch, permit: SyncPermit) async -> [SyncRecordName: SyncSendOutcome] {
        let reported = Reported()
        let work: @Sendable (Run) async throws -> Void = { run in
            try run.failIfAsked(after: 0)
            let count = run.failure?.progress ?? .max
            let done = try await run.roundTrip { try self.server.apply(batch, first: count, in: permit.libraryID, by: self.device) }
            try run.authority.checked {
                for (name, outcome) in done.prefix(run.failure?.reported ?? .max) {
                    reported.outcomes[name] = self.withAsset(outcome, of: name, in: permit.libraryID)
                }
            }
            try run.failIfAsked()
        }
        do {
            if batch.atomic, !lock.withLock({ hasFetched }) {
                try await plain(.send, permit.accountPermit, work)
            } else {
                try await onEngine(.send, permit) { run, _ in try await work(run) }
            }
            return batch.outcomes(reported: reported.outcomes, otherwise: .other)
        } catch {
            return batch.outcomes(reported: reported.outcomes, otherwise: error)
        }
    }

    /// CloudKit leaves the asset out of a conflict, so such a record is read by name. It may be gone by then.
    private func withAsset(_ outcome: SyncSendOutcome, of name: SyncRecordName, in library: SyncID) -> SyncSendOutcome {
        guard case .changedOnServer(let record) = outcome,
              SyncSealing.usesAsset(sealedCount: record.body?.count ?? 0) else { return outcome }
        if let error = unreadableRecords[name.text] { return .failed(error) }
        guard let read = try? server.records(named: [name], in: library, for: device) else { return .failed(.other) }
        return read[name].map(SyncSendOutcome.changedOnServer) ?? .failed(.recordMissing)
    }

    public func fetchRecords(named names: [SyncRecordName], zone: SyncID,
                             permit: SyncPermit) async throws(SyncTransportError) -> [SyncRecordName: SyncFetchedRecord] {
        let unreadable = unreadableRecords
        return try await request(.fetchRecords, permit.accountPermit(for: zone)) {
            if let error = names.lazy.compactMap({ unreadable[$0.text] }).first { throw error }
            return try self.server.records(named: names, in: zone, for: self.device)
        }
    }

    public func missingRecords(named names: [SyncRecordName], zone: SyncID,
                               permit: SyncPermit) async throws(SyncTransportError) -> Set<SyncRecordName> {
        let unreadable = unreadableRecords
        return try await request(.missingRecords, permit.accountPermit(for: zone)) {
            let there = try self.server.records(named: names, in: zone, for: self.device)
            return Set(names.filter { unreadable[$0.text] == nil && there[$0] == nil })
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

    public func stuckCallReturned() async { await slot.stuckCallReturned() }

    // MARK: Calls

    private func onEngine<T: Sendable>(
        _ call: Call, _ permit: SyncPermit, limit: Duration = SyncTransportDeadline.standard,
        _ work: @escaping @Sendable (Run, Engine) async throws -> T
    ) async throws(SyncTransportError) -> T {
        do {
            return try await slot.run(permit, limit: limit, make: { Engine($0, state: lock.withLock { committed }) }) { engine in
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
            try run.failIfAsked(after: 0)
            let result = try await run.roundTrip(work)
            try run.failIfAsked()
            return try run.authority.checked { result }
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

    /// Outside a call, the engine's own sink takes it.
    private func saveState(of engine: Engine, in given: (any SyncInboundSink)? = nil) throws {
        try engine.delivery.checked {
            let (state, own) = lock.withLock { (engine.state, engine.sink) }
            guard let state, let sink = given ?? own else { return }
            try sink.saveTransportState(state)
            lock.withLock { committed = state }
        }
    }

    /// Reads the zone's changes since `from`, page by page. When a token expires it starts over, once
    /// and only if `restarts`: what a scan has staged may be gone from the server.
    private func read(_ run: Run, zone: SyncID, from: Data?, restarts: Bool = false, leavingOutOwn: Bool = false,
                      commit: (SyncInboundPage, Data) throws -> Void) async throws -> SyncFetchExtent {
        var named: Set<String>? = from == nil ? [] : nil
        var token = from
        var mayRestart = restarts
        var pages = 0
        var moreComing = true
        while moreComing {
            try run.failIfAsked(after: pages)
            guard let changes = try await run.roundTrip({
                try server.changes(in: zone, for: device, since: token, limit: pageSize, leavingOutOwn: leavingOutOwn)
            }) else {
                guard mayRestart else { throw SyncTransportError.other }
                (token, mayRestart, named) = (nil, false, [])
                continue
            }
            try commit(changes.page, changes.token)
            named?.formUnion(changes.page.names)
            token = changes.token
            pages += 1
            moreComing = changes.moreComing
        }
        try run.failIfAsked()
        return named.map(SyncFetchExtent.wholeZone) ?? .changes
    }
}

private protocol Authority: Sendable {
    func checked<T>(_ body: () throws -> T) throws -> T
}

extension SyncTransportAttempt: Authority {}
extension SyncEngineDelivery: Authority {}
