import Foundation

extension CredentialPermission {
    /// Hidden, then Ask every time, then Allow (credential-sync spec → Permissions).
    package var strictness: Int {
        switch self {
        case .allowed: return 0
        case .ask: return 1
        case .hidden: return 2
        }
    }

    /// The strictest of `first` and `others`.
    package static func strictest(_ first: CredentialPermission,
                                  _ others: [CredentialPermission] = []) -> CredentialPermission {
        others.reduce(first) { $1.strictness > $0.strictness ? $1 : $0 }
    }
}

/// The permission of a credential bound to a sync item, as `sync_records` keeps it
/// (credential-sync spec → Permissions).
///
/// The credential row's `permission` column holds `effective`: the strictest of the
/// base, every open reason's cap and an outstanding Hide intent. It is recomputed in
/// the transaction that adds or removes a reason or changes the base, so every existing
/// reader of the row, the Broker included, sees it and fails closed unchanged, and
/// losing this state leaves the restriction in the row. A reason is lifted only by
/// naming it; nothing is ever restored by comparing permissions.
package struct SyncPermissionState: Codable, Equatable, Sendable {
    /// This Mac's own permission under decision 2.
    package var base: CredentialPermission
    /// The permission the applied version carries, or that this Mac's binding published.
    package var synced: CredentialPermission
    /// The open reasons, at most one per kind and source, in the stored order.
    package private(set) var reasons: [SyncRestrictionReason]
    /// A local Hide not yet fulfilled; see `HideIntent.swift`.
    package private(set) var hasHideIntent: Bool
    /// Undecided holds on this credential, each named by its held version's digest. A hold
    /// has no cap: it limits local changes and keeps a Hide intent outstanding, whether or
    /// not this Mac had applied the held version (which `withdrawn` caps separately).
    package private(set) var holds: [Data]

    package init(base: CredentialPermission, synced: CredentialPermission,
                 reasons: [SyncRestrictionReason] = [], hasHideIntent: Bool = false, holds: [Data] = []) {
        self.base = base
        self.synced = synced
        self.reasons = []
        self.hasHideIntent = hasHideIntent
        self.holds = []
        reasons.forEach { add($0) }
        holds.forEach { openHold(source: $0) }
    }

    /// The permission the row holds and every reader sees.
    package var effective: CredentialPermission {
        .strictest(base, reasons.map(\.cap) + (hasHideIntent ? [.hidden] : []))
    }

    // MARK: Reasons

    /// Opens the reason, or replaces the cap of the open reason with its kind and source.
    package mutating func add(_ reason: SyncRestrictionReason) {
        reasons.removeAll { $0.names(reason.kind, source: reason.source) }
        reasons.append(reason)
        reasons.sort(by: SyncRestrictionReason.precedes)
    }

    /// Lifts the open reason with this kind and source; every other stays. Returns
    /// whether one was open.
    @discardableResult
    package mutating func remove(_ kind: SyncRestrictionReason.Kind, source: Data) -> Bool {
        let count = reasons.count
        reasons.removeAll { $0.names(kind, source: source) }
        return reasons.count != count
    }

    /// Lifts every open reason of this kind, as a thaw lifts `freeze`.
    @discardableResult
    package mutating func removeAll(_ kind: SyncRestrictionReason.Kind) -> Bool {
        let count = reasons.count
        reasons.removeAll { $0.kind == kind }
        return reasons.count != count
    }

    package func contains(_ kind: SyncRestrictionReason.Kind) -> Bool {
        reasons.contains { $0.kind == kind }
    }

    /// Whether a hold, conflict or collision is open; a freeze is none of these.
    package var hasOpenDecision: Bool {
        !holds.isEmpty || reasons.contains { $0.kind != .freeze }
    }

    package var localChangeLimit: SyncLocalChangeLimit {
        let open = reasons.filter { $0.kind != .freeze }
        if open.isEmpty, holds.isEmpty { return .none }
        if holds.isEmpty, open.allSatisfy({ $0.kind == .conflict && $0.isLocalOnly }) { return .localOnlyConflict }
        return .choicesAndHide
    }

    // MARK: Holds

    /// Records an undecided hold, once per source. It changes no cap.
    package mutating func openHold(source: Data) {
        guard !holds.contains(source) else { return }
        holds.append(source)
        holds.sort { $0.lexicographicallyPrecedes($1) }
    }

    /// Ends the undecided hold with this source; returns whether one was open.
    @discardableResult
    package mutating func closeHold(source: Data) -> Bool {
        let count = holds.count
        holds.removeAll { $0 == source }
        return holds.count != count
    }

    // MARK: Changes to the base

    /// A local permission change sets the base in either mode, so during a freeze an
    /// Allow takes effect at the thaw and a Hide at once. A Hide also records the Hide
    /// intent; any other choice is an unhide here and clears it.
    package mutating func choose(_ permission: CredentialPermission) {
        base = permission
        hasHideIntent = permission == .hidden
    }

    /// A remote version applies, or the person keeps a version (Keep, Keep the Other's):
    /// its permission becomes the synced one and the base follows the table. An
    /// outstanding Hide intent keeps the row Hidden.
    package mutating func applyVersion(permission: CredentialPermission, allowRemote: Bool) {
        synced = permission
        base = SyncPermissionTable.appliedBase(permission, allowRemote: allowRemote)
    }

    /// A version's restriction applies alone, while a freeze holds its content: it only
    /// lowers the base.
    package mutating func applyRestriction(permission: CredentialPermission, allowRemote: Bool) {
        base = .strictest(base, [SyncPermissionTable.appliedBase(permission, allowRemote: allowRemote)])
    }

    /// Turning Use Allow from other Macs on: the base becomes the applied version's
    /// synced permission. An outstanding Hide intent keeps the row Hidden.
    package mutating func adoptSyncedPermission() {
        base = synced
    }

    /// Turning it off while frozen: an Allow base first becomes Ask every time, so the
    /// Mac keeps its current permission when the `freeze` reason goes.
    package mutating func keepFrozenPermission() {
        if base == .allowed { base = .ask }
    }

    mutating func clearHideIntent() {
        hasHideIntent = false
    }

    private enum CodingKeys: String, CodingKey { case base, synced, reasons, hasHideIntent, holds }

    /// A state stored before holds were recorded reads as having none.
    package init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        base = try container.decode(CredentialPermission.self, forKey: .base)
        synced = try container.decode(CredentialPermission.self, forKey: .synced)
        reasons = try container.decode([SyncRestrictionReason].self, forKey: .reasons)
        hasHideIntent = try container.decode(Bool.self, forKey: .hasHideIntent)
        holds = try container.decodeIfPresent([Data].self, forKey: .holds) ?? []
    }
}
