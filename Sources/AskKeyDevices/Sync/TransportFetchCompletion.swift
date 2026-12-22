/// Whether one read of the library zone was complete (credential-sync spec → Transport seam →
/// Complete fetch). The adapter records what one `fetchChanges()` call, or one plain scan,
/// delivered before it returned, in order, and then asks for the `failure`. Engine events that say
/// nothing about the library zone are left out; a fetch with no changes has only transport states.
struct SyncFetchCompletion: Sendable {
    enum Read: Sendable {
        case fetch
        /// Complete only with a final zone result, even if the zone is empty.
        case scan
    }

    /// An error says why the page was not staged, the state not committed, or the zone not read.
    enum Event: Equatable, Sendable {
        /// A page of the engine, or of a scan, where every operation has one, even an empty one.
        case page(SyncTransportError?)
        case transportState(SyncTransportError?)
        /// `didFetchRecordZoneChanges` for the library zone, or a scan's zone result, unless it
        /// says `moreComing`.
        case zoneFetched(SyncTransportError?)
        case zoneDeleted
        /// One record in a scan's page came back as an error. The page itself can still succeed.
        case recordFailed(SyncTransportError)
    }

    private var firstError: SyncTransportError?
    private var awaitsZoneFetched: Bool

    init(_ read: Read) { awaitsZoneFetched = read == .scan }

    mutating func record(_ event: Event) {
        let error: SyncTransportError?
        switch event {
        case .page(let failure):
            awaitsZoneFetched = true
            error = failure
        case .transportState(let failure):
            error = failure
        case .zoneFetched(let failure):
            awaitsZoneFetched = false
            error = failure
        case .zoneDeleted:
            error = .zoneMissing
        case .recordFailed(let failure):
            error = failure
        }
        firstError = firstError ?? error
    }

    /// Nil when the read was complete. `callError` is what the call itself threw; it comes first,
    /// because a timeout or cancel also shows as an error of the zone.
    func failure(callError: SyncTransportError?) -> SyncTransportError? {
        callError ?? firstError ?? (awaitsZoneFetched ? .other : nil)
    }
}
