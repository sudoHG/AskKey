import AskKeyDevices
import AskKeyVault
import Foundation

/// What is open on this Mac for the person to decide, as the Vault lists it (credential-sync spec → Conflicts, collisions
/// and holds).
struct SyncDecisions: Equatable {
    var isInLibrary = false
    var holds: [SyncHold] = []
    var collisions: [SyncCollision] = []
    var conflicts: [SyncConflict] = []
    /// By the ID of the credential.
    var recycled: [String: SyncRecycledCredential] = [:]
    /// What the Macs that are gone could read, and is not marked as revoked.
    var exposures: [SyncDepartureExposure] = []
    var hasUnreadableExposure = false

    /// The rows of the sync group, or those of one credential. What waits for another decision has none until that one is
    /// made.
    func rows(of credentialID: String? = nil) -> [SyncDecisionRow] {
        func isAsked(_ id: String?) -> Bool { credentialID == nil || credentialID == id }
        let changes = Dictionary(grouping: holds.filter { isAsked($0.credentialID) }, by: \.writerAdmission)
            .map { SyncHeldChanges(writer: $0, credentialID: credentialID, holds: $1) }
            .sorted { $0.writer < $1.writer }
        return SyncDecisionRow.sorted(changes.compactMap(SyncDecisionRow.init))
            + SyncDecisionRow.sorted(collisions.filter { isAsked($0.credentialID) }.compactMap(SyncDecisionRow.init))
            + SyncDecisionRow.sorted(conflicts.filter { isAsked($0.credentialID) }.compactMap(SyncDecisionRow.init))
    }

    /// The one that a credential's page and its row in the Recycle Bin show: the first that can be decided now.
    func row(for credentialID: String) -> SyncDecisionRow? {
        let rows = rows(of: credentialID)
        return rows.first(where: \.isEnabled) ?? rows.first
    }

    /// The Vault takes an edit only while nothing but local-only conflicts is open on the credential.
    func allowsEditing(_ credentialID: String) -> Bool {
        !holds.contains { $0.credentialID == credentialID } && !collisions.contains { $0.credentialID == credentialID }
            && conflicts.allSatisfy { $0.credentialID != credentialID || $0.isLocalOnly }
    }

    func allowsDeleting(_ credentialID: String) -> Bool {
        allowsEditing(credentialID) && !conflicts.contains { $0.credentialID == credentialID }
    }
}

/// What one Mac changed under one admission and this Mac holds, of one credential if its page asks.
struct SyncHeldChanges: Equatable {
    let writer: SyncDigest
    let credentialID: String?
    /// By the credential's name, and those of one credential in the Vault's order, in which it decides them.
    let holds: [SyncHold]

    init(writer: SyncDigest, credentialID: String?, holds: [SyncHold]) {
        self.writer = writer
        self.credentialID = credentialID
        let shown = holds.filter { $0.waitsFor != .collision && $0.waitsFor != .conflict }
        self.holds = Dictionary(grouping: shown.enumerated(), by: { $1.credentialItem }).values
            .map { (title: SyncDecisionText.title($0[0].element), first: $0[0].offset, holds: $0.map(\.element)) }
            .sorted {
                let order = $0.title.localizedStandardCompare($1.title)
                return order == .orderedSame ? $0.first < $1.first : order == .orderedAscending
            }
            .flatMap(\.holds)
    }
}

/// One line with a button: in the sync group, on a credential's page or in the Recycle Bin.
struct SyncDecisionRow: Equatable {
    enum Subject: Equatable {
        case held(SyncHeldChanges)
        case collision(SyncCollision)
        case conflict(SyncConflict)

        /// The same matter, though a side of it can have changed.
        func isSame(as other: Self) -> Bool {
            switch (self, other) {
            case (.held(let one), .held(let other)): one.writer == other.writer
            case (.collision(let one), .collision(let other)): one.itemID == other.itemID && one.digest == other.digest
            case (.conflict(let one), .conflict(let other)): one.itemID == other.itemID && one.source == other.source
            case (.held, _), (.collision, _), (.conflict, _): false
            }
        }

        func isOfTheSameItem(as other: Self) -> Bool {
            switch (self, other) {
            case (.collision(let one), .collision(let other)): one.itemID == other.itemID
            case (.conflict(let one), .conflict(let other)): one.itemID == other.itemID
            case (.held, _), (.collision, _), (.conflict, _): false
            }
        }
    }

    let subject: Subject
    let title: String
    var detail: String?
    /// Off while something is missing that comes by itself, such as this Mac's next send.
    let isEnabled: Bool

    /// What a page says that shows the credential's name itself.
    var sentence: String { detail ?? title }

    var buttonTitle: String {
        if case .collision = subject { "Rename…" } else { "Choose…" }
    }

    var identifier: String {
        switch subject {
        case .held: "held"
        case .collision: "collision"
        case .conflict: "conflict"
        }
    }

    init?(_ changes: SyncHeldChanges) {
        // One that waits for another Mac's change shows on the sheet, but opens none.
        let first = changes.holds.filter { $0.waitsFor?.isDecision != true }
        guard let hold = first.first else { return nil }
        self.init(subject: .held(changes), title: SyncDecisionText.held(hold), isEnabled: first.contains(where: \.isReady))
    }

    init?(_ collision: SyncCollision) {
        guard collision.waitsFor?.isDecision != true else { return nil }
        self.init(subject: .collision(collision), title: SyncDecisionText.collision(collision), isEnabled: collision.isReady)
    }

    init?(_ conflict: SyncConflict) {
        guard conflict.waitsFor?.isDecision != true else { return nil }
        self.init(subject: .conflict(conflict), title: conflict.name ?? appLocalized("Credential"),
                  detail: SyncDecisionText.conflict(conflict), isEnabled: conflict.isReady)
    }

    private init(subject: Subject, title: String, detail: String? = nil, isEnabled: Bool) {
        (self.subject, self.title, self.detail, self.isEnabled) = (subject, title, detail, isEnabled)
    }

    static func sorted(_ rows: [SyncDecisionRow]) -> [SyncDecisionRow] {
        rows.enumerated().sorted {
            let order = $0.element.title.localizedStandardCompare($1.element.title)
            return order == .orderedSame ? $0.offset < $1.offset : order == .orderedAscending
        }.map(\.element)
    }
}

extension SyncDecisionWait {
    /// Something that the person decides first, so that this has no row until then.
    var isDecision: Bool {
        switch self {
        case .heldVersion, .collision, .conflict: true
        case .send, .original: false
        }
    }
}

extension SyncHold {
    /// The credential that it is about, which the original of a branch stands for.
    var credentialItem: SyncID { originID ?? itemID }
    /// The cleanup of a branch counts as a deletion too, but deletes nothing that has a name.
    var deletesCredential: Bool { isDeletion && kind != .cleanup }
}

/// The sentences about what is open, with every Mac's name in quotes.
enum SyncDecisionText {
    /// A Mac whose name this Mac never read.
    static func mac(_ name: String?) -> String { name ?? "Mac" }

    static func held(_ hold: SyncHold) -> String {
        hold.wasRemoved ? appLocalizedFormat("Changes from removed Mac “%@”", mac(hold.macName))
            : appLocalizedFormat("Changes from “%@”", mac(hold.macName))
    }

    static func collision(_ collision: SyncCollision) -> String {
        appLocalizedFormat("Two credentials are named “%@”", collision.name)
    }

    static func conflict(_ conflict: SyncConflict) -> String {
        let mac = mac(conflict.macName)
        return switch conflict.kind {
        case .edit: appLocalizedFormat("Changed here and on “%@”", mac)
        case .deletedThere: appLocalizedFormat("Deleted on “%@”, changed here", mac)
        case .deletedHere: appLocalizedFormat("Deleted here, changed on “%@”", mac)
        }
    }

    static func deleted(on name: String?) -> String { appLocalizedFormat("Deleted on “%@”", mac(name)) }

    /// A held change by its credential's name. A deletion of which no name is known has only its note.
    static func title(_ hold: SyncHold) -> String {
        hold.name ?? (hold.deletesCredential ? deleted(on: hold.macName) : appLocalized("Credential"))
    }

    static func title(_ choice: SyncResolutionChoice) -> String {
        switch choice {
        case .keepThisMacs: "Keep This Mac's"
        case .keepTheOthers: "Keep the Other's"
        case .keepBoth: "Keep Both"
        case .keepTheEdit: "Keep the Edit"
        case .acceptTheDeletion: "Accept the Deletion"
        }
    }

    /// The part that makes a name free, in the App's language: "(from <Mac>)", then "(from <Mac> 2)" and so on.
    static func renameSuffix(mac name: String?) -> (Int) -> String {
        let mac = SyncMacName.fitting(mac(name)), language = AppLanguage.current
        return { number in
            let locale = AppLanguage.locale(for: language)
            return number == 1
                ? String(format: AppLanguage.localized("(from %@)", language: language), locale: locale, arguments: [mac])
                : String(format: AppLanguage.localized("(from %1$@ %2$lld)", language: language), locale: locale,
                         arguments: [mac, number])
        }
    }
}
