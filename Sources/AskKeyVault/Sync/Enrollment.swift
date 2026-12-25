import AskKeyDevices
import Foundation

/// The enrollment of one Mac by another, as each side keeps it from the verified or signed kind 3 on (credential-sync spec →
/// Enrollment pairing → After kind 3). Both sides hold the same values except `state`. The iCloud account is the binding's.
package struct SyncEnrollment: Equatable, Sendable {
    /// What the member has until it knows whether its Add is on the chain.
    package struct Appending: Equatable, Sendable {
        /// The verified kind 3.
        package let confirmation: Data
        /// Drawn for the consent, which covers exactly the new member that has it.
        package let headID: SyncID
        /// No Add is signed or sent any more: the person has cancelled, or the last hour had begun. A clock that is set back
        /// does not open it again.
        package var isClosed = false

        package init(confirmation: Data, headID: SyncID) { (self.confirmation, self.headID) = (confirmation, headID) }
    }

    /// What the joining Mac has while it waits for its Add.
    package struct AwaitingAdd: Equatable, Sendable {
        /// The sealed kind 3 until CloudKit has it. It is sent again with the same bytes and never signed anew, and not once
        /// its own time is over.
        package var confirmation: DeviceEnvelope?
        package let since: Date

        package init(confirmation: DeviceEnvelope?, since: Date) { (self.confirmation, self.since) = (confirmation, since) }
    }

    /// Each side has states of its own. A joining Mac needs none once the merge has committed: `T`, which reopens its Add
    /// envelope, is stored with that (`SyncOwnEnvelope.transcript`), so the whole row goes. Whether its Add is on the chain
    /// is the binding's to say (`SyncUnfinishedJoin.isAdded`), in every state of its own.
    package enum State: Equatable, Sendable {
        case appending(Appending)
        case awaitingAdd(AwaitingAdd)
        /// The person has cancelled the join, and consented to the one Leave that this may take until `consentEnds`.
        case cancelled(consentEnds: Date)
        /// The Add is on the chain here. There is no deadline any more.
        case pendingMerge
    }

    package let libraryID: SyncID
    package let memberCard: DeviceCard
    package let memberName: String
    package let joinerCard: DeviceCard
    package let joinerName: String
    /// `T`, which also names the enrollment.
    package let transcript: SyncDigest
    package let deadline: Date
    package internal(set) var state: State

    package init(_ result: SyncEnrollmentResult, state: State) {
        (libraryID, memberCard, memberName) = (result.libraryID, result.memberCard, result.memberDisplayName)
        (joinerCard, joinerName) = (result.joinerCard, result.joinerDisplayName)
        (transcript, deadline, self.state) = (result.transcript, result.deadline, state)
    }

    package var enrollmentTag: SyncDigest { SyncEnrollmentDerivation.enrollmentTag(transcript: transcript) }

    /// The member starts no Add any more.
    package func isInLastHour(at date: Date) -> Bool { date >= SyncEnrollmentDerivation.lastHour(before: deadline) }
    /// The joining Mac gives up, once a complete scan has not found the Add.
    package func isPastDeadline(at date: Date) -> Bool { date >= deadline }
}

/// A join that has begun and not ended: from the signed kind 3 until this Mac is a member, or no longer waits to be one.
package struct SyncUnfinishedJoin: Equatable, Sendable {
    package let enrollment: SyncEnrollment
    /// The iCloud account that it began in, and the only one that it goes on in.
    package let userRecordName: String
    /// The Add is on the chain here. The transaction that stores the chain says so, whatever the enrollment's state is.
    package let isAdded: Bool

    /// When the consent to its Leave ends. Nil unless the person has cancelled it.
    package var consentEnds: Date? {
        if case .cancelled(let consentEnds) = enrollment.state { consentEnds } else { nil }
    }
}

/// The stored enrollment has another state than the one that a change comes from, or has ended. Nothing was written, and the
/// caller decides again on what is stored now.
package struct SyncEnrollmentChanged: Error, Equatable, Sendable {}

/// The `enrollment` row of `sync_state`. A version or a kind that this reader does not know is refused, never read as no
/// enrollment.
private struct SyncEnrollmentRow: Codable {
    static let version = 1

    /// Every version says in this way which binding it belongs to.
    struct Owner: Codable {
        let version: Int
        /// The binding's ID.
        let binding: Data
    }

    enum Kind: String, Codable { case appending, awaitingAdd, cancelled, pendingMerge }

    struct Appending: Codable {
        let confirmation: Data
        let headID: Data
        let isClosed: Bool
    }

    struct AwaitingAdd: Codable {
        let confirmation: DeviceEnvelope?
        let since: Date
    }

    let version: Int
    let binding: Data
    let kind: Kind
    let libraryID: Data
    let memberCard: Data
    let memberName: String
    let joinerCard: Data
    let joinerName: String
    let transcript: Data
    let deadline: Date
    /// What only the kind of this name has.
    var appending: Appending?
    var awaitingAdd: AwaitingAdd?
    var consentEnds: Date?

    init(_ enrollment: SyncEnrollment, for binding: SyncBindingPayload) throws {
        guard let id = binding.id, binding.libraryID == enrollment.libraryID.rawValue else { throw SyncTables.refusedState }
        (version, self.binding, libraryID) = (Self.version, id, binding.libraryID)
        (memberCard, memberName) = (enrollment.memberCard.bytes, enrollment.memberName)
        (joinerCard, joinerName) = (enrollment.joinerCard.bytes, enrollment.joinerName)
        (transcript, deadline) = (enrollment.transcript.rawValue, enrollment.deadline)
        switch enrollment.state {
        case .appending(let state):
            kind = .appending
            appending = Appending(confirmation: state.confirmation, headID: state.headID.rawValue, isClosed: state.isClosed)
        case .awaitingAdd(let state):
            kind = .awaitingAdd
            awaitingAdd = AwaitingAdd(confirmation: state.confirmation, since: state.since)
        case .cancelled(let consentEnds):
            kind = .cancelled
            self.consentEnds = consentEnds
        case .pendingMerge: kind = .pendingMerge
        }
    }

    var enrollment: SyncEnrollment {
        get throws {
            guard let libraryID = SyncID(rawValue: libraryID), let transcript = SyncDigest(rawValue: transcript) else {
                throw SyncTables.refusedState
            }
            return SyncEnrollment(libraryID: libraryID, memberCard: try DeviceCard(bytes: memberCard), memberName: memberName,
                                  joinerCard: try DeviceCard(bytes: joinerCard), joinerName: joinerName, transcript: transcript,
                                  deadline: deadline, state: try state)
        }
    }

    private var state: SyncEnrollment.State {
        get throws {
            switch kind {
            case .appending:
                guard let appending, let headID = SyncID(rawValue: appending.headID) else { throw SyncTables.refusedState }
                var state = SyncEnrollment.Appending(confirmation: appending.confirmation, headID: headID)
                state.isClosed = appending.isClosed
                return .appending(state)
            case .awaitingAdd:
                guard let awaitingAdd else { throw SyncTables.refusedState }
                return .awaitingAdd(.init(confirmation: awaitingAdd.confirmation, since: awaitingAdd.since))
            case .cancelled:
                guard let consentEnds else { throw SyncTables.refusedState }
                return .cancelled(consentEnds: consentEnds)
            case .pendingMerge: return .pendingMerge
            }
        }
    }
}

private extension SyncEnrollment {
    init(libraryID: SyncID, memberCard: DeviceCard, memberName: String, joinerCard: DeviceCard, joinerName: String,
         transcript: SyncDigest, deadline: Date, state: State) {
        (self.libraryID, self.memberCard, self.memberName) = (libraryID, memberCard, memberName)
        (self.joinerCard, self.joinerName) = (joinerCard, joinerName)
        (self.transcript, self.deadline, self.state) = (transcript, deadline, state)
    }
}

extension SyncTables {
    fileprivate static var refusedState: SyncStorageError { .rowRefused(table: SyncTable.state.rawValue) }

    /// The enrollment of the binding that stands. Nil when it has none: a row of an earlier binding says nothing about this
    /// one. Any other row that does not open is refused, and so is every one while the binding itself does not.
    func enrollment() throws -> SyncEnrollment? {
        guard let binding = try binding() else {
            guard try state(.binding) == nil else { throw Self.refusedState }
            return nil
        }
        guard !binding.hasEnded, let id = binding.id, let stored = try state(.enrollment) else { return nil }
        let decoder = PropertyListDecoder()
        do {
            let owner = try decoder.decode(SyncEnrollmentRow.Owner.self, from: stored)
            guard owner.binding == id else { return nil }
            guard owner.version == SyncEnrollmentRow.version else { throw Self.refusedState }
            return try decoder.decode(SyncEnrollmentRow.self, from: stored).enrollment
        } catch { throw Self.refusedState }
    }

    /// Only while the binding has none, not even one that is refused.
    func beginEnrollment(_ enrollment: SyncEnrollment, for binding: SyncBindingPayload) throws {
        guard try self.enrollment() == nil else { throw Self.refusedState }
        try save(enrollment, for: binding)
    }

    /// Nil for `next` ends it. `libraryIsGone` lets it end although the Add is on the chain here.
    fileprivate func changeEnrollment(_ transcript: SyncDigest, from state: SyncEnrollment.State, to next: SyncEnrollment.State?,
                                      libraryIsGone: Bool = false) throws {
        guard let binding = try binding(), var enrollment = try enrollment(), enrollment.transcript == transcript,
              enrollment.state == state else { throw SyncEnrollmentChanged() }
        guard let next else { return try end(enrollment, of: binding, libraryIsGone: libraryIsGone) }
        if next == .pendingMerge, binding.admission == nil { throw SyncEnrollmentChanged() }
        // A plan ends with the wait for its merge. If that goes on after all, the library is read anew.
        if case .cancelled = next { try deleteState(.pendingPlan) }
        enrollment.state = next
        try save(enrollment, for: binding)
    }

    /// With a join its binding ends, and nothing that this Mac read of the library stays. An Add that has been found since
    /// the caller looked ends in a merge, a Leave or a Remove, never here.
    private func end(_ enrollment: SyncEnrollment, of binding: SyncBindingPayload, libraryIsGone: Bool) throws {
        if case .appending = enrollment.state { return try deleteState(.enrollment) }
        guard enrollment.state != .pendingMerge, binding.admission == nil || libraryIsGone else { throw SyncEnrollmentChanged() }
        if case .cancelled = enrollment.state { return try endJoin(binding, as: nil) }
        var binding = binding
        binding.declinedBy = enrollment.memberName
        try endJoin(binding, as: .notAdded)
    }

    private func save(_ enrollment: SyncEnrollment, for binding: SyncBindingPayload) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try setState(.enrollment, encoder.encode(SyncEnrollmentRow(enrollment, for: binding)))
    }
}

extension Vault {
    /// The enrollment that this Mac has begun and not ended, for the binding that stands. One that it cannot read throws
    /// `rowRefused`, which is not the same as none.
    package func syncEnrollment() throws -> SyncEnrollment? { try store.readSyncTables { try $0.enrollment() } }

    /// The join that this Mac goes on with, read in one transaction.
    package func unfinishedSyncJoin() throws -> SyncUnfinishedJoin? {
        try store.readSyncTables { tables in
            guard let enrollment = try tables.enrollment(), let binding = try tables.binding(), !binding.isMember,
                  let userRecordName = binding.userRecordName else { return nil }
            if case .appending = enrollment.state { return nil }
            return SyncUnfinishedJoin(enrollment: enrollment, userRecordName: userRecordName, isAdded: binding.admission != nil)
        }
    }

    /// A member begins to add another Mac, before it signs anything, and one at a time. A Mac in no library begins its
    /// enrollment with its binding instead (`beginSyncBinding`, `beginSyncFounding`), so none begins while a founding or a
    /// join has not finished.
    package func beginSyncEnrollment(_ enrollment: SyncEnrollment) throws {
        try requireManagementSession()
        try writeSyncTables { tables in
            guard let binding = try tables.binding(), binding.isMember else { throw SyncTables.refusedState }
            try tables.beginEnrollment(enrollment, for: binding)
        }
    }

    /// Every change names the state that its caller has decided on, and throws `SyncEnrollmentChanged` over any other: a read
    /// may take minutes, and meanwhile the person can cancel, or another call can find the Add.
    package func updateSyncEnrollment(_ transcript: SyncDigest, from state: SyncEnrollment.State, to next: SyncEnrollment.State) throws {
        try writeSyncTables { try $0.changeEnrollment(transcript, from: state, to: next) }
    }

    /// This side has nothing more to wait for, so the row goes, and a join goes with all that belongs to it: its binding says
    /// `notAdded`, or goes too once the person has cancelled. `libraryIsGone` says that CloudKit no longer has the zone, or
    /// that another account than the join's is signed in, which has no such library. `added` is the Add that is on the chain:
    /// if the enrollment was closed, nobody expects it any more, and nothing else will say so.
    package func endSyncEnrollment(_ transcript: SyncDigest, from state: SyncEnrollment.State, libraryIsGone: Bool = false,
                                   added: SyncDigest? = nil) throws {
        try writeSyncTables { tables in
            try tables.changeEnrollment(transcript, from: state, to: nil, libraryIsGone: libraryIsGone)
            if let added, case .appending(let ended) = state, ended.isClosed { try tables.noteLateCancel(of: added) }
        }
    }
}
