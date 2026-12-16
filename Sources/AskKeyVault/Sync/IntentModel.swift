import AskKeyDevices
import Foundation
import GRDB

/// Use Allow from other Macs as a local change reads it, inside its exclusive change and before its
/// transaction (credential-sync spec → Permissions, the table). It fixes the permission the change
/// publishes. Only a value that reads on is on: `unread`, and a missing, refused or other-library
/// value, publish what the setting off publishes.
package struct SyncCapture: Equatable, Sendable {
    package let allowRemote: Bool

    package init(allowRemote: Bool) {
        self.allowRemote = allowRemote
    }

    /// A writer that did not read the setting publishes as the setting off does.
    package static let unread = SyncCapture(allowRemote: false)
}

/// A version an intent builds on: its digest and vector (credential-sync spec → Sending → Intents).
package struct SyncVersionReference: Codable, Equatable, Sendable {
    package struct Entry: Codable, Equatable, Sendable {
        package let device: Data
        package let counter: UInt64
    }

    package let digest: Data
    package let entries: [Entry]

    init(_ version: SyncItemVersion) {
        self.init(digest: version.digest, vector: version.vector)
    }

    /// A base no single version has, such as the pointwise maximum a resolution builds on, named by the
    /// digest of the version it most recently took in.
    init(digest: SyncDigest, vector: SyncVersionVector) {
        self.digest = digest.rawValue
        entries = vector.entries.map { Entry(device: $0.device.rawValue, counter: $0.counter) }
    }

    package func vector() throws -> SyncVersionVector {
        var counters: [DeviceID: UInt64] = [:]
        for entry in entries {
            guard let device = DeviceID(rawValue: entry.device), counters[device] == nil else {
                throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
            }
            counters[device] = entry.counter
        }
        guard let vector = try? SyncVersionVector(counters) else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        return vector
    }
}

/// An item's pending intent (credential-sync spec → Sending → Intents): what this Mac changed locally and
/// has not built yet. It has no counter; building gives it one, signs it and clears it. Intents are
/// captured in the transaction that writes the change, never diffed from `sync_records`, so a purge
/// keeps its item and a restriction reason is never mistaken for a local change.
package struct SyncIntent: Codable, Equatable, Sendable {
    package enum Action: UInt8, Codable, Sendable {
        /// The item was never published here: it has no base, and a delete before it is built cancels it.
        case create = 1
        case update = 2
        /// The credential was deleted here for good: it builds a tombstone.
        case delete = 3
    }

    package let itemID: Data
    /// `SyncItemKind`: a credential or a group.
    package let kind: UInt8
    package let credentialID: String?
    /// The version this intent replaces, kept by every later change; nil for a create.
    package var base: SyncVersionReference?
    package var action: Action
    /// The credential or group object as of the latest local content change, expiry included, or
    /// nil when only the permission or recycle state changed. Its permission and deleted time are
    /// replaced by the intent's own at build. Incoming restrictions change the row, never this.
    package var revision: Data?
    /// What the intent publishes, by the permission table at the change; nil for a group.
    package var permission: CredentialPermission?
    /// The local recycle time this Mac publishes; nil when not recycled.
    package var recycledAt: String?
    /// A resolution's two version digests in ascending byte order (credential-sync spec → Conflicts →
    /// Resolution plans): its base is the pointwise maximum of both sides. Nil for any other intent.
    package var resolves: [Data]?
    /// Set when a hold's or collision's decision wrote this intent's content (`HeldModel.swift`), so a later
    /// decision never takes that content for a local edit. Nil for a local change, which every content edit
    /// makes this intent again.
    package var decision: SyncIntentDecision?
    /// The person chose `permission` (a Hide, an unhide or a toggle), as opposed to its following a change of
    /// content or recycle state. Only a choice is the person's to keep over a version a decision or a covering
    /// version brings (`HeldDecisionStore.swift`, `HeldCovered.swift`).
    package var choosesPermission: Bool?

    package var item: SyncID {
        get throws {
            guard let id = SyncID(rawValue: itemID) else { throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue) }
            return id
        }
    }

    package var itemKind: SyncItemKind {
        get throws {
            guard let kind = SyncItemKind(rawValue: kind), kind != .branch else {
                throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
            }
            return kind
        }
    }
}

/// What a decision wrote into an intent, kept apart from the person's own change: the held version it decided,
/// and the person's waiting change of the permission or recycle state it folded in, which stays theirs.
package struct SyncIntentDecision: Codable, Equatable, Sendable {
    package let held: Data
    package var permission: CredentialPermission?
    package var recycledAt: String?

    package init(held: Data, permission: CredentialPermission? = nil, recycledAt: String? = nil) {
        self.held = held
        self.permission = permission
        self.recycledAt = recycledAt
    }
}

/// A version this Mac built and signed, awaiting confirmation that CloudKit saved it (credential-sync spec
/// → Local storage, `sync_outbound`). An item has at most one.
package struct SyncBuiltVersion: Codable, Equatable, Sendable {
    package let bytes: Data
    /// The newest epoch at build, the wrap epoch the send seals it under.
    package let epoch: UInt32
    /// A restriction-only version: its intent stays, and moves its base to it once it is confirmed.
    package let restrictionOnly: Bool
    /// What its send met on the server and waits on, if anything (`HeldWaiting.swift`).
    package var waiting: SyncSendWait? = nil
    /// The decision mark of the intent it was built from, if any.
    package var decision: SyncIntentDecision? = nil
    /// Built from a change of only the permission or recycle state, its content its base's: recovered, it is that
    /// change again, never content of its own (`HeldDiscard.swift`).
    package var withoutRevision: Bool? = nil
    /// Whether the intent it was built from chose its permission.
    package var choosesPermission: Bool? = nil

    package func version() throws -> SyncItemVersion {
        guard let version = try? SyncItemVersion(bytes: bytes) else {
            throw SyncStorageError.rowRefused(table: SyncTable.outbound.rawValue)
        }
        return version
    }
}

/// The `binding` row of `sync_state` as capture reads it: a Mac is in a library while its binding is
/// stored. The coordinator tasks own the binding and its other fields (bound user record name, own
/// admission and head ID, state, chosen branch, freeze reason) and add them as optional fields, so a
/// binding stored with this payload reads unchanged.
package struct SyncBindingPayload: Codable, Equatable, Sendable {
    package let libraryID: Data

    package init(libraryID: SyncID) {
        self.libraryID = libraryID.rawValue
    }

    package init(encoded: Data) throws {
        self = try PropertyListDecoder().decode(Self.self, from: encoded)
    }

    package func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(self)
    }
}

extension VaultStore {
    /// Stores the library binding in the caller's transaction, the one that binds the library's
    /// credentials, so every local change from that commit on records its intent. A binding to this
    /// library already stored is kept as it is; one to another library, or one this reader cannot
    /// read, is refused.
    func storeSyncBinding(_ db: Database, libraryID: SyncID) throws {
        guard let tables = try syncTables(in: db) else { throw SyncStorageError.unavailable }
        guard let stored = try tables.state(.binding) else {
            try tables.setState(.binding, SyncBindingPayload(libraryID: libraryID).encoded())
            return
        }
        guard (try? SyncBindingPayload(encoded: stored))?.libraryID == libraryID.rawValue else {
            throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue)
        }
    }
}

extension SyncTables {
    /// Whether this Mac founded or joined a library: only then does a local change record an intent.
    func isBound() throws -> Bool {
        try state(.binding) != nil
    }

    /// The library of the stored binding; nil when none is stored, or when its payload is not one this
    /// reader knows, which leaves Use Allow from other Macs reading off.
    package func boundLibraryID() throws -> SyncID? {
        guard let payload = try state(.binding),
              let binding = try? SyncBindingPayload(encoded: payload) else { return nil }
        return SyncID(rawValue: binding.libraryID)
    }
}
