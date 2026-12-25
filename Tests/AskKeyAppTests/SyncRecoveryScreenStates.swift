@testable import AskKeyVault
import Foundation
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// Every state of what the recovery key and the ways out of a library add to the sync group, and of their three sheets, by
/// name (#513). All names and values are synthetic.
enum SyncRecoveryScreenStates {
    typealias Base = SyncScreenStates
    static let studio = Base.studio, air = Base.air, mini = Base.mini, longName = Base.longName
    static let key = try! BackupRecoveryKey(parsing: "W38E-HK2V-7PX0-Y8MQ-Z2SH-10P3-H412")
    static let lastGroup = "H412"

    // MARK: The group

    static let flows = Set(SyncGroupFlow.allCases)

    static func values(_ state: SyncServicesState, _ change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        Base.values(state) {
            $0.library = SyncLibraryValues(flows: flows)
            change(&$0)
        }
    }

    /// A member of a library of three Macs that syncs and whose recovery key is in iCloud, unless told otherwise.
    static func member(_ status: SyncStatus = Base.status(), _ library: (inout SyncLibraryValues) -> Void = { _ in },
                       others change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        Base.member(status) {
            $0.library = SyncLibraryValues(flows: flows, recoveryKey: .set(SyncSetRecoveryKey(setter: Base.digest(1))))
            library(&$0.library!)
            change(&$0)
        }
    }

    static func waiting(_ account: DeviceAccountStatus, _ question: SyncQuestion? = nil) -> SyncSettingsValues {
        Base.waiting(account) { $0.library = SyncLibraryValues(flows: flows, question: question) }
    }

    /// `subject` is the open question of a member.
    static func asking(_ subject: SyncQuestion.Subject, isRunning: Bool = false, failure: SyncFailure? = nil,
                       status: SyncStatus = Base.status(), _ library: (inout SyncLibraryValues) -> Void = { _ in },
                       others change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        member(status, {
            $0.question = SyncQuestion(subject: subject, isRunning: isRunning, failure: failure)
            library(&$0)
        }, others: change)
    }

    static let gone = Base.status { $0.fetchFailure = .zoneMissing }

    /// A Mac that left.
    static func departure(_ index: Int, _ mac: String?, asks: Bool = true) -> SyncDeparture {
        SyncDeparture(admission: Base.digest(index), mac: mac, asks: asks)
    }

    static func names(_ count: Int) -> [String] { (1...count).map { String(format: "Synthetic Service %04d", $0) } }

    static func onlyThisMac(_ values: inout SyncSettingsValues) { values.admissions = Base.admissions([studio]) }
    static func twoMacs(_ values: inout SyncSettingsValues) { values.admissions = Base.admissions([studio, air]) }

    static func group() -> [(name: String, values: SyncSettingsValues)] {
        inNoLibrary() + withoutSync() + recoveryKeys() + waysOut() + [
            ("everything at once", everything(names: [studio, air, mini])),
            ("everything, names of 64 characters", everything(names: [longName, longName, longName])),
        ] + connected()
    }

    /// The group with only the buttons that the model has connected.
    private static func connected() -> [(name: String, values: SyncSettingsValues)] {
        let flows: Set<SyncGroupFlow> = [.restore, .eraseLocalData, .remove, .recoveryKey, .leave, .startOver, .deleteLibrary]
        func only(_ values: SyncSettingsValues) -> SyncSettingsValues {
            var values = values
            values.library?.flows = flows
            return values
        }
        func set(_ isSaved: Bool) -> SyncSettingsValues {
            only(member { $0.recoveryKey = .set(.init(setter: Base.digest(0), isSaved: isSaved)) })
        }
        return [
            ("connected, no library", only(values(.noLibrary))),
            ("connected, removed by a Mac", only(values(.ended(.removed)) {
                ($0.admissions, $0.ownAdmission) = (Base.removed(Base.admissions([studio, air]), 1, by: 0), Base.digest(1))
            })),
            ("connected, no key", only(member { $0.recoveryKey = .notSet })),
            ("connected, no key, offered", only(member { ($0.recoveryKey, $0.offersRecoveryKey) = (.notSet, true) })),
            ("connected, key", set(true)),
            ("connected, key, not saved", set(false)),
            ("connected, remove the key", only(asking(.removeRecoveryKey))),
            ("connected, remove the key, no connection", only(asking(.removeRecoveryKey, failure: .refused(.device(.iCloudUnavailable))))),
            ("connected, library gone", only(member(gone))),
            ("connected, library gone, Leave", only(asking(.leave(.asked), status: gone))),
            ("connected, a Mac is being removed", only(member { $0.removals = [Base.digest(2): .running] })),
            ("connected, a Remove that failed", only(member { $0.removals = [Base.digest(1): .failed(.refused(.device(.iCloudUnavailable)))] })),
            ("connected, Leave", only(asking(.leave(.asked)))),
            ("connected, Leave, 1 not sent", only(asking(.leave(.unsent(["Deploy Key"], count: 1))))),
            ("connected, Leave, on this Mac only", only(asking(.leave(.asked), status: Base.status { $0.isOverQuota = true }))),
            ("connected, leaving", only(asking(.leave(.asked), isRunning: true))),
            ("connected, Leave failed", only(asking(.leave(.failed), failure: .refused(.device(.iCloudUnavailable))))),
            ("connected, ending here", only(asking(.leave(.failed), isRunning: true, failure: .refused(.device(.iCloudUnavailable))))),
            ("connected, a Mac left", only(member { $0.departures = [departure(3, "iMac")] })),
            ("connected, a Mac left, answer failed", only(asking(.departure(Base.digest(3), .replacedOrReset), failure: .other) {
                $0.departures = [departure(3, "iMac")]
            })),
            ("connected, another account", only(waiting(.accountChanged))),
        ]
    }

    private static func inNoLibrary() -> [(name: String, values: SyncSettingsValues)] {
        func founding(_ isRunning: Bool, stop: SyncStop? = nil) -> SyncSettingsValues {
            values(.unfinished) { $0.begun = SyncBegun(step: .founding(isRunning: isRunning), stop: stop) }
        }
        return [
            ("no library", values(.noLibrary)),
            ("no library, can't begin", values(.noLibrary) { $0.availability = .identityUnusable }),
            ("removed by a Mac", values(.ended(.removed)) {
                ($0.admissions, $0.ownAdmission) = (Base.removed(Base.admissions([studio, air]), 1, by: 0), Base.digest(1))
            }),
            ("founding", founding(true)),
            ("founding, stopped", founding(false)),
            ("founding, waiting for iCloud", founding(false, stop: .iCloud)),
            ("founding, not responding", founding(false, stop: .notResponding)),
        ]
    }

    private static func withoutSync() -> [(name: String, values: SyncSettingsValues)] {
        [
            ("library gone", member(gone)),
            ("Start Over", asking(.startOver, status: gone)),
            ("Start Over, 1 undecided", asking(.startOver, status: gone) { $0.undecidedCount = 1 }),
            ("Start Over, 3 undecided", asking(.startOver, status: gone) { $0.undecidedCount = 3 }),
            // From then on its founding has a row of its own.
            ("Start Over, the system asks", asking(.startOver, isRunning: true, status: gone) {
                $0.undecidedCount = 3
                $0.question?.isAuthenticating = true
            }),
            ("Start Over failed", asking(.startOver, failure: .stopped(.iCloud), status: gone)),
            ("library gone, Leave", asking(.leave(.asked), status: gone)),
            ("another account", waiting(.accountChanged)),
            ("another account, Leave", waiting(.accountChanged, .init(subject: .leave(.asked)))),
            ("another account, leaving", waiting(.accountChanged, .init(subject: .leave(.asked), isRunning: true))),
            ("another account, not left", waiting(.accountChanged, .init(subject: .leave(.failed), failure: .other))),
            ("no account", waiting(.noAccount)),
            ("restricted", waiting(.restricted)),
            ("Leave, iCloud not available", waiting(.temporarilyUnavailable, .init(subject: .leave(.unsent(["Deploy Key"], count: 1))))),
            ("Leave failed, no status", asking(.leave(.failed), failure: .stopped(.iCloud), others: { $0.state = .running(nil) })),
            ("unreadable", values(.unreadable)),
            ("unreadable, Leave", values(.unreadable) { $0.library?.question = .init(subject: .leave(.asked)) }),
        ]
    }

    private static func recoveryKeys() -> [(name: String, values: SyncSettingsValues)] {
        func key(isInICloud: Bool = true, isSaved: Bool = true) -> SyncSettingsValues {
            member { $0.recoveryKey = .set(.init(setter: Base.digest(0), isInICloud: isInICloud, isSaved: isSaved)) }
        }
        return [
            ("no key", member { $0.recoveryKey = .notSet }),
            ("no key, offered", member { ($0.recoveryKey, $0.offersRecoveryKey) = (.notSet, true) }),
            ("key not read yet", member { $0.recoveryKey = .unknown }),
            ("key", key()),
            ("key, not in iCloud yet", key(isInICloud: false)),
            ("key, not saved", key(isSaved: false)),
            ("key, not saved, not in iCloud yet", key(isInICloud: false, isSaved: false)),
            ("remove the key", asking(.removeRecoveryKey)),
            ("removing the key", asking(.removeRecoveryKey, isRunning: true)),
            ("remove the key failed", asking(.removeRecoveryKey, failure: .authenticationFailed)),
        ]
    }

    private static func waysOut() -> [(name: String, values: SyncSettingsValues)] {
        let waitingToSend = Base.status { $0.waitingCount = 1_000 }
        func ownKey(_ library: inout SyncLibraryValues) { library.recoveryKey = .set(SyncSetRecoveryKey(setter: Base.digest(0))) }
        return [
            ("a Mac is being removed", member { $0.removals = [Base.digest(2): .running] }),
            ("a Remove that failed", member { $0.removals = [Base.digest(1): .failed(.stopped(.iCloud))] }),
            ("a Mac left", member { $0.departures = [departure(3, "iMac")] }),
            ("two Macs left", member { $0.departures = [departure(3, longName), departure(4, nil)] }),
            ("a Mac left, answered", asking(.departure(Base.digest(3), .lostOrOutOfControl), isRunning: true) {
                $0.departures = [departure(3, "iMac")]
            }),
            ("a Mac left, answer failed", asking(.departure(Base.digest(3), .replacedOrReset), failure: .other) {
                $0.departures = [departure(3, "iMac")]
            }),
            ("after a restore", member { $0.oldLibrary = [studio, air, mini] }),
            ("deleting the old library", asking(.oldLibrary, isRunning: true) { $0.oldLibrary = [studio, air] }),
            ("old library not deleted", asking(.oldLibrary, failure: .stopped(.iCloud)) { $0.oldLibrary = [studio, air] }),
            ("Leave", asking(.leave(.asked))),
            ("Leave, one Mac without a key", asking(.leave(.asked), { $0.recoveryKey = .notSet }, others: twoMacs)),
            ("Leave, this Mac's key", asking(.leave(.asked), ownKey)),
            ("Leave, this Mac's key, one Mac stays", asking(.leave(.asked), ownKey, others: twoMacs)),
            ("Leave, on this Mac only", asking(.leave(.asked), status: Base.status { $0.isOverQuota = true })),
            ("leaving", asking(.leave(.asked), isRunning: true)),
            ("Leave, 3 not sent",
             asking(.leave(.unsent(["Deploy Key", "OpenAI API", "Staging Database"], count: 3)), status: waitingToSend)),
            ("Leave, 1,000 not sent", asking(.leave(.unsent(names(1_000), count: 1_000)), status: waitingToSend)),
            ("Leave, 3 not sent, one name", asking(.leave(.unsent(["Deploy Key"], count: 3)), status: waitingToSend)),
            ("Leave, 1 not sent, this Mac's key", asking(.leave(.unsent(["Deploy Key"], count: 1)), ownKey)),
            ("Leave, names unknown", asking(.leave(.unsent([], count: 2)), status: waitingToSend)),
            ("leaving anyway", asking(.leave(.unsent(["Deploy Key"], count: 1)), isRunning: true)),
            ("Leave failed", asking(.leave(.failed), failure: .stopped(.notResponding))),
            ("Leave failed, tried again", asking(.leave(.asked), isRunning: true)),
            ("delete the library", asking(.deleteLibrary)),
            ("delete the library, the system asks", asking(.deleteLibrary, isRunning: true) { $0.question?.isAuthenticating = true }),
            ("deleting the library", asking(.deleteLibrary, isRunning: true)),
            ("library not deleted", asking(.deleteLibrary, failure: .refused(.device(.iCloudUnavailable)))),
            ("storage full", member(Base.status { ($0.isOverQuota, $0.waitingCount) = (true, 1) })),
            ("update needed", member(Base.status { $0.needsNewerVersion = true })),
            ("not responding", member(Base.status { $0.fetchFailure = .notResponding })),
            ("frozen by a fork", member(Base.status { $0.freeze = .fork })),
            ("frozen, another history", member(Base.status { $0.freeze = .differs })),
            ("an Add has begun", member(others: { $0.begun = SyncBegun(step: .adding(mac: "iMac")) })),
            ("this Mac alone", member(others: onlyThisMac)),
            ("eight members", member(others: {
                $0.admissions = Base.admissions([studio, air, mini, "iMac", "Mac Pro", "Office Mac", "Travel Mac", "Test Mac"])
            })),
        ]
    }

    /// All that can stand there together, with the question that has the most to say.
    static func everything(names: [String]) -> SyncSettingsValues {
        var values = Base.group().first { $0.name == "every notice at once" }!.values
        values.admissions = Base.admissions(names)
        values.library = SyncLibraryValues(
            flows: flows, recoveryKey: .set(SyncSetRecoveryKey(setter: Base.digest(1), isInICloud: false)),
            removals: [Base.digest(1): .failed(.stopped(.iCloud)), Base.digest(2): .running],
            departures: [departure(3, "iMac"), departure(4, "Mac Pro")], oldLibrary: names,
            question: SyncQuestion(subject: .leave(.failed), failure: .stopped(.iCloud)))
        return values
    }

    // MARK: Remove a Mac

    static func remove(_ stage: SyncRemoveValues.Stage = .confirming, _ mac: String = air,
                       _ change: (inout SyncRemoveValues) -> Void = { _ in }) -> SyncRemoveValues {
        var values = SyncRemoveValues(mac: mac, stage: stage, canReplaceKey: true)
        change(&values)
        return values
    }

    static func removeScreens() -> [(name: String, values: SyncRemoveValues, entry: String)] {
        func choosing(_ choice: SyncRecoveryKeyChoice, leavesOne: Bool = false) -> SyncRemoveValues {
            remove { ($0.recoveryKey, $0.choice, $0.leavesOneMember) = (.setByAnother, choice, leavesOne) }
        }
        let sixMacs = ["Mac Pro", "Office Mac", "Travel Mac", "Test Mac", "iMac", longName]
        return [
            ("lost or not", remove(.asking), ""),
            ("lost or not, not known yet", remove(.asking) { $0.isReviewed = false }, ""),
            ("lost or not, can't begin", remove(.asking) { $0.failure = .stopped(.needsNewerVersion) }, ""),
            ("confirm", remove(), ""),
            ("confirm, its key", remove { $0.recoveryKey = .setByThatMac }, ""),
            ("confirm, keep the key", choosing(.keep), ""),
            ("confirm, clear the key", choosing(.clear), ""),
            ("confirm, replace the key", choosing(.replace), ""),
            ("confirm, no replacement", remove { ($0.recoveryKey, $0.canReplaceKey) = (.setByAnother, false) }, ""),
            ("one Mac stays, no key", remove { $0.leavesOneMember = true }, ""),
            ("one Mac stays, its key", remove { ($0.recoveryKey, $0.leavesOneMember) = (.setByThatMac, true) }, ""),
            ("one Mac stays, keep the key", choosing(.keep, leavesOne: true), ""),
            ("one Mac stays, clear the key", choosing(.clear, leavesOne: true), ""),
            ("it added one Mac", remove { $0.added = [mini] }, ""),
            ("it added six Macs", remove(.confirming, longName) { ($0.added, $0.recoveryKey) = (sixMacs, .setByAnother) }, ""),
            ("confirm, changed", remove { ($0.added, $0.recoveryKey, $0.isChanged) = ([mini], .setByAnother, true) }, ""),
            ("authenticating", remove { ($0.recoveryKey, $0.isAuthenticating) = (.setByAnother, true) }, ""),
            ("authentication cancelled", remove { ($0.recoveryKey, $0.failure) = (.setByAnother, .authenticationCancelled) }, ""),
            ("failed", remove { ($0.recoveryKey, $0.failure) = (.setByAnother, .stopped(.iCloud)) }, ""),
            ("removing", remove(.removing), ""),
            ("removing, new key", remove(.removing) { ($0.recoveryKey, $0.choice) = (.setByAnother, .replace) }, ""),
            ("new key", remove(.recoveryKey(newKey())), ""),
            ("new key, no connection", remove(.recoveryKey(.failed(.refused(.device(.iCloudUnavailable))))), ""),
            ("offer", remove(.recoveryKey(.offer)), ""),
        ]
    }

    // MARK: The recovery key

    static func newKey(isConfirmed: Bool = false, _ failure: SyncFailure? = nil) -> SyncRecoveryKeyStage {
        .key(SyncShownRecoveryKey(key: key, isConfirmed: isConfirmed, failure: failure))
    }

    static func keyScreens() -> [(name: String, stage: SyncRecoveryKeyStage, entry: String)] {
        [
            ("offer", .offer, ""),
            ("at work", .working, ""),
            ("failed", .failed(.stopped(.iCloud)), ""),
            ("failed for good", .failed(.stopped(.libraryGone)), ""),
            ("failed, no connection", .failed(.refused(.device(.iCloudUnavailable))), ""),
            ("failed, authentication", .failed(.authenticationFailed), ""),
            ("failed, other", .failed(.other), ""),
            ("new key", newKey(), ""),
            ("new key, another group typed", newKey(), "10P3"),
            ("new key, last group typed", newKey(isConfirmed: true), lastGroup),
            ("new key, not saved", newKey(isConfirmed: true, .other), lastGroup),
            ("key overtaken", .overtaken, ""),
        ]
    }

    // MARK: Restore from iCloud

    static func restore(_ stage: SyncRestoreValues.Stage, isAuthenticating: Bool = false,
                        _ failure: SyncFailure? = nil) -> SyncRestoreValues {
        SyncRestoreValues(stage: stage, isAuthenticating: isAuthenticating, failure: failure)
    }

    static let preview = SyncRestoreCounts(replaced: 9, added: 14)
    static let onePreview = SyncRestoreCounts(replaced: 1, added: 1, missing: 1, conflicts: 1, needingUpdate: 1, undecided: 1)
    static let fullPreview = SyncRestoreCounts(replaced: 1_000, added: 1_000, missing: 3, conflicts: 2, needingUpdate: 4,
                                                undecided: 5)

    /// `key` is what is typed on the first screen, and `entry` the last group of the new one.
    static func restoreScreens() -> [(name: String, values: SyncRestoreValues, key: String, entry: String)] {
        let typed = key.groupedText
        let eight = ["Mac Pro", "Office Mac", "Travel Mac", "Test Mac", "iMac", studio, air, longName]
        func library(_ macs: [String]) -> SyncRestoreValues { restore(.library(.init(macs: macs, lastActive: Base.synced))) }
        return [
            ("key", restore(.key(nil)), "", ""),
            ("key, typed", restore(.key(nil)), typed, ""),
            ("key, typo", restore(.key(.typo)), "W38E-HK2V", ""),
            ("key, opens nothing", restore(.key(.opensNothing)), typed, ""),
            ("key, replaced", restore(.key(.replaced(Base.synced))), typed, ""),
            ("key, failed", restore(.key(nil), .stopped(.iCloud)), typed, ""),
            ("reading", restore(.reading), typed, ""),
            ("library", library([studio, air, mini]), "", ""),
            ("library of one Mac", library([studio]), "", ""),
            ("library of eight Macs", library(eight), "", ""),
            ("library without a Mac", library([]), "", ""),
            ("preview", restore(.preview(preview, isChanged: false)), "", ""),
            ("preview, replaces nothing", restore(.preview(.init(added: 14), isChanged: false)), "", ""),
            ("preview, replaces one", restore(.preview(onePreview, isChanged: false)), "", ""),
            ("preview, replaces 1,000", restore(.preview(fullPreview, isChanged: false)), "", ""),
            ("preview, adds nothing", restore(.preview(.init(replaced: 9, missing: 2), isChanged: false)), "", ""),
            ("preview, changed", restore(.preview(fullPreview, isChanged: true)), "", ""),
            ("preview, authenticating", restore(.preview(preview, isChanged: false), isAuthenticating: true), "", ""),
            ("preview, authentication cancelled", restore(.preview(preview, isChanged: false), .authenticationCancelled), "", ""),
            ("preview, failed", restore(.preview(preview, isChanged: false), .stopped(.iCloud)), "", ""),
            ("replacing", restore(.replacing), "", ""),
            ("founding stopped", restore(.foundingStopped), "", ""),
            ("restored, offer", restore(.recoveryKey(.offer)), "", ""),
            ("restored, at work", restore(.recoveryKey(.working)), "", ""),
            ("restored, new key", restore(.recoveryKey(newKey())), "", ""),
        ]
    }
}

extension SyncSettingsPresentation.Row {
    /// A row in which something can be clicked, so another row has to stand in the group (#299).
    var hasControl: Bool {
        switch self {
        case .start, .decisions, .notice, .setAside, .allowRemote, .libraryGone, .question, .recoveryKey, .library: true
        case .status(_, let add): add != nil
        case .begun(_, _, let buttons): buttons != .none && buttons != .working
        case .member(let member): if case .button? = member.removal { true } else { false }
        case .intro, .text, .notSynced, .unreadable: false
        }
    }

    /// The buttons that `SyncSettingsValues.library` brings.
    var libraryButtons: [SyncGroupButton] {
        switch self {
        case .start(_, let beside), .notice(_, _, let beside): beside
        case .libraryGone(_, let button): [button]
        case .question(_, let buttons), .recoveryKey(_, _, let buttons), .library(let buttons): buttons
        case .member(let member): if case .button(let button)? = member.removal { [button] } else { [] }
        case .intro, .status, .begun, .decisions, .text, .notSynced, .setAside, .unreadable, .allowRemote: []
        }
    }
}
