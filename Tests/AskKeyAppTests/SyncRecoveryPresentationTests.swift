import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the recovery key and the ways out of a library add to the sync group (#513; credential-sync spec → Mac App and copy).
/// Their three sheets are in `SyncRecoveryPresentationTests+Sheets.swift`.
@MainActor
final class SyncRecoveryPresentationTests: AskKeyAppTestCase {
    typealias States = SyncRecoveryScreenStates
    typealias Base = SyncScreenStates
    private typealias Row = SyncSettingsPresentation.Row
    private typealias Line = SyncSettingsPresentation.Line
    private typealias Question = (text: [String], buttons: [SyncGroupButton])

    static let withoutKey = "Without a recovery key, a backup file is the only way back if every Mac is lost."
    private let leaving = "This Mac keeps its credentials and stops syncing."
    private let oldEntry = "Remove its old entry on another Mac."

    override func setUp() {
        super.setUp()
        AppLanguage.current = "en"
    }

    override func tearDown() {
        AppLanguage.current = "en"
        super.tearDown()
    }

    private func rows(_ values: SyncSettingsValues) -> [Row] { SyncSettingsPresentation(values).rows }

    private func buttons(_ values: SyncSettingsValues) -> [SyncGroupButton] { rows(values).flatMap(\.libraryButtons) }

    private func button(_ identifier: String, _ values: SyncSettingsValues) -> SyncGroupButton? {
        buttons(values).first { $0.identifier == identifier }
    }

    /// The texts and the buttons of the questions, the open one and those that stand there by themselves.
    private func questions(_ values: SyncSettingsValues) -> [Question] {
        rows(values).compactMap { row in
            guard case .question(let text, let buttons) = row else { return nil }
            return (text.components(separatedBy: "\n"), buttons)
        }
    }

    private func canAdd(_ values: SyncSettingsValues) -> Bool? {
        guard case .status(_, let add)? = rows(values).first else { return nil }
        return add?.isEnabled
    }

    private func recoveryKey(_ values: SyncSettingsValues) -> (title: String, lines: [Line], buttons: [String])? {
        rows(values).compactMap { row in
            guard case .recoveryKey(let title, let lines, let buttons) = row else { return nil }
            return (title, lines, buttons.map(\.title))
        }.first
    }

    private func line(_ text: String, isWarning: Bool = false) -> Line { .init(text: text, isWarning: isWarning) }

    // MARK: What is there

    /// Until its values are connected, the App shows the group exactly as before.
    func testWithoutItsValuesTheGroupGainsNothing() {
        for (name, values) in Base.group() {
            XCTAssertNil(values.library)
            for row in rows(values) {
                XCTAssertEqual(row.libraryButtons, [], name)
                switch row {
                case .libraryGone, .question, .recoveryKey, .library: XCTFail(name)
                case .member(let member):
                    XCTAssertNil(member.removal, name)
                    XCTAssertNil(member.failure, name)
                default: break
                }
            }
        }
    }

    func testRestoreStandsBesideTheTwoWaysIntoALibraryAndIsOnWithThem() {
        for (availability, isEnabled) in [(DeviceServicesAvailability.ready, true), (.loading, true), (.identityUnusable, false)] {
            let values = States.values(.noLibrary) { $0.availability = availability }
            XCTAssertEqual(rows(values).last, .start(isEnabled: isEnabled, beside: [
                SyncGroupButton(title: "Restore from iCloud…", "restore", .restore, isEnabled: isEnabled),
            ]))
        }
    }

    func testAMacThatWasRemovedCanEraseItsData() {
        let erase = SyncGroupButton(title: "Erase Local Data…", "erase", .eraseLocalData, .irreversible)
        let removed = States.group().first { $0.name == "removed by a Mac" }!.values
        XCTAssertEqual(rows(removed).first, .notice("“Mac Studio” removed this Mac from sync.", .end, beside: [erase]))
        XCTAssertEqual(rows(States.values(.ended(.removed))).first, .notice("Sync has stopped.", .end, beside: [erase]))
        for state in [SyncServicesState.ended(.reset), .ended(.left), .noLibrary] {
            let values = States.values(state) { $0.declinedBy = Base.studio }
            XCTAssertNil(button("erase", values))
            XCTAssertNotNil(button("restore", values))
        }
    }

    /// A founding without an Add, after a Start Over or a restore.
    func testAFoundingCanAlwaysBeContinuedOnceItHasStopped() {
        func row(_ isRunning: Bool, _ stop: SyncStop?) -> Row? {
            rows(States.values(.unfinished) { $0.begun = SyncBegun(step: .founding(isRunning: isRunning), stop: stop) }).last
        }
        let text = line("The synced library isn't in iCloud yet.")
        XCTAssertEqual(row(true, nil), .begun(text, stop: nil, .working))
        XCTAssertEqual(row(false, nil), .begun(text, stop: nil, .continueAdd(isEnabled: true)))
        for stop in [SyncStop.otherAccount, .iCloud, .needsNewerVersion, .notResponding] {
            let reason = SyncSettingsPresentation.line(of: stop)
            XCTAssertEqual(row(false, stop), .begun(text, stop: reason, .continueAdd(isEnabled: true)))
        }
    }

    func testWhereNothingSyncsOnlyLeaveIsThere() {
        let leave = Row.library([SyncGroupButton(title: "Leave Sync…", "leave", .leave)])
        for account in [DeviceAccountStatus.accountChanged, .noAccount, .restricted] {
            XCTAssertEqual(rows(States.waiting(account)).last, leave)
            XCTAssertEqual(buttons(States.waiting(account)).count, 1)
        }
        XCTAssertEqual(Array(rows(States.values(.unreadable)).dropFirst()), [leave])
        // A check of the account passes, and so does the time before a status was read.
        for account in [DeviceAccountStatus.temporarilyUnavailable, .unknown, .available] {
            XCTAssertEqual(buttons(States.waiting(account)), [])
        }
        for state in [SyncServicesState.running(nil), .storageUnavailable, .undetermined, .unfinished] {
            XCTAssertEqual(buttons(States.member { $0.oldLibrary = [Base.air] } others: { $0.state = state }), [])
        }
    }

    func testEveryOtherMemberCanBeRemoved() {
        let values = States.member { $0.removals = [Base.digest(1): .running, Base.digest(2): .failed(.stopped(.iCloud))] }
        let members = rows(values).compactMap { if case .member(let member) = $0 { member } else { nil } }
        guard members.count == 3 else { return XCTFail("\(members)") }
        let own = members[0], removed = members[1], failed = members[2]
        XCTAssertNil(own.removal)
        XCTAssertEqual(removed.removal, .running)
        let button = SyncGroupButton(title: "Remove…", "remove", .remove(Base.digest(2)), .irreversible)
        XCTAssertEqual(failed.removal, .button(button))
        XCTAssertEqual(members.map(\.failure), [nil, nil, line("Sync is waiting for iCloud.")])
        // Which of them is this Mac is not known.
        XCTAssertNil(self.button("remove", States.member(others: { $0.ownAdmission = nil })))
    }

    func testAMacThatLeftIsAskedAboutUntilSomebodyAnswers() {
        func departures(_ departures: [SyncDeparture]) -> SyncSettingsValues { States.member { $0.departures = departures } }
        let asked = questions(departures([States.departure(3, "iMac"), States.departure(4, nil)]))
        XCTAssertEqual(asked.map(\.text), [["“iMac” left sync. Is it lost or out of your control?"],
                                           ["“Mac” left sync. Is it lost or out of your control?"]])
        XCTAssertEqual(asked[0].buttons.map(\.title), ["Yes", "No, It Was Replaced or Reset"])
        XCTAssertEqual(asked[1].buttons.map(\.action), [.answerDeparture(Base.digest(4), .lostOrOutOfControl),
                                                        .answerDeparture(Base.digest(4), .replacedOrReset)])
        XCTAssertEqual(asked[0].buttons.map(\.role), [.plain, .plain])
        XCTAssertTrue(questions(departures([States.departure(3, "iMac", asks: false)])).isEmpty)
    }

    func testAfterARestoreTheOldLibraryIsNamedByItsMacs() {
        let asked = questions(States.member { $0.oldLibrary = [Base.studio, Base.air] })
        XCTAssertEqual(asked.map(\.text), [["Restored. Delete the old library from iCloud?", "Mac Studio, MacBook Air"]])
        XCTAssertEqual(asked[0].buttons.map(\.title), ["Keep", "Delete"])
        XCTAssertEqual(asked[0].buttons.map(\.role), [.plain, .danger])
        XCTAssertEqual(questions(States.member { $0.oldLibrary = [] }).map(\.text),
                       [["Restored. Delete the old library from iCloud?"]])
    }

    func testTheRecoveryKeySaysWhoSetItAndWhetherItIsSafe() {
        func shown(_ change: @escaping (inout SyncSetRecoveryKey) -> Void) -> [Line]? {
            var key = SyncSetRecoveryKey(setter: Base.digest(1))
            change(&key)
            return recoveryKey(States.member { $0.recoveryKey = .set(key) })?.lines
        }
        let key = recoveryKey(States.member())
        XCTAssertEqual(key?.title, "Recovery Key")
        XCTAssertEqual(key?.lines, [line("Set by MacBook Air")])
        XCTAssertEqual(key?.buttons, ["Replace…", "Remove…"])
        XCTAssertEqual(shown { $0.isInICloud = false }, [line("Set by MacBook Air · Not in iCloud yet")])
        let unsaved = line("The recovery key wasn't saved.", isWarning: true)
        XCTAssertEqual(shown { $0.isSaved = false }, [unsaved])
        XCTAssertEqual(shown { ($0.isSaved, $0.isInICloud) = (false, false) }, [unsaved, line("Not in iCloud yet")])
        // Its Mac has left the list, or was never on it.
        XCTAssertEqual(shown { $0 = SyncSetRecoveryKey(setter: Base.digest(9)) }, [line("Set by Mac")])
        // An offer is only about the first one.
        XCTAssertNil(button("decline-key", States.member { $0.offersRecoveryKey = true }))
    }

    func testWithoutAKeyTheRowSaysSoAndOffersOne() {
        let without = recoveryKey(States.member { $0.recoveryKey = .notSet })
        XCTAssertEqual(without?.title, Self.withoutKey)
        XCTAssertEqual(without?.lines, [])
        XCTAssertEqual(without?.buttons, ["Create…"])
        let offered = States.member { ($0.recoveryKey, $0.offersRecoveryKey) = (.notSet, true) }
        XCTAssertEqual(recoveryKey(offered)?.buttons, ["Later", "Create…"])
        // While nothing was read, nothing says that there is none.
        let unknown = States.member { ($0.recoveryKey, $0.offersRecoveryKey) = (.unknown, true) }
        XCTAssertNil(recoveryKey(unknown))
        XCTAssertEqual(rows(unknown).last, rows(offered).last)
    }

    func testEverythingAtOnceStandsInItsOrder() {
        let kinds = rows(States.everything(names: [Base.studio, Base.air, Base.mini])).map { row in
            switch row {
            case .status: "status"
            case .member: "member"
            case .question(let text, _): text.hasPrefix("“") ? "left" : text.hasPrefix("Restored") ? "after" : "leave"
            case .begun: "begun"
            case .decisions: "decisions"
            case .notice: "notice"
            case .text, .notSynced, .setAside, .unreadable: "detail"
            case .allowRemote: "switch"
            case .recoveryKey: "key"
            case .library: "library"
            case .intro, .start, .libraryGone: "none"
            }
        }
        XCTAssertEqual(kinds, ["status", "member", "member", "member", "left", "left", "after", "begun"]
            + Array(repeating: "notice", count: 3) + Array(repeating: "detail", count: 6) + ["switch", "key", "library", "leave"])
    }

    // MARK: Which buttons are on

    /// Every line that can stand above the status, and every reason for a freeze.
    func testWhatStopsSyncTurnsOffOnlyWhatCannotBeDone() {
        struct On: Equatable { var remove = true, delete = true, leave = true, key = true }
        let cases: [(String, On, (inout SyncStatus) -> Void)] = [
            ("nothing", On(), { _ in }),
            ("needs a newer version", On(remove: false, key: false), { $0.needsNewerVersion = true }),
            ("not responding", On(remove: false, delete: false, leave: false, key: false), { $0.fetchFailure = .notResponding }),
            ("storage full", On(key: false), { $0.isOverQuota = true }),
            ("storage failing", On(leave: false, key: false), { $0.isStorageFailing = true }),
            ("sync data unreadable", On(key: false), { $0.isCounterMarkRefused = true }),
            ("fork", On(remove: false, leave: false, key: false), { $0.freeze = .fork }),
            ("differs", On(key: false), { $0.freeze = .differs }),
            ("ahead", On(key: false), { $0.freeze = .ahead }),
            ("unopened", On(key: false), { $0.freeze = .unopened }),
            // The most pressing one is said, and each of them counts.
            ("needs a newer version, fork", On(remove: false, key: false), { ($0.needsNewerVersion, $0.freeze) = (true, .fork) }),
            ("not responding, storage full", On(remove: false, delete: false, key: false),
             { ($0.fetchFailure, $0.isOverQuota) = (.notResponding, true) }),
            // What passes by itself is no such line.
            ("offline", On(), { $0.fetchFailure = .networkUnavailable }),
        ]
        for (name, on, change) in cases {
            for recoveryKey in [SyncCurrentRecoveryKey.notSet, .set(SyncSetRecoveryKey(setter: Base.digest(1)))] {
                let values = States.member(Base.status(change)) {
                    ($0.recoveryKey, $0.offersRecoveryKey, $0.oldLibrary) = (recoveryKey, true, [Base.air])
                    $0.departures = [States.departure(3, "iMac")]
                }
                func isOn(_ identifiers: String...) -> Set<Bool> {
                    Set(buttons(values).filter { identifiers.contains($0.identifier) }.map(\.isEnabled))
                }
                XCTAssertEqual(isOn("remove"), [on.remove], name)
                XCTAssertEqual(isOn("delete-library", "delete-old", "keep-old"), [on.delete], name)
                XCTAssertEqual(isOn("leave"), [on.leave], name)
                XCTAssertEqual(isOn("create-key", "decline-key", "replace-key", "remove-key"), [on.key], name)
                XCTAssertEqual(isOn("lost", "replaced"), [true], "the answers about a Mac that left are always on: \(name)")
            }
        }
    }

    func testWhenTheLibraryIsGoneThisMacStartsOverJoinsOrLeaves() {
        let values = States.member(States.gone)
        let button = SyncGroupButton(title: "Start Over…", "start-over", .startOver)
        guard case .libraryGone(let lines, button)? = rows(values).first else { return XCTFail("\(rows(values))") }
        XCTAssertEqual(lines.first, line("The synced library is gone from iCloud.", isWarning: true))
        XCTAssertEqual(buttons(values).filter(\.isEnabled).map(\.title), ["Start Over…", "Leave Sync…"])
        XCTAssertFalse(rows(values).contains { if case .status = $0 { true } else { false } })
        for status in [Base.status(), Base.status { $0.fetchFailure = .notResponding }] {
            XCTAssertNil(self.button("start-over", States.member(status)))
        }
    }

    /// From the answer until the action has ended, nothing else can begin, and a small spinner stands before what was clicked.
    func testARunningActionTurnsEveryOtherButtonOff() {
        let subjects: [(SyncQuestion.Subject, String, SyncStatus)] = [
            (.startOver, "confirm-question", States.gone), (.removeRecoveryKey, "confirm-question", Base.status()),
            (.deleteLibrary, "confirm-question", Base.status()), (.leave(.asked), "confirm-question", Base.status()),
            // After **Try Again** it is the question before again. This is the end on this Mac only.
            (.leave(.failed), "leave-here-only", Base.status()), (.leave(.failed), "leave-here-only", States.gone),
            (.leave(.unsent(["NAS"], count: 1)), "leave-anyway", Base.status()),
            (.departure(Base.digest(3), .lostOrOutOfControl), "lost", Base.status()),
            (.departure(Base.digest(3), .replacedOrReset), "replaced", Base.status()), (.oldLibrary, "delete-old", Base.status()),
        ]
        for (subject, clicked, status) in subjects {
            func values(isRunning: Bool) -> SyncSettingsValues {
                States.asking(subject, isRunning: isRunning, status: status) {
                    ($0.oldLibrary, $0.departures) = ([Base.air], [States.departure(3, "iMac"), States.departure(4, "Mac Pro")])
                }
            }
            let running = buttons(values(isRunning: true)), open = buttons(values(isRunning: false))
            // A Leave and the removal of the key can be called off while they run, the others only while the system asks.
            let canCallOff = switch subject {
            case .leave, .removeRecoveryKey: true
            default: false
            }
            XCTAssertEqual(running.filter(\.isEnabled).map(\.identifier), canCallOff ? ["cancel-question"] : [], "\(subject)")
            XCTAssertEqual(running.filter(\.hasSpinner).map(\.identifier), [clicked], "\(subject)")
            XCTAssertNotEqual(canAdd(values(isRunning: true)), true)
            // Whatever this Mac says next would send such a Leave first, so only its own answers are on.
            let answers: [String]? = switch subject {
            case .leave(.unsent): ["cancel-question", "leave-anyway"]
            case .leave(.failed): ["cancel-question"] + (status == States.gone ? [] : ["try-again"]) + ["leave-here-only"]
            default: nil
            }
            if let answers {
                XCTAssertEqual(open.filter(\.isEnabled).map(\.identifier), answers)
                XCTAssertNotEqual(canAdd(values(isRunning: false)), true)
            } else {
                XCTAssertGreaterThan(open.filter(\.isEnabled).count, 2, "\(subject)")
                XCTAssertEqual(canAdd(values(isRunning: false)), status == States.gone ? nil : true, "a question alone stops nothing")
            }
            // The spinner says that this Mac still sends.
            let waits = if case .leave(.unsent) = subject { true } else { false }
            XCTAssertEqual(open.filter(\.hasSpinner).map(\.identifier), waits ? ["cancel-question"] : [])
        }
        // Without a status, a Leave runs in the same way.
        let leaving = buttons(States.waiting(.noAccount, .init(subject: .leave(.asked), isRunning: true)))
        XCTAssertEqual(leaving.map(\.isEnabled), [false, true, false])
        XCTAssertEqual(leaving.filter(\.hasSpinner).map(\.identifier), ["confirm-question"])
    }

    /// Nothing has begun while the system asks, so **Cancel** is the one button that is on.
    func testAStartOverAndADeletionAreCalledOffWhileTheSystemAsks() {
        let subjects: [(SyncQuestion.Subject, SyncStatus)] = [(.startOver, States.gone), (.deleteLibrary, Base.status())]
        for (subject, status) in subjects {
            let asking = buttons(States.asking(subject, isRunning: true, status: status) { $0.question?.isAuthenticating = true })
            XCTAssertEqual(asking.filter(\.isEnabled).map(\.identifier), ["cancel-question"], "\(subject)")
            XCTAssertEqual(asking.filter(\.hasSpinner).map(\.identifier), ["confirm-question"], "\(subject)")
        }
    }

    /// Its flow goes on while iCloud is checked or a status is read, so its question neither goes nor comes back.
    func testTheQuestionOfALeaveStandsWhateverTheMemberWaitsFor() {
        let waits: [SyncServicesState] = [.running(nil)]
            + [DeviceAccountStatus.temporarilyUnavailable, .unknown, .available].map(SyncServicesState.waiting)
        for state in waits {
            func shown(_ step: SyncLeaveStep) -> [SyncGroupButton] {
                let values = States.asking(.leave(step), others: { $0.state = state })
                XCTAssertEqual(questions(values).map(\.text), questions(States.asking(.leave(step))).map(\.text), "\(state)")
                return buttons(values)
            }
            // Whether a Leave gets through is not known now.
            XCTAssertEqual(shown(.asked).filter(\.isEnabled).map(\.identifier), ["cancel-question"])
            XCTAssertEqual(shown(.asked).map(\.identifier), ["leave", "cancel-question", "confirm-question"])
            XCTAssertEqual(shown(.unsent(["NAS"], count: 1)).filter(\.isEnabled).map(\.identifier), ["cancel-question", "leave-anyway"])
            XCTAssertEqual(shown(.failed).filter(\.isEnabled).map(\.identifier), ["cancel-question", "leave-here-only"])
        }
        for state in [SyncServicesState.noLibrary, .ended(.left), .undetermined] {
            XCTAssertTrue(questions(States.asking(.leave(.asked), others: { $0.state = state })).isEmpty, "it is no member")
        }
    }

    func testOnlyATemporaryWaitKeepsTheDeletionQuestion() {
        let waits: [SyncServicesState] = [.running(nil), .waiting(.unknown), .waiting(.temporarilyUnavailable), .waiting(.available)]
        for state in waits {
            for running in [true, false] {
                let failure: SyncFailure? = running ? nil : .other
                let values = States.asking(.deleteLibrary, isRunning: running, failure: failure, others: { $0.state = state })
                XCTAssertEqual(questions(values).map(\.text), questions(States.asking(.deleteLibrary, failure: failure)).map(\.text))
                XCTAssertEqual(buttons(values).filter(\.isEnabled).map(\.action), running ? [] : [.cancel])
                XCTAssertEqual(buttons(values).filter(\.hasSpinner).map(\.action), running ? [.confirm] : [])
            }
        }
        for state in [SyncServicesState.waiting(.accountChanged), .waiting(.noAccount), .waiting(.restricted), .unreadable,
                      .ended(.left), .noLibrary] {
            XCTAssertTrue(questions(States.asking(.deleteLibrary, failure: .other, others: { $0.state = state })).isEmpty)
        }
    }

    /// An Add that has begun may still arrive.
    func testAnUnfinishedAddTurnsOffWhatWouldCutItOff() {
        let begun = SyncBegun(step: .adding(mac: "iMac"))
        func on(_ status: SyncStatus = Base.status(), _ subject: SyncQuestion.Subject? = nil) -> [String] {
            let values = States.member(status, { $0.question = subject.map { SyncQuestion(subject: $0) } }, others: { $0.begun = begun })
            return buttons(values).filter(\.isEnabled).map(\.identifier)
        }
        XCTAssertEqual(on(), ["remove", "remove", "replace-key", "remove-key"])
        for subject in [SyncQuestion.Subject.deleteLibrary, .leave(.asked)] {
            XCTAssertFalse(on(Base.status(), subject).contains("confirm-question"), "\(subject)")
        }
        // Where sync cannot go on, neither can the Add, and nothing else is a way out.
        for change in [{ $0.fetchFailure = .zoneMissing }, { $0.isOverQuota = true }] as [(inout SyncStatus) -> Void] {
            XCTAssertTrue(on(Base.status(change)).contains("leave"))
            XCTAssertFalse(on(Base.status(change)).contains("delete-library"))
        }
        for state in [SyncServicesState.unreadable, .waiting(.accountChanged)] {
            let values = States.member(others: { ($0.state, $0.begun) = (state, begun) })
            XCTAssertEqual(button("leave", values)?.isEnabled, true, "\(state)")
        }
    }

    /// A statement that this Mac appended now would send the stored Leave first.
    func testAnUnfinishedAddWaitsForALeaveThatDidNotGetThrough() {
        func canContinue(_ subject: SyncQuestion.Subject, isRunning: Bool = false) -> Bool? {
            rows(States.asking(subject, isRunning: isRunning, others: { $0.begun = SyncBegun(step: .adding(mac: "iMac")) }))
                .compactMap { if case .begun(_, _, .continueAdd(let isEnabled)) = $0 { isEnabled } else { nil } }.first
        }
        XCTAssertEqual(canContinue(.leave(.asked)), true)
        XCTAssertEqual(canContinue(.leave(.asked), isRunning: true), false)
        XCTAssertEqual(canContinue(.leave(.failed)), false)
        XCTAssertEqual(canContinue(.leave(.unsent([], count: 1))), false)
        XCTAssertEqual(canContinue(.removeRecoveryKey, isRunning: true), false)
    }

    /// Why a flow did not get through is what it was told then. Once the call that did not respond is over, it can be tried again.
    func testAFlowSaysToReopenTheAppOnlyWhileNothingResponds() {
        let stopped = Base.status { $0.fetchFailure = .notResponding }
        for subject in [SyncQuestion.Subject.removeRecoveryKey, .deleteLibrary, .leave(.failed)] {
            for (status, text) in [(stopped, "Sync stopped responding. Quit and reopen Ask Key."), (Base.status(), "That didn't work. Try again.")] {
                XCTAssertEqual(questions(States.asking(subject, failure: .stopped(.notResponding), status: status))[0].text.last, text, "\(subject)")
            }
        }
    }

    /// What turns the button off turns the answer off that it has opened, and never **Cancel**.
    func testAnAnswerIsOffWhereItsButtonIs() {
        let stopped = Base.status { $0.fetchFailure = .notResponding }
        for subject in [SyncQuestion.Subject.removeRecoveryKey, .deleteLibrary, .leave(.asked), .leave(.failed)] {
            let answers = questions(States.asking(subject, status: stopped))[0].buttons
            XCTAssertEqual(answers.map(\.isEnabled), subject == .leave(.failed) ? [true, false, true] : [true, false], "\(subject)")
        }
    }

    // MARK: Questions

    func testAQuestionStandsBelowTheRowOfItsButton() {
        for (subject, identifier, status) in [(SyncQuestion.Subject.startOver, "start-over", States.gone),
                                              (.removeRecoveryKey, "remove-key", Base.status()),
                                              (.deleteLibrary, "delete-library", Base.status()),
                                              (.leave(.asked), "leave", Base.status())] {
            let shown = rows(States.asking(subject, status: status))
            let index = shown.firstIndex { $0.libraryButtons.contains { $0.identifier == identifier } }!
            guard case .question(_, let buttons) = shown[index + 1] else { return XCTFail("\(subject)") }
            XCTAssertEqual(buttons.map(\.action), [.cancel, .confirm])
            XCTAssertEqual(buttons.map(\.role), [.plain, .danger])
            XCTAssertEqual(questions(States.asking(subject, status: status)).count, 1, "one at a time")
        }
    }

    func testStartOverSaysWhichChangesAreLost() {
        let sentence = "This starts a new synced library from this Mac. Your other Macs have to join again."
        for (count, lost) in [(0, []), (1, ["1 undecided change will be lost."]),
                              (1_000, ["1,000 undecided changes will be lost."])] {
            let question = questions(States.asking(.startOver, status: States.gone) { $0.undecidedCount = count })[0]
            XCTAssertEqual(question.text, [sentence] + lost)
            XCTAssertEqual(question.buttons.map(\.title), ["Cancel", "Start Over"])
        }
    }

    func testTheQuestionsAboutTheLibraryAndTheKey() {
        let delete = questions(States.asking(.deleteLibrary))[0]
        XCTAssertEqual(delete.text, ["Delete the synced library from iCloud? Every Mac keeps its own credentials."])
        XCTAssertEqual(delete.buttons.map(\.title), ["Cancel", "Delete"])
        let remove = questions(States.asking(.removeRecoveryKey))[0]
        XCTAssertEqual(remove.text, [Self.withoutKey])
        XCTAssertEqual(remove.buttons.map(\.title), ["Cancel", "Remove"])
        // The key is gone already.
        XCTAssertTrue(questions(States.asking(.removeRecoveryKey) { $0.recoveryKey = .notSet }).isEmpty)
    }

    /// A Leave that sends something ends the key with it, one that sends nothing leaves this Mac on the others' lists.
    func testLeaveSaysWhatItLeavesBehind() {
        let clears = "This Mac set the recovery key. Leaving clears it."
        func text(_ status: SyncStatus = Base.status(), setter: Int?, others: Int = 2) -> [String] {
            let names = Array([Base.studio, Base.air, Base.mini].prefix(others + 1))
            return questions(States.asking(.leave(.asked), status: status, {
                $0.recoveryKey = setter.map { .set(SyncSetRecoveryKey(setter: Base.digest($0))) } ?? .notSet
            }, others: { $0.admissions = Base.admissions(names) }))[0].text
        }
        XCTAssertEqual(text(setter: 1), [leaving])
        XCTAssertEqual(text(setter: nil), [leaving], "two Macs stay")
        XCTAssertEqual(text(setter: 1, others: 1), [leaving])
        XCTAssertEqual(text(setter: 0), [leaving, clears], "the key that this Mac has set goes with it")
        XCTAssertEqual(text(setter: 0, others: 1), [leaving, clears, Self.withoutKey])
        XCTAssertEqual(text(setter: 0, others: 0), [leaving], "nobody is there to clear it")
        // Its Rotate has not come yet, so the key is still the one that is set.
        let left = States.asking(.leave(.asked), { $0.recoveryKey = .set(SyncSetRecoveryKey(setter: Base.digest(2))) }) {
            $0.admissions[2].departure = .left
        }
        XCTAssertEqual(questions(left)[0].text, [leaving, Self.withoutKey], "the key of a Mac that left is none")
        XCTAssertEqual(text(setter: nil, others: 1), [leaving, Self.withoutKey])
        XCTAssertEqual(text(setter: nil, others: 0), [leaving], "nobody stays")
        let unknown = States.asking(.leave(.asked), { $0.recoveryKey = .unknown }, others: States.twoMacs)
        XCTAssertEqual(questions(unknown)[0].text, [leaving], "whether there is a key is not known")
        let sendsNothing: [(inout SyncStatus) -> Void] = [
            { $0.isOverQuota = true }, { $0.needsNewerVersion = true }, { $0.isCounterMarkRefused = true },
            { $0.freeze = .differs }, { $0.freeze = .ahead }, { $0.freeze = .unopened },
        ]
        for change in sendsNothing {
            XCTAssertEqual(text(Base.status(change), setter: nil, others: 1), [leaving, oldEntry])
            XCTAssertEqual(text(Base.status(change), setter: 0, others: 1), [leaving, oldEntry], "the others don't hear of it")
            XCTAssertEqual(text(Base.status(change), setter: nil, others: 0), [leaving], "no other Mac has an entry to remove")
        }
        XCTAssertEqual(text(States.gone, setter: nil, others: 1), [leaving], "the entries are gone with the library")
        for account in [DeviceAccountStatus.accountChanged, .noAccount, .restricted] {
            XCTAssertEqual(questions(States.waiting(account, .init(subject: .leave(.asked))))[0].text, [leaving, oldEntry])
        }
        // Its members are not known.
        let unreadable = States.values(.unreadable) { $0.library?.question = .init(subject: .leave(.asked)) }
        XCTAssertEqual(questions(unreadable)[0].text, [leaving, oldEntry])
    }

    func testALeaveThatStillSendsNamesFiveCredentialsAtMost() {
        func text(_ names: [String], count: Int, setter: Int = 1, status: SyncStatus = Base.status(),
                  others change: @escaping (inout SyncSettingsValues) -> Void = { _ in }) -> [String] {
            questions(States.asking(.leave(.unsent(names, count: count)), status: status, {
                $0.recoveryKey = .set(SyncSetRecoveryKey(setter: Base.digest(setter)))
            }, others: change))[0].text
        }
        let start = "These may not have reached your other Macs: "
        XCTAssertEqual(text(["NAS"], count: 1), [start + "NAS."])
        XCTAssertEqual(text(["A", "B", "C", "D", "E"], count: 5), [start + "A, B, C, D, E."])
        XCTAssertEqual(text(["A", "B", "C", "D", "E", "F"], count: 6), [start + "A, B, C, D, E, …"])
        XCTAssertEqual(text(["A", "B"], count: 3), [start + "A, B, …"], "the name of one is not known")
        // **Leave Anyway** clears the key too.
        XCTAssertEqual(text(["NAS"], count: 1, setter: 0), [start + "NAS.", "This Mac set the recovery key. Leaving clears it."])
        XCTAssertEqual(text(["NAS"], count: 1, setter: 0, others: States.onlyThisMac), [start + "NAS."])
        XCTAssertEqual(text(["NAS"], count: 1, setter: 0, status: Base.status { $0.isOverQuota = true }), [start + "NAS."],
                       "the others don't hear of it")
        XCTAssertEqual(text([], count: 1), ["1 change waiting to send"])
        XCTAssertEqual(text([], count: 1_000), ["1,000 changes waiting to send"])
        let buttons = questions(States.asking(.leave(.unsent([], count: 1))))[0].buttons
        XCTAssertEqual(buttons.map(\.title), ["Cancel", "Leave Anyway"])
        XCTAssertEqual(buttons.map(\.action), [.cancel, .leaveAnyway])
    }

    func testALeaveThatDidNotGetThroughCanEndOnThisMacOnly() {
        func question(_ failure: SyncFailure?, _ change: @escaping (inout SyncSettingsValues) -> Void = { _ in }) -> Question {
            questions(States.asking(.leave(.failed), failure: failure, others: change))[0]
        }
        let failed = question(.stopped(.iCloud))
        XCTAssertEqual(failed.text, [leaving, oldEntry, "Sync is waiting for iCloud."])
        XCTAssertEqual(failed.buttons.map(\.title), ["Cancel", "Try Again", "Leave Anyway"])
        XCTAssertEqual(failed.buttons.map(\.action), [.cancel, .confirm, .leaveHereOnly])
        XCTAssertEqual(failed.buttons.map(\.role), [.plain, .plain, .danger])
        XCTAssertEqual(question(.other, States.onlyThisMac).text, [leaving, "That didn't work. Try again."])
        // **Try Again** is the question again, and its own answer runs.
        let again = questions(States.group().first { $0.name == "Leave failed, tried again" }!.values)[0]
        XCTAssertEqual(again.text, [leaving])
        XCTAssertEqual(again.buttons.map(\.title), ["Cancel", "Leave"])
        XCTAssertEqual(again.buttons.map(\.hasSpinner), [false, true])
        XCTAssertEqual(again.buttons.map(\.isEnabled), [true, false])
        // Where sync cannot go on, trying again would send nothing either.
        let hereOnly = [States.waiting(.accountChanged, .init(subject: .leave(.failed))),
                        States.asking(.leave(.failed), status: Base.status { $0.isOverQuota = true })]
        for values in hereOnly { XCTAssertEqual(questions(values)[0].buttons.map(\.action), [.cancel, .leaveHereOnly]) }
    }

    /// A failure is said in the question that it answers, and in no other.
    func testAFailureStandsInItsOwnQuestion() {
        let values = States.asking(.deleteLibrary, failure: .stopped(.iCloud)) {
            ($0.oldLibrary, $0.departures) = ([Base.air], [States.departure(3, "iMac")])
        }
        XCTAssertEqual(questions(values).map { $0.text.contains("Sync is waiting for iCloud.") }, [false, false, true])
        let answered = States.asking(.departure(Base.digest(3), .replacedOrReset), failure: .stopped(.iCloud)) {
            ($0.oldLibrary, $0.departures) = ([Base.air], [States.departure(3, "iMac"), States.departure(4, "Mac Pro")])
        }
        XCTAssertEqual(questions(answered).map { $0.text.contains("Sync is waiting for iCloud.") }, [true, false, false])
    }

    // MARK: #299

    /// On macOS 26 a button in a group with a single row got no clicks.
    func testAGroupWithAButtonHasMoreThanOneRow() {
        var withButtons = 0
        for (name, values) in States.group() {
            let shown = rows(values)
            guard shown.contains(where: \.hasControl) else { continue }
            withButtons += 1
            XCTAssertGreaterThan(shown.count, 1, name)
        }
        XCTAssertGreaterThan(withButtons, 45)
    }
}
