import AskKeyBroker
import AskKeyDevices
import CryptoKit
import Foundation

/// The text that a restored credential gets behind its name, for the Mac that wrote it and a number: for 1 "(from <Mac>)",
/// then the numbered ones.
package typealias SyncRestoreSuffix = (_ mac: String, _ number: Int) -> String

/// The names and groups of the credentials that a restore brings (credential-sync spec → Recovery key, rotation and restore).
struct SyncRestorePlan {
    struct Credential {
        let record: SyncMergeRecord
        let name: String
        let group: String?
        let isHidden: Bool
    }

    private(set) var credentials: [Credential] = []
    /// For the stored group list.
    let groups: [String]

    /// If something is not `complete`, a group without a restored credential may be that of a Hidden one which is missing, and
    /// agents see an empty group, so it does not come.
    init(_ content: SyncRestoreContent, writers: SyncChainState, isComplete: Bool, renameSuffix: SyncRestoreSuffix) throws {
        // Those that normalize alike are one, in the spelling of the lowest record name.
        var spellings: [String: String] = [:]
        for group in content.groups + content.credentials.compactMap(\.group) {
            let normalized = CredentialName.normalized(group)
            if spellings[normalized] == nil { spellings[normalized] = group }
        }
        let carried = Set(content.credentials.compactMap { $0.group.map(CredentialName.normalized) })
        let listed = Set(content.groups.map(CredentialName.normalized))
        groups = listed.filter { isComplete || carried.contains($0) }.compactMap { spellings[$0] }.sorted()

        let originals = Set(content.credentials.filter { $0.origin == nil }.map(\.record.itemID))
        let own = Set(content.credentials.map { CredentialName.normalized($0.name) })
        var names: [SyncID: String] = [:], taken = Set<String>()
        // The originals first, and in each of the two whoever keeps its own name before any that needs another one.
        for areBranches in [false, true] {
            var others: [SyncRestoreContent.Credential] = []
            for credential in content.credentials where (credential.origin != nil) == areBranches {
                // Beside its original it is the other side of a conflict, as in Keep Both.
                let isBeside = credential.origin.map(originals.contains) ?? false
                if !isBeside, taken.insert(CredentialName.normalized(credential.name)).inserted {
                    names[credential.record.itemID] = credential.name
                } else {
                    others.append(credential)
                }
            }
            for credential in others {
                let mac = SyncMergePlanner.nameInCandidates(writers.admission(credential.writer)?.member.displayName ?? "")
                let name = try Self.freeName(for: credential.name, of: mac, besides: taken.union(own), renameSuffix)
                taken.insert(CredentialName.normalized(name))
                names[credential.record.itemID] = name
            }
        }
        for credential in content.credentials {
            guard let name = names[credential.record.itemID] else { continue }
            let group = credential.group.flatMap { spellings[CredentialName.normalized($0)] }
            credentials.append(Credential(record: credential.record, name: name, group: group, isHidden: credential.isHidden))
        }
    }

    private static func freeName(for name: String, of mac: String, besides names: Set<String>,
                                 _ renameSuffix: SyncRestoreSuffix) throws -> String {
        // Each of `names` blocks at most one candidate.
        for number in 1...(names.count + 1) {
            let candidate = try BackupImportPlanner.candidate(for: name, suffix: renameSuffix(mac, number))
            if !names.contains(CredentialName.normalized(candidate)) { return candidate }
        }
        throw BackupImportError.invalidRenameSuffix
    }
}
