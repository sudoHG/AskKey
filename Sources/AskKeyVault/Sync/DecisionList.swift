import AskKeyDevices
import Foundation
import GRDB

/// What the person can decide or work through, as far as its rows open (credential-sync spec → Local storage: a damaged
/// row hides only itself).
package struct SyncDecisionList<Element: Equatable & Sendable>: RandomAccessCollection, ExpressibleByArrayLiteral, Equatable, Sendable {
    package private(set) var elements: [Element]
    /// How many it leaves out, because a row that says what they are does not open.
    package private(set) var missingCount: Int

    package init(_ elements: [Element] = [], missingCount: Int = 0) { (self.elements, self.missingCount) = (elements, missingCount) }
    package init(arrayLiteral elements: Element...) { self.init(elements) }

    package var startIndex: Int { elements.startIndex }
    package var endIndex: Int { elements.endIndex }
    package subscript(position: Int) -> Element { elements[position] }

    mutating func addMissing() { missingCount += 1 }

    /// Adds what `read` makes, or counts it when a row that it needs does not open. Nil is nothing to list.
    mutating func add(_ tables: SyncTables, _ read: () throws -> Element?) throws {
        guard let element = try tables.ifReadable(read) else { return addMissing() }
        if let element { elements.append(element) }
    }
}

/// What comes before a decision, the first of them in this order.
package enum SyncDecisionWait: Equatable, Sendable {
    /// The change that a removed Mac made and that stands here, or another one held on the same credential: the person
    /// decides it first. `macName` is nil if this Mac never read what that Mac is called.
    case heldVersion(admission: SyncDigest, macName: String?)
    /// A name collision of the credential.
    case collision
    /// Another conflict on the credential.
    case conflict
    /// What this Mac still has to send, or CloudKit to confirm.
    case send
    /// The credential that a held branch belongs to, which has not arrived.
    case original
}

extension SyncTables {
    /// The withdrawn version of `record` that every other decision on it waits for, if it is undecided.
    func withdrawalWait(on record: SyncItemRecord) throws -> SyncDecisionWait? {
        guard let applied = try record.payload.applied?.version(), try isUndecidedHeld(applied) else { return nil }
        return .heldVersion(admission: applied.writerAdmission, macName: try memberList().name(of: applied.writerAdmission))
    }

    /// Why a decision on `record` that is not ready waits. What stops this Mac's next send as well comes before it.
    func decisionWait(on record: SyncItemRecord, besidesConflict: Bool) throws -> SyncDecisionWait {
        if let wait = try withdrawalWait(on: record) { return wait }
        if let held = try undecidedHeld(on: record.itemID).first?.version {
            return .heldVersion(admission: held.writerAdmission, macName: try memberList().name(of: held.writerAdmission))
        }
        if try !collisions(on: record.itemID).isEmpty { return .collision }
        return besidesConflict ? .conflict : .send
    }

    /// The version of the original `record` that a branch of it is decided against: this Mac's newest. Without a library, the
    /// deletion or the edit that a Discard queued stands for it too, by the base it was to be built on, because nothing
    /// builds it.
    func branchCounterpart(of record: SyncItemRecord) throws -> SyncVersionReference? {
        if let own = try ownVersion(record) { return SyncVersionReference(own) }
        guard try !isBound(), let pending = try pendingIntent(record.itemID)?.value,
              pending.action == .delete || pending.revision != nil else { return nil }
        return pending.base
    }

    /// Whether a Remove ended this admission, as Credentials to Change has it.
    func wasRemoved(_ admission: SyncDigest) throws -> Bool { try ifReadable { try exposure(admission)?.answer } ?? nil != nil }

    /// The name of this Mac's own content of the item; nil for a deletion, or where a row it needs does not open.
    func ownName(_ record: SyncItemRecord) throws -> String? {
        try ifReadable { try ownContent(record)?.name } ?? nil
    }
}

extension VaultStore {
    /// What the credential of `record` is called here, for a decision that itself names none: its own content's name, or
    /// else its row's.
    func syncName(_ tables: SyncTables, _ record: SyncItemRecord?) throws -> String? {
        guard let record else { return nil }
        if let name = try tables.ownName(record) { return name }
        guard let id = record.credentialID, let row = try CredentialRecord.fetchOne(tables.db, key: id) else { return nil }
        // A damaged credential row says so on its own page.
        return try? VaultCrypto.decrypt(authenticatedCredential(row).encryptedDisplayName, using: requireCredentialAuthenticationKey())
    }
}
