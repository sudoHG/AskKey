import AskKeyDevices
import AskKeyVault
import Foundation

/// The open sheet for a conflict, a collision or held changes. It keeps what it was opened with: a read that comes later
/// never replaces what the person looks at.
struct SyncDecisionSheet: Equatable {
    enum Work: Equatable {
        /// Nothing to show yet.
        case reading
        /// System authentication, then the read or the choice that it allows.
        case acting
    }

    struct Revealed: Equatable {
        let token: Data
        let sides: SyncSides
    }

    var subject: SyncDecisionRow.Subject
    var isInLibrary: Bool
    /// By the token of the conflict or the held change that they were read for.
    var sides: [Data: SyncSides] = [:]
    var revealed: Revealed?
    var work: Work? = .reading
    var feedback: DevicesPresentation.Notice?
    /// The new name for a collision.
    var name = ""
    /// The held changes that the person took out, and the one whose table is open.
    var unchecked: Set<SyncDigest> = []
    var opened: SyncDigest?

    /// What the sheet reads anew keeps the person's own state as far as it still applies.
    mutating func show(_ contents: Contents) {
        (subject, isInLibrary, sides) = (contents.subject, contents.isInLibrary, contents.sides)
        if let free = contents.freeName, name.isEmpty { name = free }
        if let revealed, sides[revealed.token] == nil { self.revealed = nil }
        if let opened, !holds.contains(where: { $0.digest == opened }) { self.opened = nil }
        work = nil
    }

    struct Contents {
        let subject: SyncDecisionRow.Subject
        let isInLibrary: Bool
        let sides: [Data: SyncSides]
        let freeName: String?
    }

    // MARK: A conflict

    func comparison(_ token: Data, macName: String?) -> SyncComparison? {
        sides[token].map { SyncComparison($0, macName: macName, revealed: revealed?.token == token ? revealed?.sides : nil) }
    }

    // MARK: Held changes

    var holds: [SyncHold] {
        if case .held(let changes) = subject { changes.holds } else { [] }
    }

    var checked: [SyncHold] { holds.filter(isChecked) }

    /// The checked ones that `choice` can decide now, in the Vault's order. Each decision changes what the next one on the same
    /// credential is about, so that one is shown again first.
    func next(_ choice: SyncHoldChoice) -> [SyncHold] {
        var credentials = Set<SyncID>()
        return checked.filter { $0.isReady && $0.choices.contains(choice) && credentials.insert($0.credentialItem).inserted }
    }

    func can(_ choice: SyncHoldChoice) -> Bool { work == nil && !next(choice).isEmpty }

    var heldItems: [SyncHeldItem] {
        holds.map { SyncHeldItem($0, sides: sides[$0.token], isInLibrary: isInLibrary, isChecked: isChecked($0),
                                 canCheck: canCheck($0), waitsForMac: waitsForMac($0)) }
    }

    private func isChecked(_ hold: SyncHold) -> Bool { canCheck(hold) && !unchecked.contains(hold.digest) }

    /// One that waits only for another one here can be checked with that one.
    private func canCheck(_ hold: SyncHold) -> Bool {
        switch hold.waitsFor {
        case nil: true
        case .heldVersion(hold.writerAdmission, _):
            holds.first { $0.credentialItem == hold.credentialItem && $0.isReady }.map(isChecked) ?? false
        case .heldVersion, .collision, .conflict, .send, .original: false
        }
    }

    private func waitsForMac(_ hold: SyncHold) -> String? {
        guard case .heldVersion(let admission, let mac) = hold.waitsFor, admission != hold.writerAdmission else { return nil }
        return SyncDecisionText.mac(mac)
    }
}

/// A held change on its sheet.
struct SyncHeldItem: Equatable {
    let digest: SyncDigest
    let title: String
    /// The fields that differ, by their labels in the table.
    let fields: [String]
    /// Keep would let agents use the credential without asking.
    let setsAllow: Bool
    let notes: [String]
    let isChecked: Bool
    let canCheck: Bool
    /// A cleanup has no table, nor has one of which the sides depend on another decision.
    let canOpen: Bool

    init(_ hold: SyncHold, sides: SyncSides?, isInLibrary: Bool, isChecked: Bool, canCheck: Bool, waitsForMac: String?) {
        digest = hold.digest
        title = SyncDecisionText.title(hold)
        fields = sides.map(SyncComparison.changedFields) ?? []
        setsAllow = hold.choices.contains(.keep) && sides?.other?.permission == .allowed && sides?.thisMac?.permission != .allowed
        var notes: [String] = []
        // Without a name the note is the title.
        if hold.deletesCredential, hold.name != nil { notes.append(SyncDecisionText.deleted(on: hold.macName)) }
        if hold.discardDeletes {
            notes.append(isInLibrary ? appLocalized("Discard deletes it on every Mac.")
                                     : appLocalized("Discard moves it to the Recycle Bin."))
        }
        if let waitsForMac { notes.append(appLocalizedFormat("Keep or discard the changes from “%@” first.", waitsForMac)) }
        self.notes = notes
        self.isChecked = isChecked
        self.canCheck = canCheck
        canOpen = sides?.thisMac != nil || sides?.other != nil
    }
}
