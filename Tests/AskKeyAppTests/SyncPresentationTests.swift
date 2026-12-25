import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the sync group and its two sheets say for the values they are given (#499; credential-sync spec → Mac App and copy).
@MainActor
final class SyncPresentationTests: AskKeyAppTestCase {
    private typealias States = SyncScreenStates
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
        return (lines.map(\.text), add?.isEnabled)
    }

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
        let intro = Row.intro("Keep the same credentials on your Macs. Each needs macOS 26 and the same Apple Account.")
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
            ("iCloud storage is full. Changes are waiting.", { $0.isOverQuota = true }),
            ("Sync is unavailable: the library couldn't be updated.", { $0.isStorageFailing = true }),
            ("This Mac's sync data couldn't be read.", { $0.isCounterMarkRefused = true }),
        ]
        for (index, problem) in problems.enumerated() {
            let shown = rows { status in
                // This one and all that are less pressing, one of them from the other call.
                for later in problems[index...].reversed() { later.1(&status) }
                status.freeze = .fork
            }
            XCTAssertEqual(status(shown)?.lines, [problem.0])
            XCTAssertEqual(status(shown)?.canAdd, false)
        }
        XCTAssertEqual(status(rows { _ in })?.canAdd, true)
        // What only the network or a wait explains is no line.
        for failure in [SyncTransportError.networkUnavailable, .timedOut, .cancelled, .accountUnavailable, .rateLimited(retryAfter: 9),
                        .stalePermit, .other] {
            XCTAssertEqual(status(rows { $0.fetchFailure = failure })?.lines, ["Synced \(date)"])
        }
    }

    func testAFrozenMacNeverSaysThatItSynced() {
        for reason in [SyncFreezeReason.fork, .differs, .ahead, .unopened] {
            let shown = status(rows { ($0.freeze, $0.waitingCount) = (reason, 2) })
            XCTAssertEqual(shown?.lines, ["2 changes waiting to send"])
            XCTAssertEqual(shown?.canAdd, false)
            XCTAssertEqual(status(rows { ($0.freeze, $0.lastSync) = (reason, nil) })?.lines, [])
            XCTAssertEqual(SyncSettingsPresentation.attention(States.status { $0.freeze = reason }), .frozen(reason))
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
            .begun("“iMac” isn't added yet.", stop: nil, .continueAdd(isEnabled: true)),
            .notice("“Mac mini” joined sync.", .notice(.joined(States.digest(2)))),
            .notice("“MacBook Air” changed the recovery key.", .notice(.recoveryKeyChanged(by: States.digest(1)))),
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
            (.joining(.waiting(.add)), "Waiting for the other Mac", .cancel),
            (.joining(.waiting(.library)), "Getting the library…", .cancel),
            (.joining(.waiting(.changes(from: States.studio))), "Changes from “Mac Studio” haven't arrived.", .cancel),
            (.joining(.planReady(addedBy: States.studio)), "“Mac Studio” added this Mac.", .reviewMerge),
            (.joining(.waiting(.merge)), "Merging…", .none),
            (.joining(.leaving), "Cancelling…", .none),
            (.joining(.leaveFailed), "Couldn't leave. Remove this Mac from another Mac.", .none),
        ]
        for (step, text, buttons) in steps {
            // The binding may not be written yet, or an earlier one may have ended.
            for state in [SyncServicesState.unfinished, .noLibrary, .ended(.removed)] {
                XCTAssertEqual(rows(States.values(state) { $0.begun = SyncBegun(step: step) }),
                               [intro, .begun(text, stop: nil, buttons)])
            }
        }
        XCTAssertEqual(rows(States.joining(.cancelled)), rows(States.values(.noLibrary)),
                       "a join taken back before its Add is as if it had never begun")
    }

    func testWhatStopsItIsSaidInTheWordsOfTheGroup() {
        for (stop, text) in [(SyncStop.otherAccount, "This Mac uses a different Apple Account, so sync stopped."),
                             (.iCloud, "Sync is waiting for iCloud."), (.needsNewerVersion, "This library needs a newer Ask Key."),
                             (.notResponding, "Sync stopped responding. Quit and reopen Ask Key.")] {
            let shown = rows(States.values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: States.air), stop: stop) })
            // Waiting for iCloud passes by itself, so it is no warning.
            let line = SyncSettingsPresentation.Line(text: text, isWarning: stop != .iCloud)
            XCTAssertEqual(shown.last, .begun("“MacBook Air” isn't added yet.", stop: line, .continueAdd(isEnabled: false)))
            XCTAssertEqual(SyncSheetPresentation(States.join(.waiting(.library), stop: stop)).feedback, line)
        }
        // The line above the members has said it.
        let stopped = Row.begun("“iMac” isn't added yet.", stop: nil, .continueAdd(isEnabled: false))
        let begun = SyncBegun(step: .adding(mac: "iMac"), stop: .otherAccount)
        XCTAssertEqual(rows(States.waiting(.accountChanged) { $0.begun = begun }).last, stopped)
        XCTAssertTrue(rows(States.member(States.status { $0.needsNewerVersion = true }) { $0.begun = begun }).contains(stopped))
    }

    // MARK: Both sheets

    private func screens(_ language: String = "en") -> [(name: String, sheet: SyncSheetPresentation)] {
        AppLanguage.current = language
        defer { AppLanguage.current = "en" }
        let now = Date()
        return States.addScreens(now: now).map { ("add: \($0.name)", SyncSheetPresentation($0.values, now: now)) }
            + States.joinScreens().map { ("join: \($0.name)", SyncSheetPresentation($0.values)) }
    }

    private func adding(_ stage: SyncAddValues.Stage, founds: Bool = false) -> SyncSheetPresentation {
        SyncSheetPresentation(States.add(stage, founds: founds), now: States.synced)
    }

    func testEveryPhaseHasAScreenOnItsOwnMac() {
        let peer = States.peer(States.air), later = States.link(expiresAt: States.synced.addingTimeInterval(1))
        let member: [(SyncEnrollmentPhase, String, SyncSheetPresentation.Content, [SyncSheetPresentation.Button])] = [
            (.showingLink(later), "On the other Mac, choose Join a Synced Library…, then paste or scan this link.", .link(later),
             [.cancel, .copyLink(later)]),
            (.waitingForJoiner(peer: peer), "Waiting for the other Mac", .waiting(mac: States.air), [.cancel]),
            (.enteringJoinerCode(peer: peer, attemptsRemaining: 3), "Enter the code shown on “MacBook Air”.",
             .codeEntry(mac: States.air), [.cancel, .enter]),
            (.consent(peer: peer), "“MacBook Air” will be able to read every credential. Removing it later can't take that back.",
             .consent(asksAllowRemote: false), [.cancel, .add]),
            (.showingMemberCode(States.memberCode, peer: peer), "Enter this code on “MacBook Air”.", .code(States.memberCode), [.cancel]),
            (.confirmed(States.result), "Adding “MacBook Air”…", .waiting(mac: nil), [.close]),
        ]
        for (phase, message, content, buttons) in member {
            let sheet = adding(.pairing(phase))
            XCTAssertEqual(sheet.title, "Add a Mac to Sync")
            XCTAssertEqual(sheet.message, message)
            XCTAssertEqual(sheet.content, content)
            XCTAssertEqual(sheet.buttons, buttons)
            guard case .confirmed = phase else {
                XCTAssertEqual(SyncSheetPresentation(States.join(.pairing(phase))).content, SyncSheetPresentation.Content.none)
                continue
            }
        }
        let studio = States.peer(States.studio)
        let joiner: [(SyncEnrollmentPhase, String, SyncSheetPresentation.Content, [SyncSheetPresentation.Button])] = [
            (.waitingForChallenge, "Waiting for the other Mac", .waiting(mac: nil), [.cancel]),
            (.showingJoinerCode(States.joinerCode, peer: studio, attemptsRemaining: 3), "Enter this code on “Mac Studio”.",
             .codeThenEntry(States.joinerCode, mac: States.studio), [.cancel, .enter]),
            (.memberCodeAccepted(peer: studio), "Confirm to finish pairing.", .confirmation, [.cancel, .confirm]),
            (.confirmed(States.result), "Waiting for the other Mac", .waiting(mac: nil), [.close]),
        ]
        for (phase, message, content, buttons) in joiner {
            let sheet = SyncSheetPresentation(States.join(.pairing(phase)))
            XCTAssertEqual(sheet.title, "Join a Synced Library")
            XCTAssertEqual(sheet.message, message)
            XCTAssertEqual(sheet.content, content)
            XCTAssertEqual(sheet.buttons, buttons)
            guard case .confirmed = phase else {
                XCTAssertEqual(adding(.pairing(phase)).content, .none, "the joining Mac's code never shows in the other sheet")
                continue
            }
        }
        XCTAssertEqual(adding(.pairing(.consent(peer: peer)), founds: true).content, .consent(asksAllowRemote: true))
    }

    func testEveryEndHasOneSentence() {
        let sentences: [PairingEndReason: String] = [
            .cancelled: "Pairing was cancelled.", .cancelledByPeer: "Pairing was cancelled.", .noChallenge: "Pairing was cancelled.",
            .codeMismatch: "The code didn't match three times, so pairing ended.", .expired: "The pairing session expired.",
            .deviceLimitReached: "Sync already has 8 Macs.",
            .identityUnusable: "This Mac's device keys no longer work; reset the device identity in Settings.",
        ]
        for reason in States.ends {
            for sheet in [adding(.pairing(.ended(reason))), SyncSheetPresentation(States.join(.pairing(.ended(reason))))] {
                XCTAssertEqual(sheet.message, sentences[reason] ?? "That didn't work. Try again.")
                XCTAssertEqual(sheet.content, .none)
                XCTAssertEqual(sheet.buttons, [.close])
            }
        }
        let refusals: [(SyncStartRefusal, String)] = [
            (.needsNewerVersion, "This library needs a newer Ask Key."), (.full, "Sync already has 8 Macs."),
            (.device(.iCloudUnavailable), "Ask Key can't reach iCloud right now; check the connection."),
            (.device(.accountUnavailable(.temporarilyUnavailable)), "Ask Key can't reach iCloud right now; check the connection."),
            (.device(.accountUnavailable(.noAccount)),
             "iCloud is signed out. Sign in with the same Apple Account as your other Mac."),
            (.device(.identityUnusable), "This Mac's device keys no longer work; reset the device identity in Settings."),
            (.device(.accountUnavailable(.restricted)), DevicesPresentation.accountMessage(.restricted)!),
            (.other, "That didn't work. Try again."),
        ]
        for (refusal, sentence) in refusals {
            XCTAssertEqual(adding(.refused(refusal)).message, sentence)
            XCTAssertEqual(SyncSheetPresentation(States.join(.refused(refusal))).message, sentence)
        }
    }

    /// **Cancel** ends a pairing, so it goes with the confirmation (kind 3), from which on the work continues.
    func testClosingIsNotCancelling() {
        let before: Set<String> = ["preparing", "link", "waiting", "code 1, empty", "code 1, typed", "code 1, wrong", "consent",
                                   "consent, founder", "consent, authenticating", "consent, cancelled", "consent, failed", "code 2",
                                   "link expired", "name of 64 characters", "consent, 64 characters", "link, empty", "link, pasted",
                                   "link, not a sync link", "link, expired", "waiting for code 1", "both codes", "code 2, typed",
                                   "code 2, wrong", "authenticating", "authentication cancelled", "both codes, 64 characters"]
        for (name, sheet) in screens() {
            let isBefore = before.contains(name.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces))
            XCTAssertEqual(sheet.buttons.contains(.cancel), isBefore, name)
            XCTAssertEqual(sheet.buttons.contains(.close) || sheet.buttons.contains(.done), !isBefore, name)
        }
    }

    func testTheUploadIsSaidWhileSomethingIsLeft() {
        let uploading = adding(.adding(mac: States.air, upload: .init(confirmed: 120, total: 1_000)))
        XCTAssertEqual(uploading.message, "Uploading 120 of 1,000…")
        XCTAssertEqual(uploading.content, .progress(.init(confirmed: 120, total: 1_000)))
        for upload in [nil, SyncUpload(confirmed: 0, total: 0), .init(confirmed: 3, total: 3)] {
            XCTAssertEqual(adding(.adding(mac: States.air, upload: upload)).message, "Adding “MacBook Air”…")
        }
        XCTAssertEqual(adding(.added(mac: States.air)).message, "“MacBook Air” was added. Finish on that Mac.")
        XCTAssertEqual(SyncSheetPresentation(States.join(.joined)).message, "This Mac joined sync.")
        XCTAssertEqual(SyncSheetPresentation(States.join(.declined(by: States.studio))).message, "“Mac Studio” didn't add this Mac.")
    }

    func testAnExpiredLinkIsNeitherShownNorCopied() {
        let link = States.link(expiresAt: States.synced)
        XCTAssertEqual(adding(.pairing(.showingLink(link))).content, .linkExpired)
        XCTAssertEqual(adding(.pairing(.showingLink(link))).buttons, [.cancel])
        XCTAssertEqual(adding(.pairing(.showingLink(link))), adding(.linkExpired))
    }

    func testFeedbackSaysWhatTheLastActionCameTo() {
        let texts: [(SyncSheetFeedback, String, Bool)] = [
            (.authenticating, "Waiting for system authentication…", false),
            (.pairing(.wrongCode(attemptsRemaining: 1)), "That code doesn't match. 1 attempt left.", true),
            (.pairing(.wrongCode(attemptsRemaining: 2)), "That code doesn't match. 2 attempts left.", true),
            (.pairing(.authenticationCancelled), "System authentication was cancelled; you can confirm again.", true),
            (.pairing(.authenticationFailed), "System authentication didn't succeed; you can confirm again.", true),
            (.pairing(.invalidCodeFormat), "That didn't work. Try again.", true), (.failed, "That didn't work. Try again.", true),
        ]
        for (feedback, text, isWarning) in texts {
            let sheet = SyncSheetPresentation(States.add(.pairing(.consent(peer: States.peer(States.air))), feedback), now: .now)
            XCTAssertEqual(sheet.feedback, .init(text: text, isWarning: isWarning))
            XCTAssertEqual(sheet.isBusy, feedback == .authenticating)
        }
        XCTAssertEqual(SyncSheetPresentation(States.join(.link(.notALink))).feedback?.text, "This isn't a sync link.")
        XCTAssertEqual(SyncSheetPresentation(States.join(.link(.expired))).feedback?.text, "This link has expired.")
    }

    // MARK: Codes

    func testACodeIsSixDigits() {
        for entry in ["383668", "383 668", " 3 8 3 6 6 8\n"] { XCTAssertTrue(SyncSheetPresentation.isCode(entry), entry) }
        for entry in ["", "38366", "3836681", "38366a", "\u{FF13}\u{FF18}\u{FF13}\u{FF16}\u{FF16}\u{FF18}", "\u{0663}83668"] {
            XCTAssertFalse(SyncSheetPresentation.isCode(entry), entry)
        }
    }

    func testAPrintedPresentationHoldsNoCode() {
        let codes = [States.joinerCode, States.memberCode].flatMap { [$0.digits, $0.formatted] }
        var redacted = 0
        for (name, sheet) in screens() {
            var dumped = ""
            dump(sheet, to: &dumped)
            for text in ["\(sheet)", String(reflecting: sheet), dumped] {
                for code in codes { XCTAssertFalse(text.contains(code), name) }
            }
            redacted += "\(sheet)".contains("PairingCode(redacted)") ? 1 : 0
        }
        XCTAssertEqual(redacted, 5, "the screens with a code hold the code itself")
    }

    // MARK: The merge plan

    func testThePlanSaysHowManyAndWhatChanges() {
        XCTAssertEqual(States.plan.counts, ["11 credentials will be added to this Mac.", "6 from this Mac will join the library.",
                                            "3 are already the same."])
        XCTAssertEqual(SyncMergePlanValues(added: 1, joining: 1, same: 1).counts,
                       ["1 credential will be added to this Mac.", "1 from this Mac will join the library.", "1 is already the same."])
        XCTAssertEqual(SyncMergePlanValues(joining: 2).counts, ["2 from this Mac will join the library."])
        XCTAssertEqual(SyncMergePlanValues().counts, ["0 credentials will be added to this Mac."])
        XCTAssertEqual(States.plan.changed.map(\.summary), ["Ask every time", "Expires 2027-01-01 · In the group “Servers”"])
        XCTAssertEqual(SyncMergePlanValues.Changed(name: "", settings: [.restored, .group(nil), .permission(.hidden)]).summary,
                       "Hidden · Ungrouped · Out of the Recycle Bin")
        XCTAssertEqual(SyncMergePlanValues.Setting.recycled.text, "Recycle Bin")
        let sheet = SyncSheetPresentation(States.join(.plan(States.plan, isChanged: true)))
        XCTAssertEqual(sheet.title, "Review the Merge")
        XCTAssertNil(sheet.message)
        XCTAssertEqual(sheet.content, .plan(States.plan, isChanged: true))
        XCTAssertEqual(sheet.buttons, [.close, .merge])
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
            "“%@” isn't added yet.": "尚未添加“%@”。", "Adding “%@”…": "正在添加“%@”…", "“%@” didn't add this Mac.": "“%@”没有添加本机。",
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
        for (name, values) in States.group() {
            let shown = rows(values)
            let hasControl = shown.contains { row in
                switch row {
                case .start, .notice, .setAside, .allowRemote: true
                case .status(_, let add): add != nil
                case .begun(_, _, let buttons): buttons != .none
                case .intro, .member, .text, .notSynced, .unreadable: false
                }
            }
            guard hasControl else { continue }
            withControls += 1
            XCTAssertGreaterThan(shown.count, 1, name)
        }
        XCTAssertGreaterThan(withControls, 25)
    }
}
