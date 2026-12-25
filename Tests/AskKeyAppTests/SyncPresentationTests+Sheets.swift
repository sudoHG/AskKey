import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the two sheets say, and the merge plan.
extension SyncPresentationTests {
    func screens(_ language: String = "en") -> [(name: String, sheet: SyncSheetPresentation)] {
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
            (.showingLink(later), "On the other Mac, choose Join a Synced Library…, then paste this link.", .link(later),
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
        let consent = "“MacBook Air” will be able to read every credential. Removing it later can't take that back."
        for (count, sentence) in [(1, "1 undecided change will be lost."), (3, "3 undecided changes will be lost.")] {
            let values = States.add(.pairing(.consent(peer: peer)), founds: true, undecided: count)
            XCTAssertEqual(SyncSheetPresentation(values, now: States.synced).message, "\(consent)\n\(sentence)")
        }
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
            (.device(.accountUnavailable(.unknown)), "Ask Key can't reach iCloud right now; check the connection."),
            (.device(.accountUnavailable(.available)), "Ask Key can't reach iCloud right now; check the connection."),
            (.device(.accountUnavailable(.accountChanged)), "This Mac uses a different Apple Account, so sync stopped."),
            (.device(.managementRequired), "Credential management is locked. Unlock it, then try again."),
            (.device(.secureEnclaveUnavailable), "This Mac has no Secure Enclave, so it can't keep device keys safe and can't pair."),
            (.device(.storageUnavailable), "Ask Key couldn't read or save this Mac's device keys; try again."),
            (.device(.keyCreationFailed), "The Secure Enclave didn't create the keys; try again."),
            (.device(.accountUnavailable(.noAccount)),
             "iCloud is signed out. Sign in with the same Apple Account as your other Mac."),
            (.device(.identityUnusable), "This Mac's device keys no longer work; reset the device identity in Settings."),
            (.device(.accountUnavailable(.restricted)), DevicesPresentation.accountMessage(.restricted)!),
            (.unreadable, "This Mac's sync data couldn't be read."), (.other, "That didn't work. Try again."),
        ]
        for (refusal, sentence) in refusals {
            XCTAssertEqual(adding(.refused(refusal)).message, sentence)
            XCTAssertEqual(SyncSheetPresentation(States.join(.refused(refusal))).message, sentence)
        }
    }

    /// **Cancel** ends a pairing, so it goes with the confirmation (kind 3), from which on the work continues.
    func testClosingIsNotCancelling() {
        let before: Set<String> = ["preparing", "link", "link, copied", "waiting", "code 1, empty", "code 1, typed", "code 1, wrong", "consent",
                                   "consent, founder", "consent, undecided changes", "consent, authenticating", "consent, cancelled",
                                   "consent, failed", "code 2", "link expired", "name of 64 characters", "consent, 64 characters", "link, empty", "link, pasted",
                                   "link, not a sync link", "link, expired", "waiting for code 1", "both codes", "code 2, typed",
                                   "both codes, authenticating",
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
        XCTAssertEqual(adding(.pairing(.showingLink(link))).message, "This link has expired.")
        XCTAssertEqual(adding(.pairing(.showingLink(link))).buttons, [.cancel, .renewLink])
        XCTAssertEqual(adding(.pairing(.showingLink(link))), adding(.linkExpired))
    }

    func testACopiedLinkSaysSoWhileItIsShown() {
        func copied(_ stage: SyncAddValues.Stage) -> String? {
            var values = States.add(stage)
            values.hasCopied = true
            return SyncSheetPresentation(values, now: States.synced).feedback?.text
        }
        XCTAssertEqual(copied(.pairing(.showingLink(States.link(expiresAt: States.synced.addingTimeInterval(1))))), "Copied")
        XCTAssertNil(copied(.pairing(.showingLink(States.link(expiresAt: States.synced)))))
        XCTAssertNil(copied(.pairing(.waitingForJoiner(peer: States.peer(States.air)))))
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
        XCTAssertEqual(redacted, 6, "the screens with a code hold the code itself")
    }

    // MARK: The merge plan

    func testThePlanSaysHowManyAndWhatChanges() {
        XCTAssertTrue(States.join(.plan(States.plan, isChanged: false)).usesAllowRemote, "on until the person turns it off")
        XCTAssertEqual(States.plan.counts, ["11 credentials will be added to this Mac.", "6 from this Mac will join the library.",
                                            "3 are already the same."])
        XCTAssertEqual(SyncMergePlanValues(added: 1, joining: 1, same: 1).counts,
                       ["1 credential will be added to this Mac.", "1 from this Mac will join the library.", "1 is already the same."])
        XCTAssertEqual(SyncMergePlanValues(joining: 2).counts, ["2 from this Mac will join the library."])
        XCTAssertEqual(SyncMergePlanValues().counts, ["0 credentials will be added to this Mac."])
        // The permission is the one that Merge brings with the switch as it stands.
        for (isOn, permission) in [(true, "Allow"), (false, "Ask every time")] {
            XCTAssertEqual(States.plan.changed.map { $0.summary(usesAllowRemote: isOn) },
                           [permission, "Expires 2027-01-01 · In the group “Servers”"])
            let hidden = SyncMergePlanValues.Changed(name: "", settings: [.restored, .group(nil), .permission(on: .hidden, off: .hidden)])
            XCTAssertEqual(hidden.summary(usesAllowRemote: isOn), "Hidden · Ungrouped · Out of the Recycle Bin")
            XCTAssertEqual(SyncMergePlanValues.Setting.recycled.text(usesAllowRemote: isOn), "Recycle Bin")
        }
        let sheet = SyncSheetPresentation(States.join(.plan(States.plan, isChanged: true)))
        XCTAssertEqual(sheet.title, "Review the Merge")
        XCTAssertNil(sheet.message)
        XCTAssertEqual(sheet.content, .plan(States.plan, isChanged: true))
        XCTAssertEqual(sheet.buttons, [.close, .merge(isEnabled: true)])
        // What stops the join is said before what the last action came to, and nothing merges until it is over.
        let stopped = SyncSheetPresentation(States.join(.plan(States.plan, isChanged: false), .pairing(.authenticationCancelled), stop: .iCloud))
        XCTAssertEqual(stopped.feedback, line("Sync is waiting for iCloud."))
        XCTAssertEqual(stopped.buttons, [.close, .merge(isEnabled: false)])
    }
}
