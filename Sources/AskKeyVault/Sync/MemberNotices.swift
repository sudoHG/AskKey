import AskKeyDevices
import Foundation

/// What a member is told once, until the person dismisses it (credential-sync spec → Mac App and copy).
package enum SyncMemberNotice: Hashable, Sendable {
    /// Another member added the Mac with this admission, or this one did, and a **Cancel** came too late.
    case joined(SyncDigest)
    /// The member set, replaced or removed the recovery key, or cleared it with a Remove: that `statement`.
    case recoveryKeyChanged(by: SyncDigest, statement: SyncDigest)
    /// This Mac's database was an older copy, and has caught up.
    case restoredFromOlderCopy
    /// This Mac left, was removed, or its identity was reset. The binding's state says which, so `SyncMembers.notices` never
    /// has it.
    case ended
    /// The other Mac did not add this one. `SyncMembers.declinedBy` has it, and `notices` never does.
    case declined
}

/// The Macs of the library that this Mac syncs with, or synced with last, as far as it has read the chain (credential-sync
/// spec → Mac App and copy). None of it needs this Mac's keys or iCloud.
package struct SyncMembers: Equatable, Sendable {
    package fileprivate(set) var libraryID: SyncID?
    /// In the order of the chain, those that have left included.
    package fileprivate(set) var entries: [SyncMemberList.Entry] = []
    package fileprivate(set) var ownAdmission: SyncDigest?
    /// The current members but this Mac whose last head does not say that they follow the chain to its tip: it names an earlier
    /// position or a branch that this Mac rejected, its row does not open, or none was seen.
    package fileprivate(set) var notUpdated: Set<SyncDigest> = []
    /// The oldest first, without those that the person dismissed.
    package fileprivate(set) var notices: [SyncMemberNotice] = []
    package fileprivate(set) var isEndDismissed = false
    /// This Mac founds the library or joins it, and is no member yet.
    package fileprivate(set) var isJoining = false
    /// The Mac whose Add never came for the last join, until the person dismisses that.
    package fileprivate(set) var declinedBy: String?

    package init() {}
}

extension Vault {
    package func syncMembers() throws -> SyncMembers {
        try store.readSyncTables { tables in
            var members = SyncMembers()
            guard let binding = try tables.ifReadable({ try tables.binding() }) ?? nil,
                  let library = SyncID(rawValue: binding.libraryID) else { return members }
            let list = try tables.memberList(), chain = list.chains[library]
            members.libraryID = library
            members.entries = list.entries.filter { $0.library == library && $0.isOnPath }
            members.ownAdmission = binding.admission.flatMap(SyncDigest.init(rawValue:))
            members.isEndDismissed = binding.isEndDismissed ?? false
            (members.isJoining, members.declinedBy) = (binding.state == .joining, binding.declinedBy)
            let others = members.entries.filter { $0.departure == nil && $0.admission != members.ownAdmission }
            let heads = others.isEmpty ? [:] : try tables.headClaims().readable
            members.notUpdated = Set(others.map(\.admission).filter { member in
                guard let head = heads[member] else { return true }
                // Under an epoch that this Mac does not have: that one is ahead.
                if head.unopened != nil { return false }
                guard let claim = head.claim else { return true }
                return chain.map { claim.position < $0.tip || $0.astray.contains(member) } ?? false
            })
            members.notices = members.notices(chain, binding)
            return members
        }
    }

    /// **Dismiss** below a notice, also once the binding has ended. It lasts as long as the binding.
    package func dismissSyncNotice(_ notice: SyncMemberNotice) throws {
        try requireManagementSession()
        try writeSyncTables { tables in
            guard var binding = try tables.binding() else { return }
            switch notice {
            case .joined(let statement), .recoveryKeyChanged(_, let statement):
                var dismissed = binding.dismissed ?? []
                if !dismissed.contains(statement.rawValue) { dismissed.append(statement.rawValue) }
                binding.dismissed = dismissed
            case .restoredFromOlderCopy: binding.restoredAt = nil
            case .ended:
                guard binding.hasEnded else { return }
                binding.isEndDismissed = true
            case .declined: binding.declinedBy = nil
            }
            try tables.setState(.binding, binding.encoded())
        }
    }
}

extension SyncTables {
    /// A **Cancel** came too late for this Mac's own Add with that admission.
    func noteLateCancel(of admission: SyncDigest) throws {
        guard var binding = try binding() else { return }
        binding.lateCancels = (binding.lateCancels ?? []) + [admission.rawValue]
        try setState(.binding, binding.encoded())
    }
}

private extension SyncMembers {
    /// Whatever another member did after this Mac was admitted, and what this Mac did in spite of a **Cancel**, by where it
    /// stands on the chain.
    func notices(_ chain: SyncMemberList.Chain?, _ binding: SyncBindingPayload) -> [SyncMemberNotice] {
        guard let ownAdmission else { return [] }
        var notices: [(position: UInt32, notice: SyncMemberNotice)] = []
        if let own = entries.first(where: { $0.admission == ownAdmission }) {
            let late = Set(binding.lateCancels ?? [])
            notices = entries.filter { $0.position > own.position && ($0.signer != ownAdmission || late.contains($0.admission.rawValue)) }
                .map { ($0.position, .joined($0.admission)) }
            if let change = chain?.recoveryKeyChange, change.position > own.position, change.signer != ownAdmission {
                notices.append((change.position, .recoveryKeyChanged(by: change.signer, statement: change.statement)))
            }
        }
        let dismissed = Set(binding.dismissed ?? [])
        notices.removeAll { entry in
            switch entry.notice {
            case .joined(let statement), .recoveryKeyChanged(_, let statement): dismissed.contains(statement.rawValue)
            case .restoredFromOlderCopy, .ended, .declined: false
            }
        }
        // It caught up with everything up to that position.
        if let position = binding.restoredAt { notices.append((position, .restoredFromOlderCopy)) }
        return notices.enumerated().sorted { ($0.element.position, $0.offset) < ($1.element.position, $1.offset) }.map(\.element.notice)
    }
}

extension SyncTables {
    /// This database is an older copy. The person is told, until it is dismissed. A Remove that it still runs may have ended
    /// since, so nothing goes on with it.
    func noteRestoredCopy(_ binding: SyncBindingPayload) throws {
        var binding = binding
        binding.restoredAt = try SyncID(rawValue: binding.libraryID).flatMap { try memberList().chains[$0]?.tip } ?? 0
        try setState(.binding, binding.encoded())
        try deleteState(.removals)
    }
}
