import AskKeyDevices
import Foundation

/// One device's `SyncTransport` on an `InMemorySyncServer`, under the same attempts and deadline as
/// the CloudKit one. Like the engine, a fetch commits each page first and the transport state that
/// covers it after. To restart a device, create another transport with the same device name and the
/// state its sink committed.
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

        fileprivate init(_ point: Point, ignoresCancel: Bool) {
            self.point = point
            self.ignoresCancel = ignoresCancel
        }

        /// Returns once the call waits here.
        public func reached() async { for await _ in arrival.stream {} }
        /// Returns once the waiting call was cancelled, by its deadline or anyone else.
        public func cancelled() async { for await _ in cancel.stream {} }
        /// Lets the call go on, and returns once it has ended, also if it was given up before.
        public func release() async {
            gate.continuation.finish()
            for await _ in end.stream {}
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
        let attempt: SyncTransportAttempt
        let failure: Failure?
        let hold: Hold?

        /// One round trip: the server does its work under the permit and attempt check, and its
        /// answer is dropped if either has ended by the time it arrives.
        func roundTrip<T>(_ work: () throws -> T) async throws -> T {
            if let hold, hold.point == .request { await hold.wait() }
            let result = try attempt.checked(work)
            if let hold, hold.point == .reply { await hold.wait() }
            return try attempt.checked { result }
        }

        func stage(_ page: SyncInboundPage, in sink: any SyncInboundSink) throws {
            guard !page.records.isEmpty || !page.deletions.isEmpty else { return }
            try attempt.checked { try sink.stage(page) }
        }
    }

    private let server: InMemorySyncServer
    private let device: String
    private let deadline: SyncTransportDeadline
    private let lock = NSLock()
    private var state: Data?
    private var limit: Int?
    private var unreadable: [String: SyncTransportError] = [:]
    private var failures: [Call: [Failure]] = [:]
    private var holds: [Call: Hold] = [:]
    private var running: [ObjectIdentifier: SyncTransportAttempt] = [:]
    private var engineIsStuck = false

    public init(server: InMemorySyncServer, device: String, state: Data? = nil, clock: any Clock<Duration> = SuspendingClock()) {
        self.server = server
        self.device = device
        self.state = state
        deadline = SyncTransportDeadline(clock: clock)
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
        let hold = Hold(point, ignoresCancel: ignoringCancel)
        lock.withLock { holds[call] = hold }
        return hold
    }

    // MARK: SyncTransport

    public func fetch(zone: SyncID, permit: SyncPermit, limit: Duration,
                      sink: any SyncInboundSink) async throws(SyncTransportError) {
        let from = lock.withLock { state }
        try await perform(.fetch, permit.accountPermit(for: zone), limit: limit) { run in
            try await self.read(run, zone: zone, from: from) { page, token in
                try run.stage(page, in: sink)
                try run.attempt.checked { try sink.saveTransportState(token) }
                self.lock.withLock { self.state = token }
            }
        }
    }

    public func scanZone(zone: SyncID, permit: SyncAccountPermit, sink: any SyncInboundSink) async throws(SyncTransportError) {
        let unreadable = unreadableRecords
        try await perform(.scanZone, permit) { run in
            var failed: SyncTransportError?
            try await self.read(run, zone: zone, from: nil) { page, _ in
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
            return try await perform(.send, permit.accountPermit) { run in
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
        return try await plain(.fetchRecords, permit.accountPermit(for: zone)) {
            if let error = names.lazy.compactMap({ unreadable[$0.text] }).first { throw error }
            return try self.server.records(named: names, in: zone, for: self.device)
        }
    }

    public func createZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await plain(.createZone, permit.accountPermit(for: zone)) { self.server.createZone(zone) }
    }

    public func deleteZone(_ zone: SyncID, permit: SyncPermit) async throws(SyncTransportError) {
        try await plain(.deleteZone, permit.accountPermit(for: zone)) { self.server.deleteZone(zone) }
    }

    public func libraryZones(permit: SyncAccountPermit) async throws(SyncTransportError) -> [SyncID] {
        try await plain(.libraryZones, permit) { self.server.libraries }
    }

    public func cancelAll() {
        for attempt in lock.withLock({ Array(running.values) }) { attempt.cancel() }
    }

    // MARK: Calls

    private func plain<T: Sendable>(_ call: Call, _ permit: SyncAccountPermit,
                                    _ work: @escaping @Sendable () throws -> T) async throws(SyncTransportError) -> T {
        try await perform(call, permit) { run in
            if let failure = run.failure, failure.progress == 0 { throw failure.error }
            let result = try await run.roundTrip(work)
            if let failure = run.failure { throw failure.error }
            return result
        }
    }

    /// Runs one call as one attempt. Only a fetch or send, which use the engine, can leave it stuck.
    private func perform<T: Sendable>(_ call: Call, _ permit: SyncAccountPermit, limit: Duration = SyncTransportDeadline.standard,
                                      _ work: @escaping @Sendable (Run) async throws -> T) async throws(SyncTransportError) -> T {
        let usesEngine = call == .fetch || call == .send
        let attempt = SyncTransportAttempt(permit)
        let run: Run? = lock.withLock {
            guard !usesEngine || !engineIsStuck else { return nil }
            running[ObjectIdentifier(attempt)] = attempt
            let failure = failures[call]?.isEmpty == false ? failures[call]!.removeFirst() : nil
            return Run(attempt: attempt, failure: failure, hold: holds.removeValue(forKey: call))
        }
        guard let run else { throw .notResponding }
        defer { lock.withLock { _ = running.removeValue(forKey: ObjectIdentifier(attempt)) } }
        do {
            let result = try await deadline.run(attempt, limit: limit) { try await work(run) }
            run.hold?.callEnded()
            return result
        } catch let stop as SyncTransportAttempt.Stopped {
            guard let stillRunning = stop.stillRunning else {
                run.hold?.callEnded()
                throw stop.reason
            }
            if usesEngine { lock.withLock { engineIsStuck = true } }
            Task {
                await stillRunning.value
                if usesEngine { self.lock.withLock { self.engineIsStuck = false } }
                run.hold?.callEnded()
            }
            throw stop.reason
        } catch {
            run.hold?.callEnded()
            throw error as? SyncTransportError ?? .other
        }
    }

    /// Reads the zone's changes since `from`, page by page, starting over when that token expired.
    private func read(_ run: Run, zone: SyncID, from: Data?, commit: (SyncInboundPage, Data) throws -> Void) async throws {
        var token = from
        var pages = 0
        var moreComing = true
        while moreComing {
            if let failure = run.failure, failure.progress == pages { throw failure.error }
            guard let changes = try await run.roundTrip({
                try server.changes(in: zone, for: device, since: token, limit: pageSize)
            }) else {
                token = nil
                continue
            }
            try commit(changes.page, changes.token)
            token = changes.token
            pages += 1
            moreComing = changes.moreComing
        }
        if let failure = run.failure { throw failure.error }
    }
}
