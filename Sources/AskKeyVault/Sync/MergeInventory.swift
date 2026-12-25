import AskKeyDevices
import CryptoKit
import Foundation
import GRDB

/// One item record of a library that this Mac joins or restores: its newest copy that opened and verified.
package struct SyncMergeRecord: Equatable, Sendable {
    package let row: SyncStagedRow
    package let itemID: SyncID
    package let kind: SyncItemKind
    package let digest: SyncDigest
    package let verdict: SyncEligibility.Verdict

    package init(row: SyncStagedRow, itemID: SyncID, kind: SyncItemKind, digest: SyncDigest, verdict: SyncEligibility.Verdict) {
        self.row = row
        self.itemID = itemID
        self.kind = kind
        self.digest = digest
        self.verdict = verdict
    }

    var name: String { SyncRecordName.item(itemID).text }
}

/// A library as one complete scan found it, for a merge or a restore, for what the person sees or its commit. The records
/// stay staged. The Vault opens one at a time.
package struct SyncLibraryInventory: Sendable {
    package let libraryID: SyncID
    /// The chain's tip when the records were judged.
    package let tip: SyncDigest
    /// What judged the records, with the leavers' final heads in it.
    package let eligibility: SyncEligibility
    /// By ascending record name, the order in which names are given out.
    package let records: [SyncMergeRecord]
    /// How many item records only an update opens. They have no digest and no verdict.
    package let newerRecords: Int
    /// Opens one staged record. It runs inside a transaction of the Vault, so it never calls the Vault.
    private let open: @Sendable (SyncStagedRecord) throws -> SyncInboundItem

    package init(libraryID: SyncID, tip: SyncDigest, eligibility: SyncEligibility, records: [SyncMergeRecord], newerRecords: Int,
                 open: @escaping @Sendable (SyncStagedRecord) throws -> SyncInboundItem) {
        self.libraryID = libraryID
        self.tip = tip
        self.eligibility = eligibility
        self.records = records.sorted { $0.name < $1.name }
        self.newerRecords = newerRecords
        self.open = open
    }

    /// The remote digest: the tip, how many records only an update opens and, for each other one, its name, digest and
    /// verdict. A final head that arrives changes the verdict and no digest.
    var digest: Data {
        var hasher = SHA256()
        hasher.update(data: SyncLabel.v1("merge library") + libraryID.rawValue + tip.rawValue)
        withUnsafeBytes(of: UInt64(newerRecords).bigEndian) { hasher.update(bufferPointer: $0) }
        for record in records {
            let verdict: UInt8 = switch record.verdict {
            case .eligible: 1
            case .staged: 2
            case .held: 3
            case .setAside: 4
            }
            hasher.update(data: Data(record.name.utf8) + record.digest.rawValue + [verdict])
        }
        return Data(hasher.finalize())
    }

    /// The record's version, checked again as Receiving checks every arrival. No row, or another version than the scan
    /// judged, means that the stage has changed since.
    func item(_ record: SyncMergeRecord, _ tables: SyncTables) throws -> SyncInboundItem {
        guard let staged = try tables.ifReadable({ try tables.stagedRecord(record.row) }) else { throw SyncMergeError.changed }
        let item = try open(staged), version = item.version
        guard version.digest == record.digest, version.itemID == record.itemID, version.kind == record.kind,
              eligibility.verdict(for: version, wrapEpoch: item.wrapEpoch) == record.verdict else { throw SyncMergeError.changed }
        return item
    }
}

/// The library that this Mac joins (credential-sync spec → Joining and the merge plan).
package struct SyncMergeInventory: Sendable {
    /// The binding that joins (`SyncBindingPayload.id`).
    package let binding: Data
    package let ownDevice: DeviceID
    /// The name of this Mac, as its own Add has it.
    package let ownName: String
    package let library: SyncLibraryInventory

    package init(binding: Data, libraryID: SyncID, tip: SyncDigest, ownDevice: DeviceID, ownName: String,
                 eligibility: SyncEligibility, records: [SyncMergeRecord], newerRecords: Int,
                 open: @escaping @Sendable (SyncStagedRecord) throws -> SyncInboundItem) {
        self.binding = binding
        self.ownDevice = ownDevice
        self.ownName = ownName
        library = SyncLibraryInventory(libraryID: libraryID, tip: tip, eligibility: eligibility, records: records,
                                       newerRecords: newerRecords, open: open)
    }

    package var libraryID: SyncID { library.libraryID }
    package var tip: SyncDigest { library.tip }
    package var eligibility: SyncEligibility { library.eligibility }
    package var records: [SyncMergeRecord] { library.records }
    package var newerRecords: Int { library.newerRecords }
    var digest: Data { library.digest }
    func item(_ record: SyncMergeRecord, _ tables: SyncTables) throws -> SyncInboundItem { try library.item(record, tables) }
}

package enum SyncMergeError: Error, Equatable, Sendable {
    /// The library or what is here has changed since the plan. Nothing was written: plan again and ask again.
    case changed
    /// No binding with this ID waits to merge: another one stands, it has ended, it is frozen, this Mac's Add is not on the
    /// chain, or the person has cancelled.
    case refused
    /// A record did not come out as the plan has it.
    case unexpected(SyncApplyOutcome)
}

/// What a plan was made of. Equal digests give the same plan, except for the decisions that end, which only become fewer
/// until then. So only these are stored (`SyncStateKey.pendingPlan`).
package struct SyncMergeDigests: Codable, Equatable, Sendable {
    package let remote: Data
    package let local: Data

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
}

extension BackupSnapshot.Credential {
    /// A digest of what ADR 0012 compares for identical credentials, so that a plan keeps no value. Two are identical when
    /// it is equal: a value to the byte, because the library's takes the place of this Mac's, and any other text as Swift
    /// compares strings.
    var mergeDigest: Data {
        var hasher = SHA256()
        func add(_ data: Data) {
            withUnsafeBytes(of: UInt64(data.count).bigEndian) { hasher.update(bufferPointer: $0) }
            hasher.update(data: data)
        }
        func add(_ text: String) { add(Data(text.precomposedStringWithCanonicalMapping.utf8)) }
        add("\(components.count)")
        for component in components {
            add(component.name)
            switch component.value {
            case .text(let value): add(Data([1])); add(Data(value.utf8))
            case .file(let filename, let bytes): add(Data([2])); add(filename); add(bytes)
            }
            switch component.delivery {
            case .none: add(Data([0]))
            case .environmentVariable(let name): add(Data([1])); add(name)
            case .temporaryFile(let name): add(Data([2])); add(name)
            }
        }
        add(usageInstructions)
        add(privateNotes)
        return Data(hasher.finalize())
    }
}
