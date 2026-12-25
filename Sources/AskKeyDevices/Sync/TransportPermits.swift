/// ADR 0015's permit for sync work bound to one iCloud account, before a library is chosen
/// (credential-sync spec → Transport seam). It adds no gate of its own: every check runs under
/// the wrapped permit's gate lock.
public struct SyncAccountPermit: Sendable {
    let send: DeviceSendPermit
    public let userRecordName: String

    /// `send`'s own `verifyStorage` says whether the binding this work began under still stands.
    public init(_ send: DeviceSendPermit, userRecordName: String) {
        self.send = send
        self.userRecordName = userRecordName
    }

    /// Runs `body` under the gate lock while the permit holds. Otherwise it throws
    /// `SyncTransportError.stalePermit` and `body` does not run. `body`'s own error is rethrown.
    public func checked<T>(_ body: () throws -> T) throws -> T {
        var admitted = false
        do {
            return try send.checked {
                guard send.access.verifiedAccount == userRecordName else { throw SyncTransportError.stalePermit }
                admitted = true
                return try body()
            }
        } catch {
            throw admitted ? error : SyncTransportError.stalePermit
        }
    }
}

/// Authority for one unit of sync work in one library: `SyncAccountPermit` with the library ID.
/// The coordinator runs every apply transaction and "mark sent" inside `checked`. A transport makes
/// its sink calls through a `SyncTransportAttempt`, which checks the permit too.
public struct SyncPermit: Sendable {
    public let libraryID: SyncID
    public let accountPermit: SyncAccountPermit

    public init(_ send: DeviceSendPermit, libraryID: SyncID, userRecordName: String) {
        self.libraryID = libraryID
        accountPermit = SyncAccountPermit(send, userRecordName: userRecordName)
    }

    /// The same authority for another library of the account.
    public init(_ accountPermit: SyncAccountPermit, libraryID: SyncID) { (self.accountPermit, self.libraryID) = (accountPermit, libraryID) }

    public func checked<T>(_ body: () throws -> T) throws -> T { try accountPermit.checked(body) }

    /// The permit for traffic in `zone`, refused unless it is this permit's library.
    public func accountPermit(for zone: SyncID) throws(SyncTransportError) -> SyncAccountPermit {
        guard zone == libraryID else { throw .stalePermit }
        return accountPermit
    }
}
