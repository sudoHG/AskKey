import AskKeyDevices
import Foundation

/// The Macs that a library's chain admitted, as this Mac last read it (credential-sync spec → Local storage): one entry
/// for each Found or Add, by that statement's digest. What a Mac wrote names no more than its device and its admission,
/// and a conflict, a held version or an entry of Credentials to Change outlives the chain. So does this list: the end of
/// a binding, an identity reset and a new binding all leave it.
package struct SyncMemberList: Equatable, Sendable {
    package struct Entry: Equatable, Sendable {
        package enum Departure: Equatable, Sendable {
            /// A Remove, by the admission that signed it.
            case removed(by: SyncDigest)
            case left
        }

        package let library: SyncID
        /// The digest of its Found or Add.
        package let admission: SyncDigest
        package let device: DeviceID
        package let name: String
        package let admittedAt: Date
        /// Where the Found or Add stands in its chain.
        package let position: UInt32
        /// The member that admitted it, by its own admission; nil for the founder.
        package let signer: SyncDigest?
        /// Nil if it was still a member when this Mac last read the chain.
        package var departure: Departure?
        /// False while it is only on a branch that this Mac does not follow. Its departure is then the one of that branch.
        package var isOnPath: Bool
    }

    /// By library, and in each by the position of the admission.
    package private(set) var entries: [Entry]

    package init(_ entries: [Entry] = []) { self.entries = entries.sorted(by: Self.precedes) }

    /// What the Mac with this admission is called.
    package func name(of admission: SyncDigest) -> String? { entries.first { $0.admission == admission }?.name }

    /// Takes what a pass has read of `library`, which is all that this Mac knows of its chain. An entry that it did not read
    /// is on no path any more.
    mutating func take(_ read: [Entry], of library: SyncID) {
        var known = Dictionary(entries.map { ($0.admission, $0) }) { first, _ in first }
        for (admission, entry) in known where entry.library == library { known[admission]?.isOnPath = false }
        for entry in read { known[entry.admission] = entry }
        entries = known.values.sorted(by: Self.precedes)
    }

    private static func precedes(_ one: Entry, _ other: Entry) -> Bool {
        (one.library, one.position, one.admission) < (other.library, other.position, other.admission)
    }
}

extension SyncMemberList {
    /// Every Mac that `chain` admits, or that `stored` does: what earlier passes admitted also holds the branch that this
    /// Mac followed before a choice at a fork. A statement below a branch not followed is not verified, so it says nothing.
    package static func entries(of chain: SyncChain, stored: [SyncStatement]) -> [Entry] {
        let path = Set(chain.path.map(\.digest))
        let known = Dictionary(chain.admitted.values.map { ($0.digest, $0) } + stored.map { ($0.digest, $0) }) { first, _ in first }
        var departures: [SyncDigest: Entry.Departure] = [:]
        for statement in known.values where !path.contains(statement.digest) {
            switch statement.body {
            case .remove(let target, _, _, _, _): departures[target] = .removed(by: statement.signer)
            case .leave: departures[statement.signer] = .left
            case .found, .add, .rotate, .recovery: break
            }
        }
        return known.values.compactMap { statement in
            guard let member = statement.body.admitted else { return nil }
            let isOnPath = path.contains(statement.digest)
            var departure = departures[statement.digest]
            if isOnPath {
                departure = switch chain.state.admission(statement.digest)?.departure?.cause {
                case .removed(let signer, _): .removed(by: signer)
                case .left: .left
                case nil: nil
                }
            }
            return Entry(library: statement.libraryID, admission: statement.digest, device: member.card.deviceID, name: member.displayName,
                         admittedAt: statement.createdAt, position: statement.position,
                         signer: statement.kind == .found ? nil : statement.signer, departure: departure, isOnPath: isOnPath)
        }
    }
}

extension SyncTables {
    /// A row that does not open says nothing, so that it fails no list and no pass. The next pass writes it anew.
    func memberList() throws -> SyncMemberList {
        try (ifReadable { try state(.members) } ?? nil).flatMap { try? SyncMemberList(encoded: $0) } ?? SyncMemberList()
    }

    /// Merges what a pass has read of `library`; nothing changes without it.
    func saveMembers(_ read: [SyncMemberList.Entry], of library: SyncID) throws {
        guard !read.isEmpty else { return }
        let stored = try memberList()
        var list = stored
        list.take(read, of: library)
        if list != stored { try setState(.members, list.encoded()) }
    }
}

extension Vault {
    package func syncMemberList() throws -> SyncMemberList { try store.readSyncTables { try $0.memberList() } }
}

/// The row's payload. What later tasks add is optional, so that a row from before them still reads.
private struct SyncMembersPayload: Codable {
    struct Entry: Codable {
        let library: Data
        let admission: Data
        let device: Data
        let name: String
        let admittedAt: Date
        let position: UInt32
        let signer: Data?
        let departed: Bool
        /// Nil for a Leave.
        let removedBy: Data?
        let isOnPath: Bool
    }

    let entries: [Entry]
}

private extension SyncMemberList {
    init(encoded: Data) throws {
        self.init(try PropertyListDecoder().decode(SyncMembersPayload.self, from: encoded).entries.map(Entry.init))
    }

    func encoded() throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(SyncMembersPayload(entries: entries.map { entry in
            var removedBy: Data?
            if case .removed(let signer)? = entry.departure { removedBy = signer.rawValue }
            return .init(library: entry.library.rawValue, admission: entry.admission.rawValue, device: entry.device.rawValue,
                         name: entry.name, admittedAt: entry.admittedAt, position: entry.position, signer: entry.signer?.rawValue,
                         departed: entry.departure != nil, removedBy: removedBy, isOnPath: entry.isOnPath)
        }))
    }
}

private extension SyncMemberList.Entry {
    init(_ stored: SyncMembersPayload.Entry) throws {
        func digest(_ raw: Data?) throws -> SyncDigest? {
            try raw.map {
                guard let digest = SyncDigest(rawValue: $0) else { throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue) }
                return digest
            }
        }
        guard let library = SyncID(rawValue: stored.library), let device = DeviceID(rawValue: stored.device),
              let admission = try digest(stored.admission) else { throw SyncStorageError.rowRefused(table: SyncTable.state.rawValue) }
        (self.library, self.admission, self.device, name) = (library, admission, device, stored.name)
        (admittedAt, position, signer) = (stored.admittedAt, stored.position, try digest(stored.signer))
        departure = stored.departed ? try digest(stored.removedBy).map { .removed(by: $0) } ?? .left : nil
        isOnPath = stored.isOnPath
    }
}
