import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyVault

/// The two automatic purges of the Recycle Bin, a workspace load's and the one at launch and every hour (credential-sync
/// spec → Local storage → Purge): a member leaves both to its running coordinator, and every other Mac purges as it always
/// did. Synthetic values only.
final class SyncPurgeTests: SyncPermissionTestCase {
    /// Counts how often a purge asked for a fetch.
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var made = 0
        var count: Int { lock.withLock { made } }
        func note() { lock.withLock { made += 1 } }
    }

    private typealias Purge = (name: String, run: (Vault) throws -> [String])
    private let purges: [Purge] = [
        ("a workspace load", { try $0.purgeRecycledTextCredentials(olderThan: Date(), using: .allow) }),
        ("launch and every hour", { try $0.purgeExpiredRecycledCredentials() }),
    ]

    /// A credential recycled long ago.
    private func expired(_ library: SyncPermissionLibrary) throws -> String {
        let id = try library.create("SYNTHETIC-EXPIRED", .ask)
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try library.store.writeSyncTables { try $0.startRecycleClock(credentialID: id, at: Date(timeIntervalSince1970: 1_000_000_000)) }
        return id
    }

    private func bind(_ library: SyncPermissionLibrary, _ state: SyncBindingPayload.State?) throws {
        var binding = SyncBindingPayload(libraryID: library.libraryID)
        binding.state = state
        try library.store.writeSyncTables { try $0.setState(.binding, binding.encoded()) }
    }

    /// A Mac that never founded or joined a library, one that is founding or joining, and one whose membership has ended.
    func testAMacThatIsNoMemberPurgesAsBefore() throws {
        let states: [SyncBindingPayload.State?] = [nil, .joining, .left, .removed, .reset]
        for (name, purge) in purges {
            for state in states {
                let library = try makeLibrary(), requests = Requests(), message = "\(name), \(state?.rawValue ?? "no library")"
                library.vault.onSyncPurge { requests.note() }
                if state != nil { try bind(library, state) }
                let id = try expired(library)
                XCTAssertEqual(try purge(library.vault), [id], message)
                XCTAssertEqual(try library.vault.listRecycledTextCredentials(), [], message)
                XCTAssertEqual(try purge(library.vault), [], message)
                XCTAssertEqual(requests.count, 0, message)
            }
        }
    }

    /// The first payload had no state, and only a member stored it. One that no longer opens or reads may be a member's.
    func testAMemberPurgesOnlyAfterAFetch() throws {
        enum Binding: CaseIterable { case member, stateless, damaged, unreadable }
        for (name, purge) in purges {
            for binding in Binding.allCases {
                let library = try makeLibrary(), requests = Requests(), message = "\(name), \(binding)"
                let id = try expired(library)
                switch binding {
                case .member: try bind(library, .member)
                case .stateless: try bind(library, nil)
                case .damaged:
                    try bind(library, .member)
                    try library.store.db.write { try $0.execute(sql: #"UPDATE "sync_state" SET "sealed" = x'00'"#) }
                case .unreadable: try library.store.writeSyncTables { try $0.setState(.binding, Data([0])) }
                }
                XCTAssertEqual(try purge(library.vault), [], "\(message): without a running coordinator")
                library.vault.onSyncPurge { requests.note() }
                XCTAssertEqual(try purge(library.vault), [], message)
                XCTAssertEqual(requests.count, 1, message)
                XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id], message)
                // No coordinator runs over a binding that it cannot read.
                guard [.member, .stateless].contains(binding) else { continue }

                XCTAssertEqual(try library.vault.purgeExpiredRecycledCredentials(afterFetchUnder: library.fetchPermit), [id], message)
                XCTAssertEqual(try purge(library.vault), [], message)
                XCTAssertEqual(requests.count, 1, "\(message): nothing is due any more, so it asks for no fetch")
            }
        }
    }

    /// What the fetch's permit no longer covers purges nothing.
    func testAPurgeAfterAFetchNeedsItsPermit() throws {
        let library = try makeLibrary(), access = DeviceUpgradeAccess(enabled: true)
        let id = try expired(library)
        try bind(library, .member)
        let permit = SyncPermit(try access.permit(), libraryID: library.libraryID, userRecordName: "synthetic-account")
        access.invalidateAccount()
        XCTAssertThrowsError(try library.vault.purgeExpiredRecycledCredentials(afterFetchUnder: permit)) {
            XCTAssertEqual($0 as? SyncTransportError, .stalePermit)
        }
        XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [id])
        XCTAssertFalse(try library.vault.agentAccessPolicyState().isPaused, "the exclusive change ended")
    }
}
