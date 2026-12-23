import Foundation
import GRDB

/// Tells whoever sends that this Mac has something new to send (credential-sync spec → Sending → Schedule: local changes
/// are sent at once): a change or a decision of the person's or an agent's, and a statement that is on the chain. What
/// sync itself writes is not news, because the cycle that writes it reads the queue again. A transaction that records
/// several changes says so once, after it has committed.
final class SyncChangeNotice: @unchecked Sendable {
    private let lock = NSLock()
    private var listener: (@Sendable () -> Void)?
    /// The transaction that runs announces its commit already. One writer runs at a time.
    private var isAnnounced = false

    func listen(_ listener: @escaping @Sendable () -> Void) { lock.withLock { self.listener = listener } }

    func announce(after db: Database) {
        guard lock.withLock({ listener != nil && !isAnnounced }) else { return }
        lock.withLock { isAnnounced = true }
        db.afterNextTransaction { _ in self.end()?() } onRollback: { _ in _ = self.end() }
    }

    /// For what has committed already.
    func announce() { lock.withLock { listener }?() }

    private func end() -> (@Sendable () -> Void)? {
        lock.withLock {
            isAnnounced = false
            return listener
        }
    }
}

extension Vault {
    /// What sends this Mac's changes: the schedule of the running sync coordinator, which does nothing once it has
    /// stopped. It is called on the database's writer queue after the commit, so it only starts the work.
    package func onSyncChange(_ listener: @escaping @Sendable () -> Void) { deviceState.syncChanges.listen(listener) }
}
