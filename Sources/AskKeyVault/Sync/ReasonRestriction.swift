import Foundation

/// A restriction reason on a credential bound to a sync item (credential-sync spec →
/// Permissions). It is kept beside the base with its cap while it is open, and lifted
/// only by naming its kind and source, never by comparing permissions.
package struct SyncRestrictionReason: Codable, Equatable, Sendable {
    package enum Kind: UInt8, Codable, CaseIterable, Sendable {
        /// Ask every time on every bound row while frozen, when Use Allow from other Macs is on.
        case freeze = 1
        /// Hidden while a held version this Mac had applied is undecided.
        case withdrawn = 2
        /// The permission the conflicting version carries, while that conflict is open.
        case conflict = 3
        /// The permission the held arrival carries, while that collision is open.
        case collision = 4
    }

    package let kind: Kind
    /// Which hold, conflict or collision this is, so lifting one leaves the others
    /// open: an identifier the caller chooses, such as the held version's digest or the
    /// branch's item ID. Empty for `freeze`, which every bound row shares.
    package let source: Data
    package let cap: CredentialPermission
    /// A conflict shown on this Mac alone: its revision is over the writer's cap, so no
    /// branch was built, and edits to this Mac's revision are still taken.
    package let isLocalOnly: Bool

    private init(kind: Kind, source: Data, cap: CredentialPermission, isLocalOnly: Bool) {
        self.kind = kind
        self.source = source
        self.cap = cap
        self.isLocalOnly = isLocalOnly
    }

    package static let freeze = SyncRestrictionReason(kind: .freeze, source: Data(), cap: .ask, isLocalOnly: false)

    package static func withdrawn(source: Data) -> SyncRestrictionReason {
        SyncRestrictionReason(kind: .withdrawn, source: source, cap: .hidden, isLocalOnly: false)
    }

    package static func conflict(source: Data, cap: CredentialPermission,
                                 isLocalOnly: Bool = false) -> SyncRestrictionReason {
        SyncRestrictionReason(kind: .conflict, source: source, cap: cap, isLocalOnly: isLocalOnly)
    }

    package static func collision(source: Data, cap: CredentialPermission) -> SyncRestrictionReason {
        SyncRestrictionReason(kind: .collision, source: source, cap: cap, isLocalOnly: false)
    }

    /// Whether this is the open reason of that kind and source.
    package func names(_ kind: Kind, source: Data) -> Bool {
        self.kind == kind && self.source == source
    }

    /// The stored order: by kind, then by source bytes.
    static func precedes(_ lhs: SyncRestrictionReason, _ rhs: SyncRestrictionReason) -> Bool {
        lhs.kind != rhs.kind ? lhs.kind.rawValue < rhs.kind.rawValue
            : lhs.source.lexicographicallyPrecedes(rhs.source)
    }

    private enum CodingKeys: String, CodingKey { case kind, source, cap, isLocalOnly }

    /// Refuses a stored reason whose cap or flags its kind does not allow.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .kind)
        let source = try container.decode(Data.self, forKey: .source)
        let cap = try container.decode(CredentialPermission.self, forKey: .cap)
        let isLocalOnly = try container.decode(Bool.self, forKey: .isLocalOnly)
        let valid: Bool
        switch kind {
        case .freeze: valid = source.isEmpty && cap == .ask && !isLocalOnly
        case .withdrawn: valid = cap == .hidden && !isLocalOnly
        case .conflict: valid = true
        case .collision: valid = !isLocalOnly
        }
        guard valid else {
            throw DecodingError.dataCorruptedError(forKey: .cap, in: container,
                                                   debugDescription: "A restriction reason has an invalid cap or flag.")
        }
        self.init(kind: kind, source: source, cap: cap, isLocalOnly: isLocalOnly)
    }
}

/// What a local change may do to a bound credential while reasons are open
/// (credential-sync spec → Permissions → Under a reason).
package enum SyncLocalChangeLimit: Equatable, Sendable {
    /// No hold, conflict or collision is open; a freeze limits nothing.
    case none
    /// Only local-only conflicts are open: edits to this Mac's revision are taken too,
    /// and keep the `conflict` reason.
    case localOnlyConflict
    /// A hold, a published conflict or a collision is open: the credential takes only its
    /// choices, which have their own paths, and Hide.
    case choicesAndHide
}
