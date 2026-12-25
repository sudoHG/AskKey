import AskKeyDevices
import Foundation
import GRDB

/// The waiting state of a send (credential-sync spec → Transport seam: "If the server's record is held or set
/// aside, our send waits and is shown with it until the person decides"; Holds). When a send of a version built
/// here meets a server record that Receiving holds or sets aside, the version stays built and waits on that
/// record: it is not sent again until the hold is decided or covered, or the person chooses Ignore…. Keep and
/// Discard take the waiting change over (a branch, or the covering version), so it never waits for nothing. A
/// pending intent of an item with an undecided hold waits too: it builds only restriction-only versions, never
/// over a withdrawn version, and no branch, until the hold is decided.
extension Vault {
    /// Records that the send of the item's built version `digest` met `wait` on the server. Returns false, and
    /// records nothing, when no such version awaits confirmation or what it met no longer holds it back, so the
    /// send goes on as usual.
    @discardableResult
    package func waitSyncSend(itemID: SyncID, digest: SyncDigest, on wait: SyncSendWait) throws -> Bool {
        try store.writeSyncTables { tables in
            guard let queued = try tables.builtVersion(itemID), try queued.value.version().digest == digest,
                  try tables.holdsBack(wait, itemID: itemID) else { return false }
            var built = queued.value
            built.waiting = wait
            try tables.saveOutbound(SyncOutboundPayload(built: built), itemID, at: queued.sequence)
            return true
        }
    }

    /// The versions built here that a send may carry now, in queue order: awaiting confirmation, not refused by CloudKit
    /// alone, not superseded by a restriction, and not held back by what the server has under their name
    /// (`SyncTables.mayBeSent`).
    package func syncSendsDue() throws -> [SyncBuiltVersion] {
        try store.readSyncTables { tables in
            let failing = try tables.applyFailures()
            return try tables.builtVersions().map(\.value).filter { try tables.mayBeSent($0, $0.version(), failing: failing) }
        }
    }

    /// Newer-format holds whose format this reader now understands, after an update, are offered again (#455
    /// Fable R2-2): each is classified as any arrival, its held row goes once it is processed, and an intent the
    /// hold stopped builds again. The receiver calls it after a fetch, as it retries collisions.
    @discardableResult
    package func retrySyncNewerFormats(context: SyncApplyContext) throws -> [SyncApplyOutcome] {
        let understood = try store.readSyncTables { tables in
            try tables.heldRows(reason: .newerFormat).compactMap { row -> SyncInboundItem? in
                guard !row.arrival.decided else { return nil }
                let item = try row.item
                return item.version.meaning == .newerContent ? nil : item
            }
        }
        var local = context
        local.isLocalReoffer = true
        let outcomes = try applySyncItems(understood, context: local)
        // One that now fails to verify or validate is set aside, with its system fields, so Ignore… applies to it.
        let refused = zip(understood, outcomes).filter { $0.1 == .setAside }.map(\.0)
        if !refused.isEmpty {
            try context.permit.checked {
                try store.writeSyncTables { tables in
                    for item in refused {
                        guard try tables.heldReason(itemID: item.version.itemID, digest: item.version.digest) == .newerFormat
                        else { continue }
                        try tables.deleteHeld(itemID: item.version.itemID, digest: item.version.digest)
                        // An existing marker for the same record keeps its Ignore (R4 Fable R1-9 = Astra R1-6). One for another
                        // record stays as it is: that one came under the name later (#467 Astra R1-6 = Fable R1-4).
                        let marker = SyncSetAsideRecord(recordName: SyncRecordName.item(item.version.itemID).text, systemFields: item.systemFields)
                        let later = try tables.ifReadable { try tables.setAsideRecord(marker.recordName) } ?? nil
                        if later == nil || later?.systemFields == marker.systemFields { try tables.mergeSetAside(marker) }
                    }
                }
            }
        }
        return outcomes
    }
}

extension SyncTables {
    /// Whether a send may carry this version of the item now. A save would replace the record under the item's name, so
    /// it waits while this Mac has not taken that record in: one set aside that the person has not ignored, one held and
    /// not decided, one whose apply keeps failing, and one that stays staged by rule, such as a newer format's. Once a
    /// restriction or a deletion is recorded over it, it never goes again.
    func mayBeSent(_ built: SyncBuiltVersion, _ version: SyncItemVersion, failing: [String: Int]) throws -> Bool {
        let itemID = version.itemID, name = SyncRecordName.item(itemID).text
        if try built.refused == true || failing[name] != nil || hasStaged(name) || isSuperseded(built, version) { return false }
        if try holdsBack(.setAside(recordName: name), itemID: itemID) { return false }
        return try built.waiting.map { try !holdsBack($0, itemID: itemID) } ?? true
    }

    /// Whether what a send met still holds it back: an undecided held version of the item, or a set-aside record
    /// the person has not ignored. A held version whose row does not open is not decided.
    func holdsBack(_ wait: SyncSendWait, itemID: SyncID) throws -> Bool {
        switch wait {
        case .held(let raw):
            guard let digest = SyncDigest(rawValue: raw), try heldReason(itemID: itemID, digest: digest) != nil else {
                return false
            }
            return try ifReadable { try heldRow(itemID: itemID, digest: digest)?.arrival.decided } != true
        case .setAside(let name):
            guard let record = try setAsideRecord(name) else { return false }
            return !record.ignored
        }
    }
}
