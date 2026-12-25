import AskKeyDevices
import AskKeyVault
import Foundation

enum SyncCounterError: Error, Equatable {
    /// No fetch of this process is complete and read to its end, so a rolled-back Mac could reuse a counter.
    case noCompleteFetch
}

/// The one source of this Mac's counters, which its items and heads share (credential-sync spec → Sending →
/// Counters). The first one of a process is above the Keychain mark, its database copy, and this Mac's highest
/// entry in anything fetched; each later one is one higher, or above an entry seen since. A counter is used only
/// once the mark, in the Keychain and then in the database, is at or above it, so none is ever given out again,
/// whatever becomes of the version it was for.
///
/// A mark that another device ID wrote, as before an identity reset that was cut short, counts as a floor too, and
/// this Mac's own then replaces it: a counter that is too high harms nothing, a reused one hides a change. One that
/// does not open gives no counter at all: what it held is unknown, and `saveSyncWriterMark` never overwrites it.
/// Only an identity reset clears it, and the end of sync on this Mac alone. A missing one leaves the other two floors.
final class SyncCounterSource: @unchecked Sendable {
    /// Entries from here on are no floor. No Mac counts this far, so only a hostile writer can have made one, and
    /// above it there would soon be no counter left; this Mac then writes nothing over that one item, whose
    /// version stays above its own.
    static let limit: UInt64 = 1 << 63
    /// How many counters one Keychain write reserves.
    static let reservation: UInt64 = 1_024

    private let vault: Vault
    let device: DeviceID
    /// One for all sources, so that two of them over one library, as when a coordinator replaces another, cannot
    /// reserve the same counters.
    private static let lock = NSLock()
    // Under the lock, with everything `next` reads and writes.
    private var isOpen = false
    private var last: UInt64 = 0
    private var reserved: UInt64 = 0

    init(vault: Vault, device: DeviceID) { (self.vault, self.device) = (vault, device) }

    /// A complete fetch of this process has been read to its end, so every entry in it has been seen.
    func open() { Self.lock.withLock { isOpen = true } }

    /// The next counter. Call it outside every lock and transaction: it may write the Keychain and the database.
    func next() throws -> UInt64 {
        try Self.lock.withLock {
            guard isOpen else { throw SyncCounterError.noCompleteFetch }
            let stored = try vault.syncCounters()
            var counter = max(last, stored.seen) + 1
            if counter > reserved {
                counter = max(counter, stored.mark + 1, (try vault.syncWriterMark()?.mark ?? 0) + 1)
                let mark = counter + Self.reservation - 1
                try vault.saveSyncWriterMark(SyncWriterMark(deviceID: device, mark: mark))
                try vault.saveSyncCounterMark(mark)
                reserved = mark
            }
            last = counter
            return counter
        }
    }

    /// The Keychain mark does not open, so `next` gives no counter.
    var isMarkRefused: Bool {
        do { _ = try vault.syncWriterMark() } catch { return error as? SyncStorageError == .keychainValueRefused }
        return false
    }

    /// What this Mac's own entry in a fetched vector or head counts for.
    static func floor(_ counter: UInt64) -> UInt64 { counter < limit ? counter : 0 }
}
