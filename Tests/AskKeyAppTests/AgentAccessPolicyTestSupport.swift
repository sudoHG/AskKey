import CryptoKit
import Foundation
import AskKeyBroker
import AskKeyTestSupport
@testable import AskKeyAppKit
@testable import AskKeyVault

final class AgentAccessPolicyTestLibrary {
    let directory: URL
    let keys = AppPolicyMemoryStore()
    let vault: Vault
    var store: VaultStore { get throws { try vault.store } }

    init(approvalRequests: BrokerApprovalStateMachine = BrokerApprovalStateMachine(), now: @escaping () -> Date = Date.init) throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("AskKeyAppPolicy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        vault = Vault(paths: .init(directory: directory.appendingPathComponent("library")), keyStore: keys, approvalRequests: approvalRequests,
                      fileDeliveryManager: try FileDeliveryManager(rootURL: directory.appendingPathComponent("deliveries")), now: now)
        try vault.unlock()
    }

    func reopen() throws {
        try vault.unlock()
    }

    var operations: AgentAccessPolicyOperations {
        .init(
            load: { try self.vault.agentAccessPolicyState() },
            setReadAuthentication: { enabled, authenticator in
                try self.vault.updateReadApprovalAuthentication(enabled, using: authenticator)
                return try self.vault.agentAccessPolicyState()
            },
            setTimedAllowance: { enabled, minutes in
                try self.vault.updateTimedAllowance(enabled: enabled, minutes: minutes)
                return try self.vault.agentAccessPolicyState()
            },
            setEndTimedAllowancesOnLock: { enabled, authenticator in
                try self.vault.updateEndTimedAllowancesOnLock(enabled, using: authenticator)
                return try self.vault.agentAccessPolicyState()
            },
            isPaused: { try self.vault.isAgentAccessPaused() },
            validateOwnership: { try self.vault.validateAgentAccessPolicyOwnership() }
        )
    }

    func close() throws {
        vault.cleanupRuntimeFileDeliveries()
        if let store = try? store { try store.close() }
        try FileManager.default.removeItem(at: directory)
    }
}

extension Vault {
    convenience init(
        store: VaultStore,
        key: SymmetricKey? = nil,
        now: @escaping () -> Date = Date.init,
        approvalRequests: BrokerApprovalStateMachine = BrokerApprovalStateMachine(),
        fileDeliveryManager: FileDeliveryManager? = nil
    ) {
        let keys = AppPolicyMemoryStore()
        keys.appKey = key.map(VaultCrypto.keyToData)
        keys.policy = key.flatMap { try? AgentAccessPolicyAuthentication.seal(.defaults, using: $0) }
        self.init(store: store, key: key, policyStore: keys, now: now,
                  approvalRequests: approvalRequests, fileDeliveryManager: fileDeliveryManager)
    }
}

/// Isolates ordinary presentation tests from the shared runtime and UserDefaults.
final class AgentAccessPolicyTestState {
    var state = AgentAccessPolicyState(policy: .defaults, needsRecovery: false)

    var operations: AgentAccessPolicyOperations {
        .init(
            load: { self.state },
            setReadAuthentication: { enabled, _ in
                var policy = self.state.policy
                policy.readApprovalAuthentication = enabled
                self.state = .init(policy: policy, needsRecovery: false)
                return self.state
            },
            setTimedAllowance: { enabled, minutes in
                var policy = self.state.policy
                policy.timedAllowanceEnabled = enabled
                policy.timedAllowanceMinutes = minutes
                try policy.validate()
                self.state = .init(policy: policy, needsRecovery: false)
                return self.state
            },
            setEndTimedAllowancesOnLock: { enabled, _ in
                var policy = self.state.policy
                policy.endTimedAllowancesOnLock = enabled
                self.state = .init(policy: policy, needsRecovery: false)
                return self.state
            }
        )
    }
}
