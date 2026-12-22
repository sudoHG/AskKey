import AskKeyDevices
import Foundation
import GRDB

/// The sealed payload of a `sync_outbound` row (credential-sync spec → Local storage): one send, named by
/// its record. An item has at most one pending intent and one built version awaiting confirmation. Each
/// kind of send is an optional field, added by the task that writes it, so a row of a kind this reader
/// does not know reads as neither of these.
package struct SyncOutboundPayload: Codable, Equatable, Sendable {
    package var intent: SyncIntent?
    package var built: SyncBuiltVersion?
    /// A resolution plan's remaining steps (`ResolutionPlan.swift`).
    package var plan: SyncResolutionPlan?
    /// The branch a Keep turns this Mac's waiting change into (`HeldModel.swift`).
    package var held: SyncHeldPlan?
    /// A statement on its way to the server, under its own record name (`ChainStorage.swift`).
    package var append: SyncPendingAppend?

    init(intent: SyncIntent? = nil, built: SyncBuiltVersion? = nil, plan: SyncResolutionPlan? = nil,
         held: SyncHeldPlan? = nil, append: SyncPendingAppend? = nil) {
        self.intent = intent
        self.built = built
        self.plan = plan
        self.held = held
        self.append = append
    }

    init(encoded: Data) throws {
        guard let payload = try? PropertyListDecoder().decode(Self.self, from: encoded) else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        self = payload
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
}

/// An outbound row with its queue position.
struct SyncQueued<Value> {
    let sequence: Int64
    var value: Value
}

extension SyncTables {
    /// The item's pending intent, if any.
    func pendingIntent(_ itemID: SyncID) throws -> SyncQueued<SyncIntent>? {
        try outbound(itemID).compactMap { row in row.value.intent.map { SyncQueued(sequence: row.sequence, value: $0) } }
            .first
    }

    /// The item's version built here and awaiting confirmation, if any.
    func builtVersion(_ itemID: SyncID) throws -> SyncQueued<SyncBuiltVersion>? {
        try outbound(itemID).compactMap { row in row.value.built.map { SyncQueued(sequence: row.sequence, value: $0) } }
            .first
    }

    /// Every pending intent, in queue order.
    func pendingIntents() throws -> [SyncQueued<SyncIntent>] {
        try outboundRows().compactMap { row in row.value.intent.map { SyncQueued(sequence: row.sequence, value: $0) } }
    }

    /// Every built version awaiting confirmation, in queue order.
    func builtVersions() throws -> [SyncQueued<SyncBuiltVersion>] {
        try outboundRows().compactMap { row in row.value.built.map { SyncQueued(sequence: row.sequence, value: $0) } }
    }

    /// Replaces the item's intent in its queue position, or queues it.
    func saveIntent(_ intent: SyncIntent) throws {
        let name = SyncRecordName.item(try intent.item).text
        if let existing = try pendingIntent(try intent.item) {
            try save(.outbound, [existing.sequence, name], payload: SyncOutboundPayload(intent: intent).encoded())
        } else {
            try append(.outbound, [name], payload: SyncOutboundPayload(intent: intent).encoded())
        }
    }

    /// Queues a built version; the item must have none awaiting confirmation.
    func saveBuilt(_ built: SyncBuiltVersion, itemID: SyncID) throws {
        guard try builtVersion(itemID) == nil else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
        try append(.outbound, [SyncRecordName.item(itemID).text], payload: SyncOutboundPayload(built: built).encoded())
    }

    func deleteOutbound(sequence: Int64) throws {
        try delete(.outbound, where: ["sequence": sequence])
    }

    func outbound(_ itemID: SyncID) throws -> [SyncQueued<SyncOutboundPayload>] {
        try rows(.outbound, where: ["record_name": SyncRecordName.item(itemID).text]).map(Self.queued)
    }

    /// Every item's rows, in queue order. One that does not open stops only its own item, whose own reads refuse it
    /// (#467 Astra R1-4).
    func outboundRows() throws -> [SyncQueued<SyncOutboundPayload>] { try scannedOutbound().rows }

    /// The items with an outbound row that does not open, which a build takes up so that each fails alone.
    func refusedOutboundItems() throws -> [SyncID] { try scannedOutbound().refused }

    private func scannedOutbound() throws -> (rows: [SyncQueued<SyncOutboundPayload>], refused: [SyncID]) {
        var rows: [SyncQueued<SyncOutboundPayload>] = []
        var refused: [SyncID] = []
        for scanned in try scannedRows(.outbound) {
            guard case .string(let name) = scanned.columns[1].storage,
                  case .item(let itemID)? = SyncRecordName(text: name) else { continue }
            if let row = scanned.opened, let queued = try? Self.queued(row) {
                rows.append(queued)
            } else {
                refused.append(itemID)
            }
        }
        return (rows, refused)
    }

    private static func queued(_ row: SyncStoredRow) throws -> SyncQueued<SyncOutboundPayload> {
        guard case .int64(let sequence) = row.columns[0].storage else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        return SyncQueued(sequence: sequence, value: try SyncOutboundPayload(encoded: row.payload))
    }
}
