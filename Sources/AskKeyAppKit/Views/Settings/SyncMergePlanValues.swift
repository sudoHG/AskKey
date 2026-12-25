import AskKeyVault
import Foundation

/// What a merge would do, as the person sees it before **Merge** (credential-sync spec → Joining and the merge plan): counts,
/// names and settings, never a value.
struct SyncMergePlanValues: Equatable {
    struct Renamed: Equatable {
        let old: String
        let new: String
    }

    /// A credential on both Macs whose settings differ, with those that apply after the merge.
    struct Changed: Equatable {
        let name: String
        let settings: [Setting]
    }

    enum Setting: Equatable {
        /// With Use Allow from other Macs on and off.
        case permission(on: CredentialPermission, off: CredentialPermission)
        case expires(Date)
        /// Nil for no group.
        case group(String?)
        case recycled
        case restored
    }

    /// The library's credentials that this Mac doesn't have.
    var added = 0
    /// This Mac's credentials that the library doesn't have.
    var joining = 0
    var same = 0
    var renamed: [Renamed] = []
    var changed: [Changed] = []
    var notSynced: [SyncNotSyncedCredential] = []
    /// The changes of an earlier library that nobody has decided and that end here.
    var undecidedCount = 0
}

extension SyncMergePlanValues {
    init(_ plan: SyncMergePlan) {
        (added, joining, same, undecidedCount) = (plan.addedHere, plan.joining, plan.same, plan.decisionsEnding)
        renamed = plan.renamed.map { Renamed(old: $0.from, new: $0.to) }
        notSynced = plan.notSynced.map { SyncNotSyncedCredential(name: $0.name, reason: $0.reason, deniedMapping: $0.deniedMapping) }
        // One entry for each credential, also for one that differs and moves to the Recycle Bin.
        let entries = plan.differing.map { Changed(name: $0.name, settings: $0.settings.map(Setting.init)) }
            + plan.recycledHere.map { Changed(name: $0, settings: [.recycled]) }
            + plan.restoredHere.map { Changed(name: $0, settings: [.restored]) }
        var positions: [String: Int] = [:]
        for entry in entries {
            if let position = positions[entry.name] {
                changed[position] = Changed(name: entry.name, settings: changed[position].settings + entry.settings)
            } else {
                positions[entry.name] = changed.count
                changed.append(entry)
            }
        }
    }
}

private extension SyncMergePlanValues.Setting {
    init(_ setting: SyncMergePlan.Setting) {
        self = switch setting {
        case .permission(let here, let library):
            .permission(on: setting.permissionHere(allowRemote: true) ?? library, off: setting.permissionHere(allowRemote: false) ?? here)
        case .expiry(let date): .expires(date)
        case .group(let name): .group(name)
        }
    }
}

extension SyncMergePlanValues {
    /// One sentence for each kind of credential there is, and at least the first. Then what is lost.
    var counts: [String] {
        let language = AppLanguage.current
        var lines: [String] = []
        if added > 0 || (joining == 0 && same == 0) {
            lines.append(AppLanguage.localizedCount("%lld credentials will be added to this Mac.",
                                                    oneKey: "%lld credential will be added to this Mac.",
                                                    count: added, language: language))
        }
        if joining > 0 {
            let key = "%lld from this Mac will join the library."
            lines.append(AppLanguage.localizedCount(key, oneKey: key, count: joining, language: language))
        }
        if same > 0 {
            lines.append(AppLanguage.localizedCount("%lld are already the same.", oneKey: "%lld is already the same.",
                                                    count: same, language: language))
        }
        return lines + [SyncLibraryPresentation.undecided(undecidedCount)].compactMap { $0 }
    }
}

extension SyncMergePlanValues.Changed {
    /// In one order for every credential, whatever order the plan has them in.
    func summary(usesAllowRemote: Bool) -> String {
        settings.sorted { $0.rank < $1.rank }.map { $0.text(usesAllowRemote: usesAllowRemote) }.joined(separator: " · ")
    }
}

extension SyncMergePlanValues.Setting {
    fileprivate var rank: Int {
        switch self {
        case .permission: 0
        case .expires: 1
        case .group: 2
        case .recycled, .restored: 3
        }
    }

    func text(usesAllowRemote: Bool) -> String {
        switch self {
        case .permission(let on, let off): (usesAllowRemote ? on : off).editorTitle
        // The day as the editor writes it.
        case .expires(let date): appLocalized("Expires") + " " + FrozenEditorMoreSettingsPresentation.expiryText(from: date)
        case .group(let name?): appLocalizedFormat("In the group %@", ApprovalCopy.quoted(name))
        case .group(nil): appLocalized("Ungrouped")
        case .recycled: appLocalized("Recycle Bin")
        case .restored: appLocalized("Out of the Recycle Bin")
        }
    }
}
