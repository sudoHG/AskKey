@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault
import Foundation

/// The credentials to change and the choice at a fork, by name (#511). All names are synthetic.
extension SyncScreenStates {
    static func entry(_ index: Int, _ name: String, _ component: String = "VALUE", saved: Bool = false) -> SyncExposureEntry {
        SyncExposureEntry(itemID: item(index), credentialID: "\(index)", name: name, component: component, replacementSaved: saved,
                          revision: Data())
    }

    /// What the Mac of the admission `index` could read, which is lost.
    static func exposure(_ index: Int, mac: String? = air, _ entries: [SyncExposureEntry]) -> SyncDepartureExposure {
        exposure(index, mac: mac, .lostOrOutOfControl, entries)
    }

    static func exposure(_ index: Int, mac: String? = air, _ answer: SyncStatement.Exposure?,
                         _ entries: [SyncExposureEntry]) -> SyncDepartureExposure {
        SyncDepartureExposure(admission: digest(index), macName: mac, statement: digest(100 + index), lastEpoch: 1, answer: answer,
                              asks: answer == nil, entries: entries)
    }

    /// Two components, one of them saved anew, one whose replacement is saved, and one of a single text.
    static let toChange = [
        entry(1, "Production Database", "DB_PASSWORD"), entry(1, "Production Database", "DB_HOST"),
        entry(1, "Production Database", "DB_USER", saved: true), entry(2, "Deploy Key", saved: true), entry(3, "NAS"),
    ]

    static func many(_ count: Int) -> [SyncExposureEntry] {
        (1...count).map { entry($0, String(format: "Synthetic Archive %03d", $0), "API_KEY") }
    }

    static func exposureGroups() -> [(name: String, values: SyncSettingsValues, opened: Set<SyncDigest>)] {
        // The two that could read them are gone.
        func member(_ exposures: SyncDepartureExposure..., isIncomplete: Bool = false) -> SyncSettingsValues {
            self.member(status()) {
                $0.admissions = removed(removed(admissions([studio, air, mini]), 1, by: 0), 2, by: 0)
                ($0.decisions.exposures, $0.decisions.hasUnreadableExposure) = (exposures, isIncomplete)
            }
        }
        let replaced = member(exposure(1, .replacedOrReset, toChange))
        return [
            ("a lost Mac", member(exposure(1, toChange)), []),
            ("one credential", member(exposure(1, [entry(1, "Deploy Key")])), []),
            ("a replaced Mac", replaced, []),
            ("a replaced Mac, opened", replaced, [digest(1)]),
            ("a replaced Mac, one credential", member(exposure(1, .replacedOrReset, [entry(1, "Deploy Key")])), []),
            ("two Macs", member(exposure(1, toChange), exposure(2, mac: mini, .replacedOrReset, toChange)), []),
            ("a Mac that left, in no library", values(.noLibrary) { $0.decisions.exposures = [exposure(1, nil, toChange)] }, []),
            ("one that does not open", member(exposure(1, toChange), isIncomplete: true), []),
            ("none that opens", member(isIncomplete: true), []),
            ("100 credentials", member(exposure(1, many(100))), []),
            ("100 of a replaced Mac, opened", member(exposure(1, .replacedOrReset, many(100))), [digest(1)]),
            ("credentials to change, names of 64 characters", member(exposure(1, mac: longName, [entry(1, longName), entry(2, longName, saved: true)]),
                                              exposure(2, mac: longName, .replacedOrReset, [entry(1, longName)])), []),
        ]
    }

    // MARK: The fork

    /// `members` and `signers` are the places of these Macs in `names`.
    static func branch(_ index: Int, of names: [String] = [studio, air, mini, "iMac"], _ members: [Int], signers: [Int],
                       changes: [Int] = []) -> SyncForkBranch {
        let all = admissions(names).map { entry in
            SyncAdmission(digest: entry.admission, member: .init(card: card, headID: library, displayName: entry.name), addedBy: entry.signer,
                          position: entry.position, admittedAt: entry.admittedAt, firstEpoch: 1, departure: nil)
        }
        return SyncForkBranch(child: digest(120 + index), members: members.map { all[$0] }, signers: signers.map { all[$0] },
                              recoveryKeyChanges: changes.map { .init(kind: .replaced, signer: all[$0].digest) })
    }

    static let fork = SyncChooserModel.Fork(branches: [branch(1, [0, 1, 2], signers: [0]), branch(2, [0, 1, 3], signers: [1], changes: [1])],
                                            ownAdmission: digest(0))

    static func choices(_ fork: SyncChooserModel.Fork) -> [SyncListChoice] {
        fork.branches.map { SyncListChoice($0, ownAdmission: fork.ownAdmission) }
    }

    static func lists(_ fork: SyncChooserModel.Fork) -> SyncChooserSheet.Content.Lists { .known(choices(fork)) }

    static func choosers() -> [(name: String, content: SyncChooserSheet.Content, isChoosing: Bool)] {
        func sheet(_ branches: [SyncForkBranch], own: Int = 0, _ feedback: DevicesPresentation.Notice? = nil) -> SyncChooserSheet.Content {
            .init(lists: lists(.init(branches: branches, ownAdmission: digest(own))), feedback: feedback)
        }
        let names = Array(repeating: longName, count: 3)
        return [
            ("the lists are being fetched", .init(), false),
            ("the lists could not be read", .init(lists: .failed(.init(text: appLocalized("That didn't work. Try again."), isWarning: true))), false),
            ("two lists", sheet(fork.branches), false),
            ("one without this Mac", sheet(fork.branches, own: 2), false),
            ("three lists", sheet(fork.branches + [branch(3, [0], signers: [0, 1], changes: [0, 1, 0])]), false),
            ("two lists of 8 Macs", sheet([branch(1, of: eight, Array(0...7), signers: [0]),
                                          branch(2, of: Array(eight.dropLast()) + ["Old Mac"], Array(0...7), signers: [1])]), false),
            ("lists with names of 64 characters", sheet([branch(1, of: names, [0, 1], signers: [0], changes: [0]), branch(2, of: names, [0, 2], signers: [1])]), false),
            ("a choice waits", sheet(fork.branches), true),
            ("a list changed", sheet(fork.branches, .init(text: appLocalized("Something changed. Review it again."), isWarning: false)), false),
        ]
    }
}
