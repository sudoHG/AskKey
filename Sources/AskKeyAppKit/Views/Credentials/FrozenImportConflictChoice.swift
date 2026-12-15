import AppKit
import SwiftUI
import AskKeyBroker
import AskKeyVault

enum FrozenImportConflictChoice: CaseIterable, Equatable {
    case skip
    case replace
}

/// The Skip or Replace choice of an import whose name matches an existing
/// credential. Replace is bound to the credential and row version the preview
/// showed; when either changes, the choice falls back to Skip and the person
/// decides again (credential-sync spec → Permissions).
struct FrozenImportConflictSelection: Equatable {
    struct Target: Equatable {
        let id: String
        let rowTag: CredentialRowTag

        init(_ credential: ManagedTextCredential) {
            id = credential.id
            rowTag = credential.rowTag
        }
    }

    enum Decision: Equatable {
        case skip
        case replace(Target)
        /// The previewed credential changed since Replace was chosen.
        case decideAgain
    }

    private var chosen: FrozenImportConflictChoice
    /// What Replace was chosen for; nil until it is bound to a previewed credential.
    private(set) var target: Target?

    init(_ choice: FrozenImportConflictChoice = .skip) {
        chosen = choice
    }

    /// The choice the preview shows for the credential it matches now.
    func choice(previewing existing: ManagedTextCredential?) -> FrozenImportConflictChoice {
        guard chosen == .replace, let existing, target.map({ $0 == Target(existing) }) ?? true else { return .skip }
        return .replace
    }

    mutating func select(_ choice: FrozenImportConflictChoice, previewing existing: ManagedTextCredential?) {
        chosen = existing == nil ? .skip : choice
        target = chosen == .replace ? existing.map(Target.init) : nil
    }

    /// Called when the matching credential may have changed: a Replace chosen
    /// for another credential or version falls back to Skip, and one not yet
    /// bound binds to what the preview shows.
    mutating func reconcile(previewing existing: ManagedTextCredential?) {
        guard chosen == .replace else { return }
        guard let existing, target.map({ $0 == Target(existing) }) ?? true else {
            chosen = .skip
            target = nil
            return
        }
        target = Target(existing)
    }

    /// What Save does. Replace applies only to the credential version previewed.
    mutating func decision(previewing existing: ManagedTextCredential?) -> Decision {
        guard chosen == .replace else { return .skip }
        reconcile(previewing: existing)
        guard chosen == .replace, let target else { return .decideAgain }
        return .replace(target)
    }
}
