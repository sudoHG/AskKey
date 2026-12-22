/// Whether one engine `fetchChanges()` call was a complete fetch (credential-sync spec →
/// Transport seam → Complete fetch). The adapter records the events delivered before the call
/// returned, in order, and then asks for the `failure`. Events that say nothing about the library
/// zone are left out; a fetch with no changes has only transport states.
struct SyncFetchCompletion: Sendable {
    /// An error says why the page was not staged, the state not committed, or the zone not read.
    enum Event: Equatable, Sendable {
        case page(SyncTransportError?)
        case transportState(SyncTransportError?)
        /// `didFetchRecordZoneChanges` for the library zone.
        case zoneFetched(SyncTransportError?)
        case zoneDeleted
    }

    private var firstError: SyncTransportError?
    private var pageAwaitsZoneFetched = false

    mutating func record(_ event: Event) {
        let error: SyncTransportError?
        switch event {
        case .page(let failure):
            pageAwaitsZoneFetched = true
            error = failure
        case .transportState(let failure):
            error = failure
        case .zoneFetched(let failure):
            pageAwaitsZoneFetched = false
            error = failure
        case .zoneDeleted:
            error = .zoneMissing
        }
        firstError = firstError ?? error
    }

    /// Nil when the fetch was complete. `callError` is what the call itself threw; it comes first,
    /// because a timeout or cancel also shows as an error of the zone.
    func failure(callError: SyncTransportError?) -> SyncTransportError? {
        callError ?? firstError ?? (pageAwaitsZoneFetched ? .other : nil)
    }
}
