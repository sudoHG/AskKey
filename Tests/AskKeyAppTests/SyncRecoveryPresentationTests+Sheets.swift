import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the sheets say that remove a Mac, make a recovery key and restore, and the words of both languages.
extension SyncRecoveryPresentationTests {
    private typealias Sheet = SyncRecoverySheetPresentation
    private typealias Line = DevicesPresentation.Notice

    /// Every screen of the three sheets, under the name of its state.
    private func sheets() -> [(name: String, sheet: Sheet)] {
        States.removeScreens().map { ("remove: \($0.name)", Sheet($0.values)) }
            + States.keyScreens().map { ("key: \($0.name)", Sheet($0.stage)) }
            + States.restoreScreens().map { ("restore: \($0.name)", Sheet($0.values)) }
    }

    private func check(_ sheet: Sheet, _ title: String, _ message: String?, _ content: Sheet.Content, _ buttons: [Sheet.Button],
                       line: UInt = #line) {
        XCTAssertEqual(sheet.title, title, line: line)
        XCTAssertEqual(sheet.message, message, line: line)
        XCTAssertEqual(sheet.content, content, line: line)
        XCTAssertEqual(sheet.buttons, buttons, line: line)
    }

    // MARK: Remove a Mac

    func testARemoveAsksShowsAndRuns() {
        check(Sheet(States.remove(.asking)), "Remove “MacBook Air”?", "Is this Mac lost or out of your control?", .none,
              [.cancel, .lost(isEnabled: true), .notLost(isEnabled: true)])
        // It can't begin, whatever the answer.
        let refused = Sheet(States.remove(.asking) { $0.failure = .stopped(.iCloud) })
        XCTAssertEqual(refused.feedback, SyncSettingsPresentation.line(of: .iCloud))
        XCTAssertEqual(refused.buttons, [.cancel, .lost(isEnabled: false), .notLost(isEnabled: false)])
        let plain = Sheet.Removal(added: [], clearedKey: nil, choice: nil, choices: [], withoutKey: .never)
        check(Sheet(States.remove()), "Remove “MacBook Air”?",
              "It keeps what it received. Its changes applied on this Mac stay in effect.", .removal(plain),
              [.back, .cancel, .remove])
        check(Sheet(States.remove(.removing)), "Remove “MacBook Air”?", nil, .working, [.close])
        guard case .removal(let six) = Sheet(States.removeScreens().first { $0.name == "it added six Macs" }!.values).content else {
            return XCTFail()
        }
        XCTAssertEqual(six.added.map(\.title), ["Added by “\(Base.longName)”:"])
        XCTAssertEqual(six.added.map(\.names.count), [6])
    }

    /// Nobody was asked then, so it says why nothing has happened, until there is something else to say.
    func testARemoveThatHasChangedSaysSo() {
        func feedback(_ change: @escaping (inout SyncRemoveValues) -> Void) -> Line? {
            Sheet(States.remove {
                $0.isChanged = true
                change(&$0)
            }).feedback
        }
        XCTAssertEqual(feedback { _ in }, Line(text: "Something changed. Review it again.", isWarning: false))
        XCTAssertEqual(feedback { $0.failure = .authenticationFailed }, SyncFailure.authenticationFailed.notice)
        XCTAssertEqual(feedback { $0.isAuthenticating = true }, Line(text: "Waiting for system authentication…", isWarning: false))
        XCTAssertNil(Sheet(States.remove()).feedback)
    }

    /// The consent and the new key end with the sheet, so it does not say that a Remove goes on without it.
    func testOnlyARemoveWithANewKeyCanBeTakenBack() {
        let cases: [(SyncRemoveValues.RecoveryKey, SyncRecoveryKeyChoice, Sheet.Button)] = [
            (.setByAnother, .replace, .cancel), (.setByAnother, .clear, .close), (.setByAnother, .keep, .close),
            // What was chosen before the key was gone counts for nothing.
            (.none, .replace, .close), (.setByThatMac, .replace, .close),
        ]
        for (key, choice, button) in cases {
            XCTAssertEqual(Sheet(States.remove(.removing) { ($0.recoveryKey, $0.choice) = (key, choice) }).buttons, [button])
        }
    }

    /// Which of the three, and whether the last Mac stays without a key.
    func testTheKeyIsChosenOnlyIfAnotherMacSetIt() {
        func removal(_ key: SyncRemoveValues.RecoveryKey, _ choice: SyncRecoveryKeyChoice = .keep,
                     leavesOne: Bool) -> Sheet.Removal? {
            let values = States.remove { ($0.recoveryKey, $0.choice, $0.leavesOneMember) = (key, choice, leavesOne) }
            guard case .removal(let removal) = Sheet(values).content else { return nil }
            return removal
        }
        XCTAssertEqual(removal(.setByAnother, leavesOne: false)?.choices, [.keep, .clear, .replace])
        XCTAssertEqual(removal(.setByThatMac, leavesOne: false)?.choices, [])
        // Without a flow that makes a key there is nothing to replace it with.
        guard case .removal(let two) = Sheet(States.remove { ($0.recoveryKey, $0.canReplaceKey) = (.setByAnother, false) }).content
        else { return XCTFail() }
        XCTAssertEqual(two.choices, [.keep, .clear])
        for choice in [SyncRecoveryKeyChoice.keep, .clear, .replace] {
            XCTAssertEqual(removal(.setByAnother, choice, leavesOne: false)?.choice, choice)
            XCTAssertEqual(removal(.setByAnother, choice, leavesOne: false)?.withoutKey, .never)
            XCTAssertEqual(removal(.setByAnother, choice, leavesOne: true)?.withoutKey, choice == .clear ? .stands : .notChosen)
            XCTAssertNil(removal(.setByAnother, choice, leavesOne: true)?.clearedKey)
        }
        for key in [SyncRemoveValues.RecoveryKey.none, .setByThatMac] {
            XCTAssertNil(removal(key, leavesOne: true)?.choice)
            XCTAssertEqual(removal(key, leavesOne: true)?.withoutKey, .stands)
            XCTAssertEqual(removal(key, leavesOne: false)?.withoutKey, .never)
            XCTAssertEqual(removal(key, leavesOne: false)?.clearedKey,
                           key == .setByThatMac ? "It set the recovery key. Removing it clears the key." : nil)
        }
        XCTAssertEqual(SyncRemoveValues(mac: Base.air).choice, .keep)
    }

    /// A new key if the person replaced it, an offer if it went with its Mac: the screens of the recovery key itself.
    func testTheStepAfterARemoveIsTheKeysOwn() {
        for stage in [SyncRecoveryKeyStage.offer, .working, .failed(.other), .overtaken, States.newKey()] {
            XCTAssertEqual(Sheet(States.remove(.recoveryKey(stage))), Sheet(stage))
        }
    }

    // MARK: The recovery key

    func testTheRecoveryKeyIsOfferedMadeAndSaved() {
        check(Sheet(SyncRecoveryKeyStage.offer), "Recovery Key", Self.withoutKey, .none, [.later, .create])
        check(Sheet(SyncRecoveryKeyStage.working), "Recovery Key", "Preparing…", .working, [.close])
        for (failure, text) in [(SyncFailure.stopped(.iCloud), "Sync is waiting for iCloud."), (.other, "That didn't work. Try again."),
                                (.authenticationFailed, "System authentication didn't succeed; you can confirm again.")] {
            check(Sheet(SyncRecoveryKeyStage.failed(failure)), "Recovery Key", text, .none, [.close, .tryAgain])
        }
        // It takes an update, another library or another Apple Account.
        for stop in [SyncStop.needsNewerVersion, .libraryGone, .otherAccount] {
            let failure = SyncFailure.stopped(stop)
            check(Sheet(SyncRecoveryKeyStage.failed(failure)), "Recovery Key", failure.notice.text, .none, [.close])
        }
        for isConfirmed in [false, true] {
            check(Sheet(States.newKey(isConfirmed: isConfirmed)), "Save Your Recovery Key",
                  "This key and your iCloud data can open the library. Keep the key outside your Apple Account.",
                  .newKey(SyncShownRecoveryKey(key: States.key, isConfirmed: isConfirmed)), [.close, .done(isEnabled: isConfirmed)])
        }
        XCTAssertEqual(Sheet(States.newKey(isConfirmed: true, .other)).feedback, SyncFailure.other.notice)
        XCTAssertNil(Sheet(States.newKey(isConfirmed: true)).feedback)
        check(Sheet(SyncRecoveryKeyStage.overtaken), "Recovery Key", "The key that was just shown no longer works.", .none, [.close])
        // Only the offer says that the restore is done.
        XCTAssertEqual(Sheet(.offer, afterRestore: true).title, "Restored")
        for stage in [SyncRecoveryKeyStage.working, .failed(.other), States.newKey()] {
            XCTAssertEqual(Sheet(stage, afterRestore: true), Sheet(stage))
        }
    }

    // MARK: Restore from iCloud

    func testARestoreGoesFromTheKeyToTheLibrary() {
        let title = "Restore from iCloud"
        check(Sheet(States.restore(.key(nil))), title, nil, .keyEntry, [.cancel, .open])
        XCTAssertNil(Sheet(States.restore(.key(nil))).feedback)
        let day = DevicesPresentation.date(Base.synced, time: false)
        for (problem, text) in [
            (SyncRestoreKeyProblem.typo,
             "This recovery key is incomplete or has a typo. Check each group of four characters and try again."),
            (.opensNothing, "This recovery key doesn't open any synced library."),
            (.replaced(Base.synced), "This recovery key was replaced or removed on \(day)."),
        ] {
            XCTAssertEqual(Sheet(States.restore(.key(problem))).feedback, Line(text: text, isWarning: true))
        }
        XCTAssertEqual(Sheet(States.restore(.key(nil), .stopped(.iCloud))).feedback, SyncSettingsPresentation.line(of: .iCloud))
        check(Sheet(States.restore(.reading)), title, "Getting the library…", .working, [.cancel])

        let lastActive = "Last active \(DevicesPresentation.date(Base.synced, time: true))"
        let hint = "If one of these Macs is still yours, add this Mac from it instead."
        for (macs, count) in [([Base.studio], "1 Mac"), ([Base.studio, Base.air], "2 Macs")] {
            check(Sheet(States.restore(.library(.init(macs: macs, lastActive: Base.synced)))), title, hint,
                  .library(.init(macs: [BackupNameList(id: "library", title: count, names: macs)], lastActive: lastActive)), [.cancel, .review])
        }
        // Every Mac has left it.
        check(Sheet(States.restore(.library(.init(macs: [], lastActive: Base.synced)))), title, nil,
              .library(.init(macs: [], lastActive: lastActive)), [.cancel, .review])
    }

    func testAPreviewSaysOnlyWhatThereIs() {
        func check(_ preview: SyncRestoreCounts, message: String?, added: String, _ lines: [String], _ buttons: [Sheet.Button],
                   line: UInt = #line) {
            let library = SyncRestoreLibrary(macs: [Base.air], lastActive: Base.synced)
            let shown = Sheet.Library(macs: [BackupNameList(id: "library", title: "1 Mac", names: [Base.air])],
                                      lastActive: "Last active \(DevicesPresentation.date(Base.synced, time: true))")
            for isChanged in [false, true] {
                let content = Sheet.Preview(added: added, addsNothing: preview.added == 0, lines: lines)
                self.check(Sheet(States.restore(.preview(preview, changedLibrary: isChanged ? library : nil))), "Restore from iCloud",
                           message, .preview(content, changedLibrary: isChanged ? shown : nil), buttons, line: line)
            }
        }
        check(.init(added: 14), message: nil, added: "14 credentials", [], [.cancel, .restore(isEnabled: true, replaces: false)])
        check(States.onePreview, message: "This replaces the 1 credential on this Mac.", added: "1 credential", [
            "1 change is missing.", "1 change needs a newer Ask Key.", "1 conflict will be kept as separate credentials.",
            "1 undecided change will be lost.",
        ], [.exportBackup, .cancel, .restore(isEnabled: true, replaces: true)])
        check(States.fullPreview, message: "This replaces the 1,000 credentials on this Mac.", added: "1,000 credentials", [
            "3 changes are missing.", "4 changes need a newer Ask Key.", "2 conflicts will be kept as separate credentials.",
            "5 undecided changes will be lost.",
        ], [.exportBackup, .cancel, .restore(isEnabled: true, replaces: true)])
        // Nothing would come back, so nothing is replaced.
        check(.init(replaced: 9), message: "This replaces the 9 credentials on this Mac.", added: "0 credentials", [],
              [.exportBackup, .cancel, .restore(isEnabled: false, replaces: true)])
    }

    func testARestoreEndsWithTheOfferOrWithWhatIsMissing() {
        check(Sheet(States.restore(.replacing)), "Restore from iCloud", nil, .working, [.close])
        check(Sheet(States.restore(.foundingStopped)), "Restored", "The synced library isn't in iCloud yet.", .none, [.close])
        for stage in [SyncRecoveryKeyStage.offer, .working, States.newKey()] {
            XCTAssertEqual(Sheet(States.restore(.recoveryKey(stage))), Sheet(stage, afterRestore: true))
        }
    }

    // MARK: What the sheets share

    func testTheAuthenticationIsSaidWhereItWasAskedFor() {
        for (busy, failed) in [
            (Sheet(States.remove { $0.isAuthenticating = true }), Sheet(States.remove { $0.failure = .authenticationFailed })),
            (Sheet(States.restore(.preview(States.preview), isAuthenticating: true)),
             Sheet(States.restore(.preview(States.preview), .authenticationFailed))),
        ] {
            XCTAssertTrue(busy.isBusy)
            XCTAssertEqual(busy.feedback, Line(text: "Waiting for system authentication…", isWarning: false))
            XCTAssertFalse(failed.isBusy)
            XCTAssertEqual(failed.feedback, SyncFailure.authenticationFailed.notice)
        }
    }

    /// In the words that the other sync screens have for the same.
    func testEveryFailureHasItsWords() {
        for stop in [SyncStop.otherAccount, .iCloud, .needsNewerVersion, .notResponding] {
            XCTAssertEqual(SyncFailure.stopped(stop).notice, SyncSettingsPresentation.line(of: stop))
        }
        XCTAssertEqual(SyncFailure.authenticationCancelled.notice.text,
                       PairingSheetPresentation.authenticationFeedback(.authenticationCancelled))
        XCTAssertEqual(SyncFailure.authenticationFailed.notice.text,
                       PairingSheetPresentation.authenticationFeedback(.authenticationFailed))
        XCTAssertNotEqual(SyncFailure.authenticationCancelled.notice, SyncFailure.authenticationFailed.notice)
        for (_, values, _) in Base.addScreens() {
            guard case .refused(let refusal) = values.stage else { continue }
            let notice = SyncFailure.refused(refusal).notice
            XCTAssertEqual(notice, Line(text: SyncSheetPresentation(Base.join(.refused(refusal))).message!, isWarning: true))
        }
        XCTAssertEqual(SyncFailure.other.notice, Line(text: "That didn't work. Try again.", isWarning: true))
    }

    /// Return removes, replaces and answers nothing. What it does is the one thing that goes on.
    func testNothingThatRemovesOrReplacesIsOnReturn() {
        let roles: [(Sheet.Button, SyncSheetButton.Role)] = [
            (.back, .plain), (.exportBackup, .plain), (.lost(isEnabled: true), .plain), (.notLost(isEnabled: true), .plain), (.remove, .danger),
            (.restore(isEnabled: true, replaces: true), .danger), (.restore(isEnabled: true, replaces: false), .primary),
            (.create, .primary), (.tryAgain, .primary), (.open, .primary), (.review, .primary), (.done(isEnabled: true), .primary),
            (.cancel, .cancel), (.close, .cancel), (.later, .cancel),
        ]
        for (button, role) in roles { XCTAssertEqual(button.role, role, "\(button)") }
        for (name, sheet) in sheets() {
            XCTAssertLessThanOrEqual(sheet.buttons.filter { $0.role == .primary }.count, 1, name)
            XCTAssertEqual(sheet.buttons.filter { $0.role == .cancel }.count, 1, "\(name): Escape always has one meaning")
        }
    }

    // MARK: The key is a secret

    /// Hosted, `SyncRecoveryRenderTests` looks for it.
    func testTheKeyPrintsNowhere() {
        let key = States.key.groupedText
        let parts = [key, key.replacingOccurrences(of: "-", with: "")] + key.split(separator: "-").map(String.init)
        XCTAssertEqual(parts.count, 9)
        var printed: [String] = []
        func print(_ value: some Any) {
            var dumped = ""
            dump(value, to: &dumped)
            printed += ["\(value)", String(reflecting: value), dumped]
        }
        for state in States.keyScreens() { print(state.stage); print(Sheet(state.stage)) }
        for state in States.removeScreens() { print(state.values); print(Sheet(state.values)) }
        for state in States.restoreScreens() { print(state.values); print(Sheet(state.values)) }
        XCTAssertTrue(printed.contains { $0.contains("redacted") })
        for text in printed {
            for part in parts { XCTAssertFalse(text.contains(part), text) }
        }
        // Another key is another value, though both print alike.
        XCTAssertNotEqual(States.newKey(), .key(SyncShownRecoveryKey(key: .generate())))
        XCTAssertEqual(States.newKey(), .key(SyncShownRecoveryKey(key: States.key)))
    }

    // MARK: Both languages

    /// Everything that the group and the sheets can say, but for names.
    private func texts() -> [String] {
        let rows = States.group().flatMap { SyncSettingsPresentation($0.values).rows }
        let group = rows.flatMap { row -> [String] in
            let texts: [String] = switch row {
            case .question(let text, _): [text]
            case .recoveryKey(let title, let lines, _): [title] + lines.map(\.text)
            case .member(let member): member.failure.map { [$0.text] } ?? []
            case .libraryGone(let lines, _): lines.map(\.text)
            case .begun(let line, let stop, _): [line.text] + (stop.map { [$0.text] } ?? [])
            default: []
            }
            return texts + row.libraryButtons.map(\.title)
        }
        let screens = sheets().flatMap { _, sheet -> [String] in
            var texts: [String] = switch sheet.content {
            case .none, .working, .newKey, .keyEntry: []
            case .removal(let removal): removal.added.compactMap(\.title) + (removal.clearedKey.map { [$0] } ?? [])
            case .library(let library): library.macs.compactMap(\.title) + [library.lastActive]
            case .preview(let preview, _): [preview.added] + preview.lines
            }
            texts += [sheet.title, sheet.message, sheet.feedback?.text].compactMap { $0 }
            texts += sheet.buttons.map { appLocalized($0.title) }
            return texts
        }
        return group + screens
    }

    /// The pseudo-language marks what comes from the catalog, and no screen says anything in English while the App is Chinese.
    func testEveryStringHasBothLanguages() {
        AppLanguage.current = "qps-ploc"
        for text in texts() { XCTAssertTrue(text.contains("[!!") && text.contains("!!]"), text) }
        AppLanguage.current = "zh-Hans"
        let chinese = Set(texts())
        for text in chinese { XCTAssertNotNil(text.range(of: #"\p{Han}"#, options: .regularExpression), text) }
        XCTAssertGreaterThan(chinese.count, 60)
    }

    /// In Chinese too the ellipsis ends the sentence.
    func testALeaveThatStillSendsNamesItsCredentialsInChinese() {
        AppLanguage.current = "zh-Hans"
        for (names, count, sentence) in [(["NAS"], 1, "可能还没发到其他 Mac：NAS。"), (["NAS"], 2, "可能还没发到其他 Mac：NAS、…"),
                                         (["A", "B", "C", "D", "E", "F"], 6, "可能还没发到其他 Mac：A、B、C、D、E、…")] {
            let rows = SyncSettingsPresentation(States.asking(.leave(.unsent(names, count: count)))).rows
            XCTAssertTrue(rows.contains { if case .question(sentence, _) = $0 { true } else { false } }, sentence)
        }
    }

    /// The words of the specification's copy tables, and those that this part adds to them (#513).
    func testTheChineseWordsAreThoseOfTheSpecification() {
        let words = [
            "It keeps what it received. Its changes applied on this Mac stay in effect.":
                "它会保留已收到的内容，已在本机生效的更改继续有效。",
            "This Mac set the recovery key. Leaving clears it.": "恢复密钥是本机设的，退出后会清除该密钥。",
            "This starts a new synced library from this Mac. Your other Macs have to join again.":
                "将以本机的凭证新建同步凭证库，其他 Mac 需要重新加入。",
            "Start Over": "重新开始", "Start Over…": "重新开始…",
            "The synced library isn't in iCloud yet.": "同步凭证库尚未存入 iCloud。",
            "%lld undecided changes will be lost.": "%lld 项未决定的更改将丢失。",
            "%lld undecided change will be lost.": "%lld 项未决定的更改将丢失。",
            "Remove its old entry on another Mac.": "请在另一台 Mac 上移除它的旧条目。",
            "Something changed. Review it again.": "内容有变化，请重新确认。",
            "The key that was just shown no longer works.": "刚才显示的密钥已作废。",
            "Try Again": "重试", "Restored": "已恢复", "Replace…": "更换…", "Later": "稍后再说",
            "Last active %@": "最近活动 %@", "%lld Macs": "%lld 台 Mac", "%lld Mac": "%lld 台 Mac",
        ]
        let chinese = AppLanguage.table(language: "zh-Hans"), pseudo = AppLanguage.table(language: "qps-ploc")
        for (key, value) in words {
            XCTAssertEqual(chinese[key], value, key)
            XCTAssertEqual(pseudo[key], "[!!\(key)!!]")
        }
    }
}
