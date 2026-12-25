import Foundation

/// A Mac's name inside a credential's name, as in `<name> (from <Mac>)`.
package enum SyncMacName {
    /// `name` without what a credential's name may not hold, such as the invisible joiner in some emojis, with which no
    /// candidate would be valid.
    package static func fitting(_ name: String) -> String { SyncMergePlanner.nameInCandidates(name) }
}

extension Vault {
    /// The first `<name> <suffix>` that no credential here holds, for the person to accept or change. `renameSuffix` gives
    /// the suffix for a candidate number, as for a conflict's choices.
    package func freeSyncName(for name: String, renameSuffix: (Int) -> String) throws -> String {
        try requireManagementSession()
        return try freeSyncName(for: name, renameSuffix: renameSuffix, key: try requireKey())
    }
}
