import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the rows, the page, the Recycle Bin and the three sheets say about what a person has to decide (#511).
extension SyncPresentationTests {
    private typealias Row = SyncSettingsPresentation.Row

    private func decisions(_ values: SyncSettingsValues) -> [SyncDecisionRow]? {
        SyncSettingsPresentation(values).rows.compactMap { if case .decisions(let rows) = $0 { rows } else { nil } }.first
    }

    private func shown(_ rows: [SyncDecisionRow]) -> [String] {
        rows.map { [$0.title, $0.detail, $0.buttonTitle, $0.isEnabled ? nil : "off"].compactMap { $0 }.joined(separator: " | ") }
    }

    // MARK: The rows

    func testEachKindHasItsSentenceAndItsButton() {
        XCTAssertEqual(shown(States.decisions.rows()), [
            "Changes from “iMac” | Choose…",
            "Changes from removed Mac “MacBook Air” | Choose…",
            "Two credentials are named “NAS” | Rename…",
            "Deploy Key | Changed here and on “MacBook Air” | Choose…",
            "Model Archive | Deleted on “MacBook Air”, changed here | Choose…",
            "Staging Database | Deleted here, changed on “MacBook Air” | Choose…",
        ])
        // Neither a Mac's name nor a credential's has to be known.
        let unknown = SyncDecisions(holds: [States.hold(1, mac: nil)], conflicts: [States.conflict(2, name: nil, mac: nil)])
        XCTAssertEqual(shown(unknown.rows()), ["Changes from removed Mac “Mac” | Choose…",
                                               "Credential | Changed here and on “Mac” | Choose…"])
        XCTAssertEqual(States.decisions.rows()[3].sentence, "Changed here and on “MacBook Air”")
        XCTAssertEqual(States.decisions.rows()[2].sentence, "Two credentials are named “NAS”")
    }

    func testARowsKindStandsInOrderAndByNameWithinIt() {
        let names = ["Synthetic 10", "synthetic 2", "Synthetic 1"]
        let decisions = SyncDecisions(
            holds: names.enumerated().map { States.hold($0 + 1, writer: $0 + 1, mac: $1) },
            collisions: names.enumerated().map { States.collision($0 + 11, name: $1) },
            conflicts: names.enumerated().map { States.conflict($0 + 21, name: $1) })
        let sorted = ["Synthetic 1", "synthetic 2", "Synthetic 10"]
        XCTAssertEqual(decisions.rows().map(\.title), sorted.map { "Changes from removed Mac “\($0)”" }
            + sorted.map { "Two credentials are named “\($0)”" } + sorted)
    }

    func testWhatWaitsForAnotherDecisionHasNoRowUntilThen() {
        for wait in [SyncDecisionWait.collision, .conflict, .heldVersion(admission: States.digest(9), macName: States.studio)] {
            let waiting = SyncDecisions(holds: [States.hold(1, waitsFor: wait)], collisions: [States.collision(2, waitsFor: wait)],
                                        conflicts: [States.conflict(3, waitsFor: wait)])
            XCTAssertEqual(waiting.rows(), [], "\(wait)")
        }
        // Only this Mac's next send is missing, or an original that has not arrived: the button is off, and nothing more is
        // said.
        for wait in [SyncDecisionWait.send, .original] {
            let sending = SyncDecisions(holds: [States.hold(1, waitsFor: wait)], conflicts: [States.conflict(3, waitsFor: wait)])
            XCTAssertEqual(shown(sending.rows()), ["Changes from removed Mac “MacBook Air” | Choose… | off",
                                                   "Deploy Key | Changed here and on “MacBook Air” | Choose… | off"])
        }
        // One that can be decided opens the sheet for all of them.
        let mixed = SyncDecisions(holds: [States.hold(1, waitsFor: .send), States.hold(2)])
        XCTAssertEqual(mixed.rows().map(\.isEnabled), [true])
    }

    func testTheRowsStandWhereverTheGroupHasTheMembersOrTheIntro() {
        for (name, values) in States.group() {
            var values = values
            let before = SyncSettingsPresentation(values).rows
            values.decisions = States.decisions
            let rows = SyncSettingsPresentation(values).rows
            let hasPlace = before.contains { row in
                switch row {
                case .member, .intro: true
                default: false
                }
            }
            XCTAssertEqual(rows.count, before.count + (hasPlace ? 1 : 0), name)
            guard hasPlace, let index = rows.firstIndex(of: .decisions(States.decisions.rows())) else { continue }
            XCTAssertEqual(Array(rows[..<index] + rows[(index + 1)...]), before, name)
            // Below an Add that has not ended, and above everything that comes after the notices. In no library they are last.
            let isMember = rows.contains { if case .member = $0 { true } else { false } }
            let above = isMember && rows[..<index].contains { if case .notice(_, .notice, _) = $0 { true } else { false } }
            let below = rows[index...].contains { row in
                switch row {
                case .intro, .start, .member, .begun: true
                default: false
                }
            }
            XCTAssertFalse(above || below, name)
        }
        // In no library too, where they come last.
        XCTAssertEqual(SyncSettingsPresentation(States.values(.noLibrary) { $0.decisions = States.decisions }).rows.last,
                       .decisions(States.decisions.rows()))
        XCTAssertNil(decisions(States.member(States.status())), "nothing to decide has no row")
    }

    // MARK: A credential's page and the Recycle Bin

    func testAPageShowsTheFirstThatCanBeDecidedNow() {
        let decisions = SyncDecisions(
            holds: [States.hold(1, credential: "a", waitsFor: .send), States.hold(2, credential: "b")],
            collisions: [States.collision(3, credential: "a", waitsFor: .heldVersion(admission: States.digest(1), macName: nil))],
            conflicts: [States.conflict(4, credential: "a"), States.conflict(5, credential: "c", waitsFor: .send)])
        XCTAssertEqual(decisions.row(for: "a")?.sentence, "Changed here and on “MacBook Air”")
        XCTAssertEqual(decisions.row(for: "a")?.isEnabled, true)
        XCTAssertEqual(decisions.row(for: "b")?.sentence, "Changes from removed Mac “MacBook Air”")
        XCTAssertEqual(decisions.row(for: "c")?.isEnabled, false)
        XCTAssertNil(decisions.row(for: "d"))
        // From a page the sheet has only the changes of its credential.
        guard case .held(let changes) = decisions.row(for: "b")?.subject else { return XCTFail("no held changes") }
        XCTAssertEqual(changes.holds.map(\.credentialID), ["b"])
        XCTAssertEqual(changes.credentialID, "b")
    }

    func testAPageTakesNoEditThatTheVaultRefuses() {
        let cases: [(SyncDecisions, edit: Bool, delete: Bool)] = [
            (SyncDecisions(), true, true),
            (SyncDecisions(holds: [States.hold(1, credential: "a")]), false, false),
            (SyncDecisions(holds: [States.hold(1, credential: "a", waitsFor: .conflict)]), false, false),
            (SyncDecisions(collisions: [States.collision(1, credential: "a")]), false, false),
            (SyncDecisions(conflicts: [States.conflict(1, credential: "a")]), false, false),
            (SyncDecisions(conflicts: [States.conflict(1, credential: "a", isLocalOnly: true)]), true, false),
            (SyncDecisions(conflicts: [States.conflict(1, credential: "a", isLocalOnly: true), States.conflict(2, credential: "a")]),
             false, false),
        ]
        for (index, (decisions, edit, delete)) in cases.enumerated() {
            XCTAssertEqual(decisions.allowsEditing("a"), edit, "\(index)")
            XCTAssertEqual(decisions.allowsDeleting("a"), delete, "\(index)")
            XCTAssertTrue(decisions.allowsEditing("b") && decisions.allowsDeleting("b"), "\(index)")
        }
    }

    // MARK: The table

    private func table(_ sides: States.Sides, isRevealed: Bool = false) -> [String] {
        let table = SyncComparison(sides.masked, macName: States.air, revealed: isRevealed ? sides.revealed : nil)
        return [table.columns.joined(separator: " | ")] + table.lines.map { line in
            ([line.label] + line.cells.map { $0.texts.isEmpty ? "—" : $0.texts.map(\.text).joined(separator: " + ") })
                .joined(separator: " | ")
        }
    }

    func testATableHasOneLineForEachFieldThatDiffers() {
        let day = DevicesPresentation.date(States.synced, time: false)
        XCTAssertEqual(table(States.everything), [
            "This Mac | MacBook Air", "Name | Deploy Key | Deploy Key 2", "Group | Servers | —",
            "Agent Permission | Ask every time | Allow", "Expires | — | 2027-01-24",
            "Instructions for Agent | Only for the staging host. | —", "Private notes | •••••••• | ••••••••", "Recycle Bin | \(day) | —",
            "Value | •••••••• + environment variable DEPLOY_KEY | •••••••• + environment variable STAGING_DEPLOY_KEY",
        ])
        XCTAssertEqual(table(States.values), ["This Mac | MacBook Air", "Value | •••••••• | ••••••••"])
        XCTAssertEqual(table(States.values, isRevealed: true),
                       ["This Mac | MacBook Air", "Value | \(States.ownSecret) | \(States.otherSecret)"])
        XCTAssertEqual(table(States.everything, isRevealed: true)[6], "Private notes | \(States.ownNote) | \(States.otherNote)")
    }

    func testEachFieldAloneIsTheOnlyLine() {
        let labels: [(SyncDifference, String)] = [
            (.name, "Name"), (.group, "Group"), (.permission, "Agent Permission"), (.expiry, "Expires"),
            (.usageInstructions, "Instructions for Agent"), (.privateNotes, "Private notes"), (.isRecycled, "Recycle Bin"),
            (.mapping(component: nil), "Value"), (.content(component: nil), "Value"),
        ]
        for (difference, label) in labels {
            let sides = SyncSides(thisMac: States.everything.masked.thisMac, other: States.everything.masked.other, differences: [difference])
            XCTAssertEqual(SyncComparison(sides, macName: nil).lines.map(\.label), [label])
            XCTAssertEqual(SyncComparison.changedFields(sides), [label])
        }
    }

    func testAComponentShowsItsContentItsFileItsMaskingOrItsMapping() {
        let lines = table(States.components), revealed = table(States.components, isRevealed: true)
        XCTAssertEqual(lines, [
            "This Mac | MacBook Air", "Password | •••••••• | ••••••••", "Certificate File | •••••••• | ••••••••",
            "Username | •••••••• | ••••••••", "Port | environment variable PORT | not delivered",
            "Region | — | •••••••• + environment variable REGION",
        ])
        let sizes = [1_204, 2_310].map { ByteCountFormatter.string(fromByteCount: $0, countStyle: .file) }
        XCTAssertEqual(revealed, [
            "This Mac | MacBook Air", "Password | \(States.ownSecret) | \(States.otherSecret)",
            "Certificate File | \(States.ownFile) · \(sizes[0]) | \(States.otherFile) · \(sizes[1])",
            "Username | Masking: on | Masking: off", "Port | environment variable PORT | not delivered",
            "Region | — | synthetic-region + environment variable REGION",
        ])
        // One text against one file: neither Mac has what the other calls its content.
        XCTAssertEqual(table(States.textOrFile), [
            "This Mac | MacBook Air", "Value | •••••••• + environment variable DEPLOY_KEY | —",
            "File | — | •••••••• + temporary file KEY_FILE",
        ])
    }

    func testASideStandsAloneBesideADeletionOrItsEqual() {
        XCTAssertEqual(table(States.deletedThere), [
            "This Mac", "Name | Deploy Key", "Group | Servers", "Agent Permission | Allow", "Expires | —",
            "Instructions for Agent | Only for the staging host.", "Private notes | ••••••••",
            "Value | •••••••• + environment variable DEPLOY_KEY",
        ])
        XCTAssertEqual(table(States.deletedHere).first, "MacBook Air")
        XCTAssertEqual(table(States.deletedHere, isRevealed: true)[6], "Private notes | —", "an empty note is none")
        XCTAssertEqual(table(States.same).first, "MacBook Air")
        XCTAssertEqual(table(States.same).count, 8)
    }

    func testOnlyATableWithSomethingHiddenHasARevealButton() {
        func hasSecrets(_ differences: Set<SyncDifference>) -> Bool {
            SyncComparison(SyncSides(thisMac: States.everything.masked.thisMac, other: States.everything.masked.other,
                                     differences: differences), macName: nil).hasSecrets
        }
        XCTAssertFalse(hasSecrets([.name, .permission, .mapping(component: nil)]))
        XCTAssertTrue(hasSecrets([.privateNotes]))
        XCTAssertTrue(hasSecrets([.content(component: nil)]))
        XCTAssertTrue(SyncComparison(States.values.masked, macName: nil, revealed: States.values.revealed).hasSecrets,
                      "it can be hidden again")
    }

    // MARK: The sheet for held changes

    private func item(_ hold: SyncHold, _ sides: States.Sides? = nil, isInLibrary: Bool = true) -> SyncHeldItem {
        States.sheet(States.held([hold]), sides.map { [$0] } ?? [], isInLibrary: isInLibrary).heldItems[0]
    }

    func testAHeldChangeNamesWhatKeepAndDiscardWouldDo() {
        let keep = item(States.hold(1), States.allowed)
        XCTAssertEqual(keep.title, "Deploy Key")
        XCTAssertEqual(keep.fields, ["Agent Permission", "Value"])
        XCTAssertTrue(keep.setsAllow)
        XCTAssertEqual(keep.notes, [])
        XCTAssertTrue(keep.canOpen)
        XCTAssertFalse(item(States.hold(1)).canOpen, "its sides are not known")
        // Nothing is said of a permission that Keep does not change, or that it cannot set.
        XCTAssertFalse(item(States.hold(1), States.values).setsAllow)
        let both = States.Sides(States.text(permission: .allowed), States.text(States.otherSecret, permission: .allowed), [.name])
        XCTAssertFalse(item(States.hold(1), both).setsAllow)
        XCTAssertFalse(item(States.hold(1, choices: [.discard]), States.allowed).setsAllow)
        XCTAssertTrue(item(States.hold(1, isWithdrawn: true), both).setsAllow, "its credential is hidden here until Keep")
        XCTAssertFalse(item(States.hold(1, isWithdrawn: true), States.values).setsAllow)
        XCTAssertTrue(item(States.hold(1), States.deletedHere).setsAllow, "a credential that is gone here comes back with Allow")

        XCTAssertEqual(item(States.hold(1, discardDeletes: true)).notes, ["Discard deletes it on every Mac."])
        XCTAssertEqual(item(States.hold(1, discardDeletes: true), isInLibrary: false).notes, ["Discard moves it to the Recycle Bin."])
        XCTAssertEqual(item(States.hold(1, isOnThisMac: false, discardDeletes: true)).notes, ["Discard deletes it on every Mac."])
        XCTAssertEqual(item(States.hold(1, isOnThisMac: false, discardDeletes: true), isInLibrary: false).notes, [], "nothing here goes to the bin")
        XCTAssertEqual(item(States.hold(1, isDeletion: true)).notes, ["Deleted on “MacBook Air”"])
        let unnamed = item(States.hold(1, name: nil, isDeletion: true))
        XCTAssertEqual([unnamed.title] + unnamed.notes, ["Deleted on “MacBook Air”"], "the note stands alone")
        let cleanup = item(States.hold(1, .cleanup))
        XCTAssertEqual([cleanup.title] + cleanup.notes + cleanup.fields, ["Deploy Key"])
        XCTAssertFalse(cleanup.canOpen)
    }

    func testAChangeThatWaitsForOneOnTheSheetGoesWithIt() {
        let first = States.hold(1), second = States.hold(2, origin: 1, waitsFor: .heldVersion(admission: States.digest(1), macName: States.air))
        var sheet = States.sheet(States.held([first, second]), [States.values, States.values])
        XCTAssertEqual(sheet.checked, [first, second])
        XCTAssertEqual(sheet.heldItems.map(\.canCheck), [true, true])
        XCTAssertEqual(sheet.heldItems.flatMap(\.notes), [])
        sheet.unchecked = [first.digest]
        XCTAssertEqual(sheet.checked, [])
        XCTAssertEqual(sheet.heldItems.map(\.canCheck), [true, false])
        sheet.unchecked = [second.digest]
        XCTAssertEqual(sheet.checked, [first])
    }

    /// What the first decision leaves is what the second one is about, so that one is shown again before it is decided.
    func testOneDecisionTakesOneChangeOfEachCredential() {
        let first = States.hold(1), follower = States.hold(2, origin: 1, waitsFor: .heldVersion(admission: States.digest(1), macName: States.air))
        let later = States.hold(3, origin: 1), other = States.hold(4, name: "NAS"), cleanup = States.hold(5, .cleanup, name: "OpenAI API")
        var sheet = States.sheet(States.held([first, follower, later, other, cleanup]), Array(repeating: States.values, count: 4))
        XCTAssertEqual(sheet.checked.count, 5)
        XCTAssertEqual(sheet.next(.discard), [first, other, cleanup])
        XCTAssertEqual(sheet.next(.keep), [first, other], "a cleanup offers no Keep")
        sheet.unchecked = [first.digest]
        XCTAssertEqual(sheet.next(.keep), [later, other])
    }

    /// A cleanup has nothing to show.
    func testAChangeWithoutItsSidesCannotBeDecided() {
        let shown = States.hold(1, name: "A"), unread = States.hold(2, name: "B"), cleanup = States.hold(3, .cleanup, name: "C")
        let sheet = States.sheet(States.held([shown, unread, cleanup]), [States.values])
        XCTAssertEqual(sheet.heldItems.map(\.canCheck), [true, false, true])
        XCTAssertEqual(sheet.next(.discard), [shown, cleanup])
        XCTAssertEqual(States.sheet(States.held([unread])).next(.keep), [])
    }

    func testAChangeThatWaitsForAnotherMacSaysSo() {
        let waiting = States.hold(1, waitsFor: .heldVersion(admission: States.digest(9), macName: States.studio))
        let unknown = States.hold(2, waitsFor: .heldVersion(admission: States.digest(8), macName: nil)), sending = States.hold(3, waitsFor: .send)
        let sheet = States.sheet(States.held([waiting, unknown, sending]), Array(repeating: States.values, count: 3))
        XCTAssertEqual(sheet.heldItems.map(\.notes), [["Keep or discard the changes from “Mac Studio” first."],
                                                      ["Keep or discard the changes from “Mac” first."], []])
        XCTAssertEqual(sheet.heldItems.map(\.canCheck), [false, false, false])
        XCTAssertEqual(sheet.checked, [])
        XCTAssertFalse(sheet.can(.keep) || sheet.can(.discard))
        // What waits for a conflict or a collision is not on the sheet until that is decided.
        XCTAssertEqual(States.sheet(States.held([States.hold(1), States.hold(2, waitsFor: .conflict), States.hold(3, waitsFor: .collision)]))
            .holds.map(\.digest), [States.digest(1)])
    }

    func testKeepIsOffIfNoneOfThemOffersIt() {
        let cleanup = States.hold(1, .cleanup), other = States.hold(2)
        var sheet = States.sheet(States.held([cleanup, other]), [States.values])
        XCTAssertTrue(sheet.can(.keep) && sheet.can(.discard))
        sheet.unchecked = [other.digest]
        XCTAssertFalse(sheet.can(.keep))
        XCTAssertTrue(sheet.can(.discard))
        for work in [SyncDecisionSheet.Work.reading, .acting, .rereading] {
            sheet = States.sheet(States.held([other]), [States.values]) { $0.work = work }
            XCTAssertFalse(sheet.can(.keep) || sheet.can(.discard), "\(work)")
        }
    }

    func testTheChangesOfOneCredentialStayInTheVaultsOrder() {
        // The later version carries another name, which must not take it away from the first.
        let holds = [States.hold(1, name: "Zebra"), States.hold(2, name: "Apple", origin: 1), States.hold(3, name: "Mango"),
                     States.hold(4, name: "Banana", origin: 3)]
        XCTAssertEqual(States.sheet(States.held(holds)).holds.map(\.name), ["Mango", "Banana", "Zebra", "Apple"])
    }

    // MARK: Names and languages

    func testTheNamesOfCopiesAreNumbered() {
        for (language, names) in [("en", ["(from Mac mini)", "(from Mac mini 2)"]), ("zh-Hans", ["（来自 Mac mini）", "（来自 Mac mini 2）"])] {
            AppLanguage.current = language
            let suffix = SyncDecisionText.renameSuffix(mac: States.mini)
            XCTAssertEqual([1, 2].map(suffix), names)
        }
        AppLanguage.current = "en"
        // A credential's name takes no invisible character, and some Mac has no name here.
        XCTAssertEqual(["Mac\u{200D}mini", "\u{200D}", nil].map { SyncDecisionText.renameSuffix(mac: $0)(1) },
                       ["(from Macmini)", "(from Mac)", "(from Mac)"])
    }

    func testWhatADecisionSaysIsChineseInChinese() {
        AppLanguage.current = "zh-Hans"
        let choices: [SyncResolutionChoice] = [.keepThisMacs, .keepTheOthers, .keepBoth, .keepTheEdit, .acceptTheDeletion]
        XCTAssertEqual(choices.map { appLocalized(SyncDecisionText.title($0)) }, ["保留本机的", "保留对方的", "都保留", "保留修改", "接受删除"])
        XCTAssertEqual(States.decisions.rows().map { $0.detail ?? $0.title }, [
            "“iMac”所做的更改", "已移除的“MacBook Air”所做的更改", "有两份凭证都叫“NAS”", "本机和“MacBook Air”都改过",
            "“MacBook Air”已删除，本机改过", "本机已删除，“MacBook Air”改过",
        ])
        XCTAssertEqual(Set(States.decisions.rows().map { appLocalized($0.buttonTitle) }), ["选择…", "重命名…"])
        let notes = States.sheet(States.held(States.mixed)).heldItems.flatMap(\.notes)
        XCTAssertEqual(Set(notes), ["丢弃后，每台 Mac 都会删除它。", "已在“MacBook Air”上删除", "请先保留或丢弃“Mac Studio”的更改。"])
        for name in ["Discard", "Discard moves it to the Recycle Bin.", "Something changed. Review it again."] {
            XCTAssertNotEqual(appLocalized(name), name)
        }
    }

    // MARK: Secrets

    /// A sheet that is written out, in a log or a crash report, holds nothing that it does not show.
    func testAPrintedSheetHoldsNoSecretBeforeTheReveal() {
        let sheets = (States.conflictSheets() + States.collisionSheets() + States.heldSheets()).map(\.sheet)
        var revealed = 0
        for sheet in sheets {
            var printed = ""
            dump(sheet, to: &printed)
            dump(sheet.heldItems, to: &printed)
            for token in sheet.sides.keys { dump(sheet.comparison(token, macName: nil), to: &printed) }
            if sheet.revealed != nil {
                revealed += 1
                XCTAssertTrue(States.secrets.contains(where: printed.contains))
            } else {
                for secret in States.secrets { XCTAssertFalse(printed.contains(secret), secret) }
            }
        }
        XCTAssertEqual(revealed, 4)
    }
}
