import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the sync group and its two sheets say for the values they are given (#499; credential-sync spec → Mac App and copy).
@MainActor
final class SyncPresentationTests: AskKeyAppTestCase {
    typealias States = SyncScreenStates
    private typealias Row = SyncSettingsPresentation.Row

    override func setUp() {
        super.setUp()
        AppLanguage.current = "en"
    }

    override func tearDown() {
        AppLanguage.current = "en"
        super.tearDown()
    }

    private func rows(_ values: SyncSettingsValues) -> [Row] { SyncSettingsPresentation(values).rows }

    private func rows(_ change: (inout SyncStatus) -> Void) -> [Row] { rows(States.member(States.status(change))) }

    /// The lines of the first row, and whether **Add a Mac to Sync…** can be clicked; nil without the button.
    private func status(_ rows: [Row]) -> (lines: [String], canAdd: Bool?)? {
        guard case .status(let lines, let add)? = rows.first else { return nil }
        return (lines.map(\.text), add?.choosesList == true ? nil : add?.isEnabled)
    }

    /// Whether **Choose…** stands in the place of **Add a Mac to Sync…**.
    private func choosesList(_ rows: [Row]) -> Bool {
        if case .status(_, let add?)? = rows.first { add.choosesList && add.isEnabled } else { false }
    }

    func line(_ text: String, isWarning: Bool = false) -> SyncSettingsPresentation.Line { .init(text: text, isWarning: isWarning) }

    private func memberDetails(_ rows: [Row]) -> [String?] {
        rows.compactMap { if case .member(let member) = $0 { .some(member.detail) } else { nil } }
    }

    private var date: String { DevicesPresentation.date(States.synced, time: true) }

    // MARK: The group

    func testNothingIsOfferedBeforeItIsKnownThatThisMacIsInNoLibrary() {
        XCTAssertEqual(rows(States.values(.undetermined)), [])
        // What has begun is still being read.
        XCTAssertEqual(rows(States.values(.unfinished)), [])
    }

    func testAMacInNoLibraryMayBeginWhereverAPhoneCouldBePaired() {
        let intro = Row.intro("Keep the same credentials on your Macs. Each needs macOS 26 or later and the same Apple Account.")
        for state in [SyncServicesState.noLibrary, .ended(.left)] {
            XCTAssertEqual(rows(States.values(state)), [intro, .start(isEnabled: true)])
        }
        let all: [DeviceServicesAvailability] = [.notConfigured, .loading, .ready, .secureEnclaveUnavailable, .identityUnusable,
                                                 .listRefused, .storageUnavailable]
        for availability in all {
            for account in [DeviceAccountStatus.unknown, .available, .accountChanged, .noAccount] {
                for isPairing in [false, true] {
                    let values = States.values(.noLibrary) {
                        ($0.availability, $0.account, $0.isPairing) = (availability, account, isPairing)
                    }
                    let canPair = DevicesPresentation.canPair(availability: availability, account: account, deviceCount: 0,
                                                              isPairing: isPairing)
                    XCTAssertEqual(rows(values), [intro, .start(isEnabled: canPair)])
                }
            }
        }
    }

    func testTheEndOfAMembershipIsSaidUntilItIsDismissed() {
        let start = rows(States.values(.noLibrary))
        let admissions = States.removed(States.admissions([States.studio, States.air]), 1, by: 0)
        var removed = States.values(.ended(.removed)) { ($0.admissions, $0.ownAdmission) = (admissions, States.digest(1)) }
        XCTAssertEqual(rows(removed), [.notice("“Mac Studio” removed this Mac from sync.", .end)] + start)
        removed.isEndDismissed = true
        XCTAssertEqual(rows(removed), start)
        // The Mac that did it has left since: its name comes from the admissions all the same.
        var later = States.values(.ended(.removed)) {
            ($0.admissions, $0.ownAdmission) = (States.removed(admissions, 0, by: 1), States.digest(1))
        }
        XCTAssertEqual(rows(later).first, .notice("“Mac Studio” removed this Mac from sync.", .end))
        // Nobody knows who did it.
        later.admissions = []
        XCTAssertEqual(rows(later).first, .notice("Sync has stopped.", .end))
        XCTAssertEqual(rows(States.values(.ended(.reset))),
                       [.notice("This Mac's identity was reset. Remove its old entry on another Mac.", .end)] + start)
        XCTAssertEqual(rows(States.values(.noLibrary) { $0.declinedBy = States.studio }),
                       [.notice("“Mac Studio” didn't add this Mac.", .declined)] + start)
    }

    /// Each has a **Dismiss** of its own.
    func testAfterARemovalTheOthersNoticesStay() {
        var removed = States.group().first { $0.name == "removed, with other notices" }!.values
        let start = rows(States.values(.noLibrary))
        let others: [Row] = [.notice("“Mac mini” joined sync.", .notice(.joined(States.digest(2)))),
                             .notice("“Mac Studio” changed the recovery key.", .notice(States.recoveryKeyChanged(by: 0)))]
        XCTAssertEqual(rows(removed), [.notice("“Mac Studio” removed this Mac from sync.", .end)] + others + start)
        removed.isEndDismissed = true
        XCTAssertEqual(rows(removed), others + start)
        removed.notices.removeFirst()
        XCTAssertEqual(rows(removed), others.dropFirst() + start)
        for state in [SyncServicesState.ended(.left), .ended(.reset), .noLibrary] {
            removed.state = state
            XCTAssertEqual(rows(removed), start, "\(state)")
        }
    }

    func testWhatCannotBeReadStandsAlone() {
        XCTAssertEqual(rows(States.values(.storageUnavailable)),
                       [.status([.init(text: "Sync is unavailable: the library couldn't be updated.", isWarning: true)], add: nil)])
        XCTAssertEqual(rows(States.values(.unreadable)),
                       [.status([.init(text: "This Mac's sync data couldn't be read.", isWarning: true)], add: nil)])
    }

    func testAMemberThatDoesNotSyncSaysWhyAboveItsMembers() {
        for (account, line) in [(DeviceAccountStatus.accountChanged, "This Mac uses a different Apple Account, so sync stopped."),
                                (.noAccount, "Sync is waiting for iCloud."), (.restricted, "Sync is waiting for iCloud."),
                                (.temporarilyUnavailable, "Sync is waiting for iCloud.")] {
            let shown = rows(States.waiting(account))
            XCTAssertEqual(status(shown)?.lines, [line])
            XCTAssertNil(status(shown)?.canAdd ?? nil, "a Mac that does not sync adds no other")
            XCTAssertEqual(shown.count, 4)
        }
        // A moment, or for as long as the device services are closed.
        let availabilities: [(DeviceServicesAvailability, [String]?)] = [
            (.ready, nil), (.loading, nil), (.notConfigured, ["Sync has stopped."]), (.identityUnusable, ["Sync has stopped."]),
            (.listRefused, ["Sync has stopped."]), (.storageUnavailable, ["Sync has stopped."]),
            (.secureEnclaveUnavailable, ["Sync has stopped."]),
        ]
        for (availability, lines) in availabilities {
            let shown = rows(States.waiting(.unknown) { $0.availability = availability })
            XCTAssertEqual(status(shown)?.lines, lines)
            XCTAssertEqual(memberDetails(shown).count, 3)
        }
    }

    func testTheMembersNameWhoAddedThem() {
        let admitted = DevicesPresentation.date(States.admissions(["", "", ""])[2].admittedAt, time: false)
        let shown = rows(States.member(States.status { $0.unreadableHeads = [States.digest(2)] }) {
            // This Mac added the last one, and the founder has left.
            $0.admissions = States.removed($0.admissions, 0, by: 1)
            $0.ownAdmission = States.digest(1)
        })
        let first = DevicesPresentation.date(States.admissions(["", ""])[1].admittedAt, time: false)
        XCTAssertEqual(memberDetails(shown), ["This Mac · Added by Mac Studio on \(first)",
                                              "Added by MacBook Air on \(admitted) · Not updated yet"])
        // A head that does not open and one from before the last statement come to the same, also while no status is there.
        for values in [States.member(States.status { $0.unreadableHeads = [States.digest(2)] }), States.member(nil), States.waiting(.noAccount)] {
            var values = values
            values.behind = [States.digest(1)]
            let isRead = values.state != .running(nil) && values.state != .waiting(.noAccount)
            XCTAssertEqual(memberDetails(rows(values)).map { $0?.hasSuffix("Not updated yet") }, [false, true, isRead])
        }
        // A founder has nobody who added it.
        XCTAssertEqual(memberDetails(rows(States.member(nil))).first, "This Mac")
        XCTAssertEqual(memberDetails(rows(States.member(nil) { $0.ownAdmission = States.digest(1) })).first, .some(nil))
        // The order of the chain, whatever order the admissions come in.
        XCTAssertEqual(rows(States.member(nil) { $0.admissions.reverse() }), rows(States.member(nil)))
    }

    /// One line at most stands above the status, and it turns **Add a Mac to Sync…** off.
    func testTheMostPressingLineComesFirst() {
        let problems: [(String, (inout SyncStatus) -> Void)] = [
            ("The synced library is gone from iCloud.", { $0.fetchFailure = .zoneMissing }),
            ("This library needs a newer Ask Key.", { $0.needsNewerVersion = true }),
            ("Sync stopped responding. Quit and reopen Ask Key.", { $0.fetchFailure = .notResponding }),
            ("Sync is paused: the Mac list split.", { $0.freeze = .fork }),
            ("iCloud storage is full. Changes are waiting.", { $0.isOverQuota = true }),
            ("Sync is unavailable: the library couldn't be updated.", { $0.isStorageFailing = true }),
            ("This Mac's sync data couldn't be read.", { $0.isCounterMarkRefused = true }),
        ]
        for (index, problem) in problems.enumerated() {
            let shown = rows { status in
                // This one and all that are less pressing, one of them from the other call.
                for later in problems[index...].reversed() { later.1(&status) }
                status.lastSync = nil
            }
            XCTAssertEqual(status(shown)?.lines, [problem.0])
            XCTAssertEqual(status(shown)?.canAdd, problem.0.contains("split") ? nil : false)
        }
        XCTAssertEqual(status(rows { _ in })?.canAdd, true)
        // What only the network or a wait explains is no line.
        for failure in [SyncTransportError.networkUnavailable, .timedOut, .cancelled, .accountUnavailable, .rateLimited(retryAfter: 9),
                        .stalePermit, .other] {
            XCTAssertEqual(status(rows { $0.fetchFailure = failure })?.lines, ["Synced \(date)"])
        }
    }

    func testAFrozenMacNeverSaysThatItSynced() {
        let withheld = "This Mac may have been removed, or changes are being held back."
        for (reason, sentence) in [(SyncFreezeReason.fork, "Sync is paused: the Mac list split."), (.differs, withheld), (.ahead, withheld),
                                   (.unopened, withheld)] {
            let shown = rows { ($0.freeze, $0.waitingCount) = (reason, 2) }
            XCTAssertEqual(status(shown)?.lines, [sentence, "2 changes waiting to send"])
            // Only at a fork is there something that the person can do.
            XCTAssertEqual(status(shown)?.canAdd, reason == .fork ? nil : false)
            XCTAssertEqual(choosesList(shown), reason == .fork)
            XCTAssertEqual(status(rows { ($0.freeze, $0.lastSync) = (reason, nil) })?.lines, [sentence])
            // The library is gone, so nothing can be chosen.
            XCTAssertFalse(choosesList(rows { ($0.freeze, $0.fetchFailure) = (reason, .zoneMissing) }))
        }
    }

    func testTheStatusCountsWhatIsStillOnItsWay() {
        XCTAssertEqual(status(rows { $0.waitingCount = 1 })?.lines, ["Synced \(date) · 1 change waiting to send"])
        XCTAssertEqual(status(rows { $0.lastSync = nil })?.lines, ["Getting the library…"])
        XCTAssertEqual(status(rows { ($0.lastSync, $0.waitingCount) = (nil, 2) })?.lines, ["2 changes waiting to send"])
        let shown = rows(States.member(States.status { ($0.waitingCount, $0.notSynced) = (7, States.notSynced) }) {
            $0.credentials = States.labels
        })
        // Three go nowhere by themselves; the slow one and the one that waits for a decision still count.
        XCTAssertEqual(status(shown)?.lines, ["Synced \(date) · 4 changes waiting to send"])
        XCTAssertEqual(status(rows { ($0.waitingCount, $0.isSlow) = (0, true) })?.lines,
                       ["Synced \(date)", "Still receiving changes: the connection is slow."])
        for failure in [SyncTransportError.zoneMissing, .notResponding] {
            let lines = status(rows { ($0.fetchFailure, $0.isSlow) = (failure, true) })?.lines
            XCTAssertEqual(lines?.contains("Still receiving changes: the connection is slow."), false)
        }
    }

    func testAnEighthMacIsTheLast() {
        let names = (1...8).map { "Mac \($0)" }
        let seven = status(rows(States.member(States.status()) { $0.admissions = States.admissions(Array(names.dropLast())) }))
        XCTAssertEqual(seven?.canAdd, true)
        XCTAssertEqual(seven?.lines, ["Synced \(date)"])
        let eight = status(rows(States.member(States.status()) { $0.admissions = States.admissions(names) }))
        XCTAssertEqual(eight?.canAdd, false)
        XCTAssertEqual(eight?.lines, ["Synced \(date)", "Sync already has 8 Macs."])
        // One of them has left.
        let left = status(rows(States.member(States.status()) {
            $0.admissions = States.removed(States.admissions(names), 3, by: 0)
        }))
        XCTAssertEqual(left?.canAdd, true)
    }

    func testWhatStandsBelowTheMembersComesInOneOrder() {
        let everything = States.group().first { $0.name == "every notice at once" }!.values
        XCTAssertEqual(Array(rows(everything).dropFirst(4)), [
            .begun(line("“iMac” isn't added yet."), stop: nil, .continueAdd(isEnabled: true)),
            .notice("“Mac mini” joined sync.", .notice(.joined(States.digest(2)))),
            .notice("“MacBook Air” changed the recovery key.", .notice(States.recoveryKeyChanged(by: 1))),
            .notice("This Mac was restored from an older copy and has caught up.", .notice(.restoredFromOlderCopy)),
            .text("Changes from “MacBook Air” haven't arrived."), .text("Changes from “Mac mini” haven't arrived."),
            .text("2 changes need a newer Ask Key."),
            .notSynced([
                .init(id: "mapping-DYLD_INSERT_LIBRARIES", title: "Not synced: change the mapping DYLD_INSERT_LIBRARIES.",
                      names: ["Deploy Key"]),
                .init(id: "too-large", title: "Not synced: too large.", names: ["Client Certificate", "Service Account"]),
                .init(id: "slow", title: "Not synced yet: the connection is too slow.", names: ["Model Archive"]),
            ]),
            .setAside("1 record couldn't be opened and may have been tampered with."),
            .unreadable("Some items couldn't be read or saved, so they don't sync.", names: ["Staging Database"]),
            .allowRemote(SyncAllowRemotePresentation(.on)),
        ])
        XCTAssertEqual(status(rows(everything))?.canAdd, false, "this Mac keeps one enrollment at a time")
        XCTAssertTrue(rows { ($0.newerFormatCount, $0.setAsideCount) = (1, 3) }.contains(.text("1 change needs a newer Ask Key.")))
    }

    /// Whatever the state is, until the person dismisses them.
    func testANoticeStaysWhileNothingSyncs() {
        let notices: [Row] = [.notice("“Mac mini” joined sync.", .notice(.joined(States.digest(2)))),
                              .notice("“MacBook Air” changed the recovery key.", .notice(States.recoveryKeyChanged(by: 1)))]
        for values in [States.waiting(.accountChanged), States.waiting(.unknown), States.member(nil), States.member(States.status())] {
            var values = values
            let without = rows(values)
            values.notices = [.joined(States.digest(2)), States.recoveryKeyChanged(by: 1)]
            XCTAssertEqual(rows(values).filter { !without.contains($0) }, notices)
            values.begun = SyncBegun(step: .adding(mac: "iMac"))
            let kinds = rows(values).compactMap { row in
                switch row {
                case .member: "member"
                case .begun: "begun"
                case .notice: "notice"
                default: nil
                }
            }
            XCTAssertEqual(kinds, ["member", "member", "member", "begun", "notice", "notice"])
        }
        // Without its members, a notice would be the group's only row (#299).
        let alone = States.member(nil) { ($0.admissions, $0.notices) = ([], [.restoredFromOlderCopy]) }
        XCTAssertEqual(rows(alone), [])
    }

    /// It says that this Mac has caught up, so it waits until the group says that it has synced.
    func testAnOlderCopyIsSaidOnceThisMacHasSynced() {
        let notice = Row.notice("This Mac was restored from an older copy and has caught up.", .notice(.restoredFromOlderCopy))
        func isSaid(_ values: SyncSettingsValues) -> Bool {
            var values = values
            values.notices = [.restoredFromOlderCopy]
            return rows(values).contains(notice)
        }
        XCTAssertTrue(isSaid(States.member(States.status { $0.waitingCount = 1 })))
        let changes: [(String, (inout SyncStatus) -> Void)] = [
            ("a failed fetch", { $0.fetchFailure = .networkUnavailable }), ("the first fetch", { $0.lastSync = nil }),
            ("a slow one", { $0.isSlow = true }), ("a fork", { $0.freeze = .fork }), ("the library is gone", { $0.fetchFailure = .zoneMissing }),
            ("the storage fails", { $0.isStorageFailing = true }), ("an update is needed", { $0.needsNewerVersion = true }),
        ]
        for (name, change) in changes { XCTAssertFalse(isSaid(States.member(States.status(change))), name) }
        XCTAssertFalse(isSaid(States.member(nil)))
        XCTAssertFalse(isSaid(States.waiting(.noAccount)))
    }

    func testAMacThatLeftIsStillNamed() {
        let shown = rows(States.member(States.status { $0.missingChanges = [States.digest(2)] }) {
            $0.admissions = States.removed($0.admissions, 2, by: 0)
        })
        XCTAssertTrue(shown.contains(.text("Changes from “Mac mini” haven't arrived.")))
        XCTAssertEqual(memberDetails(shown).count, 2)
    }

    /// One line stands for everything that does not open or apply, and nothing else brings it.
    func testEachThingThatDoesNotOpenBringsTheSameLine() {
        let line = Row.unreadable("Some items couldn't be read or saved, so they don't sync.", names: [])
        let changes: [(inout SyncStatus) -> Void] = [
            { $0.failing = ["SYNTHETIC-RECORD"] }, { $0.failedOfferCount = 1 }, { $0.unreadableItems = [.init(itemID: nil, credentialID: nil)] },
            { $0.unreadableHolds = [.random()] }, { $0.unreadableSendCount = 1 }, { $0.isBuildFailing = true },
        ]
        for change in changes { XCTAssertEqual(rows(change).filter { $0 == line }, [line]) }
        let others = rows {
            ($0.undecidedCount, $0.setAsideCount, $0.newerFormatCount, $0.unreadableHeads) = (3, 1, 1, [States.digest(1)])
        }
        XCTAssertFalse(others.contains(line))
    }

    func testUseAllowFromOtherMacsSaysWhenItCannotBeRead() {
        let explanation = "A synced Allow lets a program an agent chooses use the credential without asking."
        for (value, isOn) in [(SyncAllowRemoteValue.on, true), (.off, false)] {
            let shown = SyncAllowRemotePresentation(value)
            XCTAssertEqual(shown.isOn, isOn)
            XCTAssertEqual(shown.note, .init(text: explanation, isWarning: false))
        }
        for value in [SyncAllowRemoteValue.missing, .refused, .otherLibrary] {
            let shown = SyncAllowRemotePresentation(value)
            XCTAssertFalse(shown.isOn)
            XCTAssertEqual(shown.note, .init(text: "This setting couldn't be read, so it's off.", isWarning: true))
        }
    }

    // MARK: What has begun

    func testWhatHasBegunIsOneLineWithItsButtons() {
        let intro = rows(States.values(.noLibrary))[0]
        let steps: [(SyncBegun.Step, String, SyncSettingsPresentation.BegunButtons)] = [
            (.adding(mac: States.air), "“MacBook Air” isn't added yet.", .continueAdd(isEnabled: true)),
            (.cancellingAdd, "Cancelling…", .cancelAgain(isEnabled: true)),
            (.joining(.waiting(.add)), "Waiting for the other Mac", .cancel),
            (.joining(.waiting(.library)), "Getting the library…", .cancel),
            (.joining(.waiting(.changes(from: States.studio))), "Changes from “Mac Studio” haven't arrived.", .cancel),
            (.joining(.planReady(addedBy: States.studio)), "“Mac Studio” added this Mac.", .reviewMerge),
            (.joining(.waiting(.merge)), "Merging…", .cancel),
            (.joining(.leaving), "Cancelling…", .none),
        ]
        let split = line("Sync is paused: the Mac list split.", isWarning: true)
        for (step, text, buttons) in steps {
            // The binding may not be written yet, or an earlier one may have ended.
            for state in [SyncServicesState.unfinished, .noLibrary, .ended(.removed)] {
                XCTAssertEqual(rows(States.values(state) { $0.begun = SyncBegun(step: step) }),
                               [intro, .begun(line(text), stop: nil, buttons)])
                // A join waits for the choice, whether it goes on or is taken back. Nothing else offers one.
                let atAFork: SyncSettingsPresentation.BegunButtons = switch step {
                case .joining(.waiting): .chooseList(canCancel: true)
                case .joining(.leaving): .chooseList(canCancel: false)
                default: buttons
                }
                XCTAssertEqual(rows(States.values(state) { $0.begun = SyncBegun(step: step, stop: .fork) }),
                               [intro, .begun(line(text), stop: split, atAFork)])
            }
        }
        XCTAssertEqual(rows(States.joining(.cancelled)), rows(States.values(.noLibrary)),
                       "a join taken back before its Add is as if it had never begun")
    }

    func testWhatStopsItIsSaidInTheWordsOfTheGroup() {
        for (stop, text) in [(SyncStop.otherAccount, "This Mac uses a different Apple Account, so sync stopped."),
                             (.iCloud, "Sync is waiting for iCloud."), (.needsNewerVersion, "This library needs a newer Ask Key."),
                             (.notResponding, "Sync stopped responding. Quit and reopen Ask Key."),
                             (.identityUnusable, "This Mac's device keys no longer work; reset the device identity in Settings."),
                             (.storageFull, "iCloud storage is full. Changes are waiting."),
                             (.libraryGone, "The synced library is gone from iCloud."), (.full, "Sync already has 8 Macs."),
                             (.fork, "Sync is paused: the Mac list split.")] {
            let shown = rows(States.values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: States.air), stop: stop) })
            // Waiting for iCloud passes by itself, so it is no warning.
            let reason = line(text, isWarning: stop != .iCloud)
            XCTAssertEqual(shown.last, .begun(line("“MacBook Air” isn't added yet."), stop: reason, .continueAdd(isEnabled: true)),
                           "nothing else tries again before this Mac is a member")
            XCTAssertEqual(SyncSheetPresentation(States.join(.waiting(.library), stop: stop)).feedback, reason)
        }
    }

    func testAnUnfinishedAddOfAMemberHasItsReasonOnce() {
        let begun = SyncBegun(step: .adding(mac: "iMac"), stop: .otherAccount)
        // The line above the members has said it.
        let stopped = Row.begun(line("“iMac” isn't added yet."), stop: nil, .continueAdd(isEnabled: false))
        XCTAssertEqual(rows(States.waiting(.accountChanged) { $0.begun = begun }).last, stopped)
        XCTAssertTrue(rows(States.member(States.status { $0.needsNewerVersion = true }) { $0.begun = begun }).contains(stopped))
        XCTAssertTrue(rows(States.member(States.status { $0.freeze = .fork }) { $0.begun = begun }).contains(stopped))
        // Nothing above says it: for a moment, and while nothing was read.
        let alone = Row.begun(line("“iMac” isn't added yet."), stop: line("This Mac uses a different Apple Account, so sync stopped.",
                                                                          isWarning: true), .continueAdd(isEnabled: false))
        for values in [States.waiting(.unknown), States.waiting(.available), States.member(nil), States.member(States.status())] {
            var values = values
            values.begun = begun
            XCTAssertTrue(rows(values).contains(alone))
            // Without its members the line would be a group's only row (#299).
            values.admissions = []
            XCTAssertFalse(rows(values).contains { if case .begun = $0 { true } else { false } })
        }
    }

    /// Before this Mac is a member nothing but another **Cancel** asks CloudKit again, once at a time.
    func testAFoundingThatIsBeingCancelledCanBeAskedAgain() {
        for isCancelling in [false, true] {
            let shown = rows(States.values(.unfinished) { $0.begun = SyncBegun(step: .cancellingAdd, stop: .iCloud, isCancelling: isCancelling) })
            XCTAssertEqual(shown.last, .begun(line("Cancelling…"), stop: line("Sync is waiting for iCloud."), .cancelAgain(isEnabled: !isCancelling)))
        }
    }

    func testAnAddForWhichThereIsNoRoomSaysItOnce() {
        let shown = rows(States.member(States.status()) {
            $0.admissions = States.admissions((1...8).map { "Mac \($0)" })
            $0.begun = SyncBegun(step: .adding(mac: "iMac"), stop: .full)
        })
        XCTAssertEqual(status(shown)?.lines.last, "Sync already has 8 Macs.")
        XCTAssertTrue(shown.contains(.begun(line("“iMac” isn't added yet."), stop: nil, .continueAdd(isEnabled: false))))
    }

    /// Every fetch asks again whether it came in time, so there is nothing to press, and nothing else may begin.
    func testAnAddOfAMemberThatIsBeingCancelled() {
        let shown = rows(States.member(States.status()) { $0.begun = SyncBegun(step: .cancellingAdd, stop: .notResponding) })
        XCTAssertEqual(status(shown)?.canAdd, false)
        XCTAssertTrue(shown.contains(.begun(line("Cancelling…"), stop: line("Sync stopped responding. Quit and reopen Ask Key.", isWarning: true), .none)))
    }

    /// The sheet waits for what passes by itself, and for nothing that the group has a sentence for.
    func testWhatKeepsSyncFromRunning() {
        func isStopped(_ state: SyncServicesState, _ availability: DeviceServicesAvailability = .ready) -> Bool {
            SyncSettingsPresentation.isStopped(state, availability: availability)
        }
        for state in [SyncServicesState.undetermined, .noLibrary, .unfinished, .running(nil), .running(States.status()),
                      .waiting(.unknown), .waiting(.available), .running(States.status { $0.fetchFailure = .networkUnavailable })] {
            XCTAssertFalse(isStopped(state), "\(state)")
        }
        for state in [SyncServicesState.storageUnavailable, .unreadable, .ended(.removed), .waiting(.noAccount), .waiting(.accountChanged),
                      .running(States.status { $0.isOverQuota = true }), .running(States.status { $0.freeze = .fork })] {
            XCTAssertTrue(isStopped(state), "\(state)")
        }
        XCTAssertTrue(isStopped(.waiting(.unknown), .identityUnusable), "the device services are closed")
    }

    // MARK: Both languages

    /// Every key that the sync sources say is in the catalog, in both languages.
    func testEveryStringHasBothLanguages() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AskKeyAppKit/Views/Settings")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix("Sync") }
        XCTAssertGreaterThan(files.count, 8)
        let literal = try NSRegularExpression(
            pattern: #"(?:appLocalized(?:Format)?\(\s*|localizedCount\(\s*|oneKey: |key = |warning\(|button\(|title: )"((?:[^"\\]|\\.)+)""#)
        let chinese = AppLanguage.table(language: "zh-Hans"), pseudo = AppLanguage.table(language: "qps-ploc")
        var keys = Set<String>()
        for file in files {
            let source = try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
            for match in literal.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
                keys.insert(String(source[Range(match.range(at: 1), in: source)!]))
            }
        }
        XCTAssertGreaterThan(keys.count, 70)
        // It has no word to translate.
        keys.remove("List separator")
        for key in keys {
            XCTAssertNotEqual(chinese[key] ?? key, key, key)
            XCTAssertEqual(pseudo[key], "[!!\(key)!!]")
        }
    }

    /// The words that the maintainer chose for this part, and those of the App that it takes over (#499).
    func testTheChineseWordsAreTheAppsOwn() {
        let words = [
            "Copy Link": "复制链接", "Add a Mac to Sync…": "添加 Mac…", "Add a Mac to Sync": "添加 Mac",
            "Synced %@": "上次同步：%@", "Enter the code shown on “%@”.": "输入“%@”上显示的配对码。",
            "Enter this code on “%@”.": "在“%@”上输入此配对码。", "Then enter the code it shows.": "然后输入它显示的配对码。",
            "Different settings; after the merge:": "设置不同，合并后：", "This Mac's sync data couldn't be read.": "无法读取本机的同步数据。",
            "Sync is waiting for iCloud.": "同步正在等待 iCloud。", "Sync has stopped.": "同步已停止。",
            "Some items couldn't be read or saved, so they don't sync.": "有些内容无法读取或保存，未同步。",
            "%lld undecided changes will be lost.": "%lld 项未决定的更改将丢失。", "“%@” isn't added yet.": "尚未添加“%@”。", "Adding “%@”…": "正在添加“%@”…", "“%@” didn't add this Mac.": "“%@”没有添加本机。",
            "This link has expired.": "此链接已过期。", "Merging…": "正在合并…", "Cancelling…": "正在取消…",
            "Out of the Recycle Bin": "移出回收站", "“%@” added this Mac.": "“%@”已添加本机。",
            "This Mac joined sync.": "本机已加入同步。", "“%@” joined sync.": "“%@”已加入同步。",
            "iCloud is signed out. Sign in with the same Apple Account as your other Mac.":
                "iCloud 已退出登录，请登录与另一台 Mac 相同的 Apple 账户。",
        ]
        let chinese = AppLanguage.table(language: "zh-Hans")
        for (key, value) in words { XCTAssertEqual(chinese[key], value) }
        // No screen says anything in English while the App is Chinese: its sentences all have Chinese text.
        for (name, sheet) in screens("zh-Hans") {
            for text in [sheet.title, sheet.message, sheet.feedback?.text].compactMap({ $0 }) {
                XCTAssertNotNil(text.range(of: #"\p{Han}"#, options: .regularExpression), "\(name): \(text)")
            }
        }
    }

    // MARK: #299

    /// On macOS 26 a button in a group with a single row got no clicks.
    func testAGroupWithAButtonOrASwitchHasMoreThanOneRow() {
        var withControls = 0
        for (name, values) in States.group() + States.decisionGroups() {
            let shown = rows(values)
            guard shown.contains(where: \.hasControl) else { continue }
            withControls += 1
            XCTAssertGreaterThan(shown.count, 1, name)
        }
        XCTAssertGreaterThan(withControls, 25)
    }
}
