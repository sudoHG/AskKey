import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What an agent can do with a credential, read through the Broker's authorization.
enum AgentView: Equatable {
    case allowed, approval, unavailable
}

/// A real temporary library in the management session, whose credentials the tests
/// bind to items as a founding or a merge would. Synthetic values only.
final class SyncPermissionLibrary {
    let library: AgentAccessPolicyLibrary
    let libraryID = SyncID.random()
    var vault: Vault { library.vault }
    var store: VaultStore { get throws { try library.store } }
    private var names: [String: String] = [:]

    init(approvals: BrokerApprovalStateMachine = .init(), now: @escaping () -> Date = Date.init) throws {
        library = try AgentAccessPolicyLibrary(approvals: approvals, now: now)
        try library.vault.beginManagementSession(using: .allow)
    }

    func close() throws { try library.close() }

    /// The permit of a fetch that has been applied.
    var fetchPermit: SyncPermit {
        get throws { SyncPermit(try DeviceUpgradeAccess(enabled: true).permit(), libraryID: libraryID, userRecordName: "synthetic-account") }
    }

    /// Creates a text credential named `name` and returns its ID.
    @discardableResult
    func create(_ name: String, _ permission: CredentialPermission) throws -> String {
        let id = try vault.createTextCredential(.init(name: name, value: "synthetic-\(name)", permission: permission),
                                                using: .allow).id
        names[id] = name
        return id
    }

    /// Binds each credential as founding does (`.local`) unless another binding is given.
    @discardableResult
    func bind(_ ids: [String], allowRemote: Bool = true,
              as binding: SyncPermissionTable.Binding = .local) throws -> [SyncPermissionChange] {
        try vault.initializeSyncPermissions(
            libraryID: libraryID, allowRemote: allowRemote,
            bindings: ids.map { SyncPermissionBinding(credentialID: $0, itemID: .random(), binding: binding) })
    }

    /// The permission the credential row holds, recycled or not.
    func row(_ id: String) throws -> CredentialPermission {
        let store = try store
        return try store.db.read { db in
            let record = try XCTUnwrap(try CredentialRecord.fetchOne(db, key: id))
            return try XCTUnwrap(CredentialPermission(rawValue: try store.authenticatedCredential(record).permission))
        }
    }

    func state(_ id: String) throws -> SyncPermissionState {
        try XCTUnwrap(try vault.syncPermissionState(credentialID: id))
    }

    /// What an agent sees, through the Broker's own read authorization.
    func agent(_ id: String) throws -> AgentView {
        let name = try XCTUnwrap(names[id])
        do {
            switch try vault.authorizeAgentCredential(named: name, operation: .read, caller: .init(name: "Codex")) {
            case .allowed: return .allowed
            case .requiresApproval: return .approval
            }
        } catch VaultError.credentialUnavailable {
            return .unavailable
        }
    }

    /// A remote version applying, as the apply core will do it: in one transaction,
    /// outside any management change.
    func applyRemote(_ id: String, _ permission: CredentialPermission, allowRemote: Bool = true) throws {
        let store = try store
        _ = try store.db.write { db in
            try store.updateSyncPermission(db, credentialID: id) {
                $0.applyVersion(permission: permission, allowRemote: allowRemote)
            }
        }
    }

    /// The sync_records rows the library holds.
    func boundRecords() throws -> [SyncBoundRecord] {
        try store.readSyncTables { try $0.boundRecords() }
    }

    /// Submits a pending agent read approval for the credential.
    func pendingApproval(_ id: String, _ operationID: String) throws -> BrokerApprovalTicket {
        try vault.approvalRequests.submit(.init(operationID: operationID, credentialID: id, targetID: id,
                                                operation: .read, payloadDigest: String(repeating: "a", count: 64)),
                                          trustedCredentialDeadline: .none)
    }

    func status(_ ticket: BrokerApprovalTicket) throws -> BrokerRequestState {
        try vault.approvalRequests.status(requestID: ticket.requestID, capability: ticket.capability)
    }
}

/// The reasons a management authenticator was asked to confirm.
final class AuthenticationReasons: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var values: [String] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ reason: String) { lock.lock(); storage.append(reason); lock.unlock() }
}

/// Closes every library a test made.
class SyncPermissionTestCase: XCTestCase {
    private var libraries: [SyncPermissionLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    func makeLibrary(approvals: BrokerApprovalStateMachine = .init(),
                     now: @escaping () -> Date = Date.init) throws -> SyncPermissionLibrary {
        let library = try SyncPermissionLibrary(approvals: approvals, now: now)
        libraries.append(library)
        return library
    }

    func assertRefused(_ action: @autoclosure () throws -> Void, _ name: String,
                       as expected: VaultError = .credentialSyncDecisionPending,
                       file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), name, file: file, line: line) { error in
            XCTAssertEqual(String(describing: error), String(describing: expected), name, file: file, line: line)
        }
    }
}

extension Vault {
    /// Freezes or thaws as the coordinator does, for the tests that need a frozen Mac and not why it is.
    @discardableResult
    func setSyncFreeze(_ frozen: Bool, libraryID: SyncID) throws -> [SyncPermissionChange] {
        let permit = SyncPermit(try DeviceUpgradeAccess(enabled: true).permit(), libraryID: libraryID, userRecordName: "synthetic-account")
        return try setSyncFreeze(frozen ? .differs : nil, under: permit)
    }
}
