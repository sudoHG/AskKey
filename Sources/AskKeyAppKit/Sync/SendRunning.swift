import AskKeyDevices
import AskKeyVault
import Foundation

/// The classes of the send order (credential-sync spec → Sending → Send order), the first one first.
enum SyncSendClass: Int, Comparable {
    /// Statement batches, and a head that a statement waits for.
    case statement
    /// Deletions and restrictions.
    case restriction
    /// Every other item and head.
    case other

    static func < (one: Self, other: Self) -> Bool { one.rawValue < other.rawValue }
}

/// A batch of the send cycle that the transport has now. An append's is not one: nothing takes its place.
struct SyncRunningSend {
    let sends: [SyncQueuedSend]
    let rank: SyncSendClass
    /// Its one body is in an asset, which may take the whole deadline.
    let isUpload: Bool
    let call: Task<[SyncRecordName: SyncSendOutcome], Never>
    /// It was cancelled for something that goes before it. What the call still returns says what became of each record.
    private(set) var hasYielded = false

    init(_ sends: [SyncQueuedSend], as rank: SyncSendClass, isUpload: Bool, call: Task<[SyncRecordName: SyncSendOutcome], Never>) {
        (self.sends, self.rank, self.isUpload, self.call) = (sends, rank, isUpload, call)
    }

    mutating func yield() {
        hasYielded = true
        call.cancel()
    }
}

/// What ends a running call before its time (credential-sync spec → Sending → Send order, Unconfirmed versions). None of
/// this waits for its turn, because the call that it is about has the turn. It only asks that one to end, never under a
/// storage lock, and the next call starts once it has returned.
extension SyncCoordinator {
    /// Hands `batch` over. Returns the outcomes, and whether something else took its place. The call has a task of its own:
    /// cancelling that one ends this call alone, and also one that has not reached the transport yet.
    func carry(_ batch: SyncOutboundBatch, _ sends: [SyncQueuedSend], as rank: SyncSendClass,
               _ permit: SyncPermit) async -> (outcomes: [SyncRecordName: SyncSendOutcome], hasYielded: Bool) {
        let isUpload = batch.saves.contains { SyncSealing.usesAsset(sealedCount: $0.body.count) }
        let call = Task { [transport] in await transport.send(batch, permit: permit) }
        sending.running = SyncRunningSend(sends, as: rank, isUpload: isUpload, call: call)
        let outcomes = await call.value
        defer { sending.running = nil }
        return (outcomes, sending.running?.hasYielded == true)
    }

    /// Something of the class `rank` is to go: it does not wait for the upload of a lower class. One of the first two also
    /// ends a fetch that was given longer than the standard deadline, which keeps the pages it committed and its longer
    /// deadline for the next try. Before the first complete fetch it waits for that one, because only it may ever bring what
    /// a send needs. After the one it ends, the fetch before a send comes at once, unless what is to go `readsItself`.
    func makeRoom(for rank: SyncSendClass, readsItself: Bool = false) {
        if let running = sending.running, running.isUpload, rank < running.rank { sending.running?.yield() }
        if rank < .other, isFetchingSlowly, hasFetched {
            // An append may come after a Hide that still needs the fetch.
            if !readsItself { sending.hasCutFetch = true }
            transport.cancelAll()
        }
    }

    /// This Mac has recorded a change, or decided something. If a restriction, a deletion or a decision has taken back a
    /// version that a send carries, the send ends, so that CloudKit gets it as rarely as can be. A restriction or a
    /// deletion of another item makes room for itself. Any other change waits.
    func noteChange() {
        // One that cannot be told counts: ending a send costs a retry at most.
        if let running = sending.running, (try? vault.hasSupersededSend(running.sends)) ?? true { sending.running?.yield() }
        guard sending.running?.isUpload == true || isFetchingSlowly, pass?.allowsBuilding == true,
              (try? vault.hasRestrictionToBuild(as: counters.device, frozen: isFrozen)) == true else { return }
        makeRoom(for: .restriction)
    }
}
