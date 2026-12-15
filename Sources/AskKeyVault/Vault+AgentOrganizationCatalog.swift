import CryptoKit
import Foundation
import AskKeyBroker

extension Vault {
    /// Groups with any active visible member, and empty groups unless only groups received
    /// from other Macs name them; no member counts.
    public func brokerCredentialGroups(cancellation: BrokerCancellation? = nil) throws -> [String] {
        try beginAgentOperation()
        defer { agentAccessGate.endAgentOperation() }
        try cancellation?.check()
        let key = try requireKey()
        let snapshot = try store.agentOrganizationSnapshot(key: key)
        let assignments = try snapshot.assignments(key: key)
        let names = Set(snapshot.storedGroups).union(assignments.values)
        let visible = names.filter { snapshot.isAgentVisible($0, assignments: assignments) }.sorted()
        try cancellation?.check()
        return visible
    }
}
