import AskKeyDevices
import Foundation

/// The identity predicate (credential-sync spec → Items → Identical versions; Correction C3). Two credential
/// versions are identical when their content matches except `createdAt` and `updatedAt`: name, payload kind,
/// components (names, values, filenames, mappings, masked flags), usage instructions, private notes, group,
/// expiry, permission, and whether `deletedAt` is set. A difference in the permission alone is the other case
/// an automatic resolution decides (Conflicts → Automatic resolutions).
extension BackupSnapshot.Credential {
    func isIdentical(to other: BackupSnapshot.Credential) -> Bool {
        differsAtMostInPermission(from: other) && permission == other.permission
    }

    /// Identical except, possibly, the permission.
    func differsAtMostInPermission(from other: BackupSnapshot.Credential) -> Bool {
        hasSameContent(as: other) && (deletedAt == nil) == (other.deletedAt == nil)
    }
}

/// What an automatic resolution keeps when two sides of a conflict meet (credential-sync spec → Conflicts →
/// Automatic resolutions), saved instead of a branch: identical content keeps this Mac's own, a difference only
/// in the permission takes the stricter, two deletions keep this Mac's deletion, and a group takes `present`
/// true when either side has it. Nil when the person decides, through a branch.
enum SyncAutomaticResolution: Equatable {
    /// This Mac's own side, with `permission` replacing its own when the other's is stricter.
    case credential(BackupSnapshot.Credential, stricterPermission: CredentialPermission?)
    case deletion
    case group(name: String, present: Bool)

    /// `mine` is this Mac's side and `theirs` the other's; nil content stands for a deletion.
    static func decide(mine: SyncItemContent?, theirs: SyncItemContent) -> SyncAutomaticResolution? {
        switch (mine, theirs) {
        case (nil, .tombstone), (.tombstone?, .tombstone):
            return .deletion
        case (.group(let name, let present)?, .group(_, let other)):
            return .group(name: name, present: present || other)
        case (.credential(let own)?, .credential(let other)):
            guard own.differsAtMostInPermission(from: other) else { return nil }
            let stricter = other.permission.strictness > own.permission.strictness ? other.permission : nil
            return .credential(own, stricterPermission: stricter)
        default:
            return nil
        }
    }
}
