import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The sheets for a decision, a credential's page and the Recycle Bin, drawn as #499's (#511).
extension SyncSettingsRenderTests {
    /// Its actions do nothing.
    private static let idle = SyncConflictViewModel(calls: .none, hasSession: { false }, authenticate: { _ in .cancelled })

    static func decisionParts() -> [(name: String, screens: [Screen], isSheet: Bool)] {
        func sheets(_ states: [(name: String, sheet: SyncDecisionSheet)]) -> [Screen] {
            states.map { Screen(name: $0.name, view: AnyView(SyncDecisionSheetContent(sheet: $0.sheet, model: idle))) }
        }
        return [
            ("conflict", sheets(SyncScreenStates.conflictSheets()), true),
            ("collision", sheets(SyncScreenStates.collisionSheets()), true),
            ("held", sheets(SyncScreenStates.heldSheets()), true),
            ("page", SyncScreenStates.pages().map { page($0.name, .credentialDetail("a"), [SyncScreenStates.listed("a", name: "Deploy Key")], [], $0.decisions) }, false),
            ("recycle-bin", [{
                let (credentials, decisions) = SyncScreenStates.recycled()
                return page("recycled", .recycleBin, [], credentials, decisions)
            }()], false),
            ("to-change", SyncScreenStates.exposureGroups().map { state in
                Screen(name: state.name, view: AnyView(
                    SyncExposureSection(presentation: SyncExposurePresentation(state.values), opened: state.opened, markRevoked: { _, _ in })
                        .frame(width: groupWidth).padding(Theme.Spacing.lg).background(Theme.windowBackground)))
            }, false),
            ("chooser", SyncScreenStates.choosers().map { Screen(name: $0.name, view: AnyView(chooser($0.content, isChoosing: $0.isChoosing))) }, true),
        ]
    }

    private static func chooser(_ content: SyncChooserSheet.Content, isChoosing: Bool = false,
                                choose: @escaping (SyncListChoice) -> Void = { _ in }, close: @escaping () -> Void = {}) -> SyncChooserSheet {
        SyncChooserSheet(content: content, isChoosing: isChoosing, choose: choose, close: close)
    }

    /// A page of the management window, which has read what is open.
    private static func page(_ name: String, _ route: CredentialWorkspaceRoute, _ credentials: [ManagedTextCredential],
                             _ recycled: [ManagedTextCredential], _ decisions: SyncDecisions) -> Screen {
        var calls = SyncDecisionCalls.none
        calls.list = { decisions }
        let model = SyncScreenStates.windowModel(decisions: calls) { (credentials, recycled) }
        model.reloadCredentials()
        model.syncDecisions.refresh()
        turn { model.syncDecisions.decisions == decisions }
        return Screen(name: name, view: AnyView(CredentialManagementView(initialRoute: route, previewMode: true)
            .environment(model).frame(width: WorkspaceVisualContract.windowWidth, height: WorkspaceVisualContract.windowHeight)))
    }

    /// Lets what was started on this thread go on, until `condition` holds.
    private static func turn(until condition: () -> Bool) {
        let end = Date().addingTimeInterval(5)
        while !condition(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
    }

    // MARK: Heights

    /// A long table or list scrolls, and a sheet stays as tall as it is while a choice is made or has failed.
    func testASheetForADecisionKeepsItsHeight() throws {
        defer { AppLanguage.apply(mode: "en") }
        for language in ["en", "zh-Hans"] {
            AppLanguage.apply(mode: language)
            let states = SyncScreenStates.conflictSheets() + SyncScreenStates.heldSheets().map { ("held: " + $0.name, $0.sheet) }
            let sheets = Dictionary(uniqueKeysWithValues: states.map { ($0.name, $0.sheet) })
            func height(_ name: String) throws -> CGFloat {
                Self.host(SyncDecisionSheetContent(sheet: try XCTUnwrap(sheets[name], name), model: Self.idle)).bounds.height
            }
            let value = try height("a value")
            for name in ["a value, revealed", "authenticating", "choice cancelled", "changed meanwhile"] {
                XCTAssertEqual(try height(name), value, "\(language) \(name)")
            }
            XCTAssertEqual(try height("20 components"), try height("long instructions"), "\(language): both scroll")
            XCTAssertEqual(try height("held: 40"), try height("held: 20 components"), "\(language): both scroll")
            XCTAssertLessThan(try height("held: one"), try height("held: of each kind"))
        }
    }

    /// The rows of the group grow up to the sixth, and scroll from the seventh on.
    func testTheRowsOfTheGroupScrollFromTheSeventhOn() {
        func height(_ count: Int) -> CGFloat {
            let rows = SyncDecisions(conflicts: (1...count).map { SyncScreenStates.conflict($0) }).rows()
            return Self.host(SyncDecisionRows(rows: rows, open: { _ in }).frame(width: Self.groupWidth)).bounds.height
        }
        let row = height(2) - height(1)
        XCTAssertEqual(height(6), height(1) + 5 * row, accuracy: 1)
        for count in [7, 40] { XCTAssertEqual(height(count), min(BackupSheetMetrics.listMaxHeight, height(1) + CGFloat(count - 1) * row), accuracy: 1) }
    }

    /// The chooser stays as tall as it is while a choice waits and when it has failed.
    func testTheChooserKeepsItsHeight() throws {
        let states = SyncScreenStates.choosers()
        func height(_ name: String) throws -> CGFloat {
            let state = try XCTUnwrap(states.first { $0.name == name }, name)
            return Self.host(Self.chooser(state.content, isChoosing: state.isChoosing)).bounds.height
        }
        for name in ["a choice waits", "a list changed"] { XCTAssertEqual(try height(name), try height("two lists"), name) }
    }

    /// The first row of a departure is as tall as the one that restored the click to a button (#299), and more than six rows
    /// scroll.
    func testCredentialsToChangeGrowUpToSixRows() {
        func height(_ count: Int) -> CGFloat {
            let values = SyncScreenStates.values(.noLibrary) {
                $0.decisions.exposures = [SyncScreenStates.exposure(1, SyncScreenStates.many(count))]
            }
            return Self.host(SyncSettingsSection(values: values, actions: .none).frame(width: Self.groupWidth)).bounds.height
        }
        let row = height(2) - height(1)
        XCTAssertGreaterThan(row, 40)
        XCTAssertEqual(height(6), height(1) + 5 * row, accuracy: 1)
        XCTAssertLessThan(height(100), height(6))
        XCTAssertEqual(height(100), height(40))
    }

    /// The person had opened the names of a Mac that was replaced, and says now that it is lost.
    func testARowOfOneCredentialOpensToNothing() {
        let lost = SyncScreenStates.exposure(1, SyncScreenStates.toChange)
        let presentation = SyncExposurePresentation([lost], isIncomplete: false, asked: [])
        let heights = [[], [SyncScreenStates.digest(1)]].map { opened in
            Self.host(SyncExposureSection(presentation: presentation, opened: opened, markRevoked: { _, _ in }).frame(width: Self.groupWidth)).bounds.height
        }
        XCTAssertEqual(heights[0], heights[1])
    }

    // MARK: Secrets

    /// Before the reveal no value, file name or note is in anything that VoiceOver reads, or in an identifier.
    func testNoSecretReachesTheAccessibilityTreeBeforeTheReveal() {
        var revealed = 0
        for state in SyncScreenStates.conflictSheets() + SyncScreenStates.collisionSheets() + SyncScreenStates.heldSheets() {
            let texts = Self.accessibilityTexts(in: Self.host(SyncDecisionSheetContent(sheet: state.sheet, model: Self.idle)))
            let found = SyncScreenStates.secrets.filter { secret in texts.contains { $0.contains(secret) } }
            if state.sheet.revealed != nil {
                revealed += 1
                XCTAssertFalse(found.isEmpty, "\(state.name): the tree was read")
            } else {
                XCTAssertEqual(found, [], state.name)
                XCTAssertFalse(texts.isEmpty)
            }
        }
        XCTAssertEqual(revealed, 4)
    }

    /// A line of the table says which field and which Mac it is about.
    func testVoiceOverHearsTheFieldAndTheMacOfEachValue() throws {
        let sheet = try XCTUnwrap(SyncScreenStates.conflictSheets().first { $0.name == "every field" }).sheet
        let values = Self.withAccessibilityElements(of: Self.host(SyncDecisionSheetContent(sheet: sheet, model: Self.idle))) { elements in
            ["Name, This Mac", "Name, MacBook Air", "Group, MacBook Air"].map { label in
                elements.first { Self.accessibility($0, "Label") as? String == label }.flatMap { element in
                    ["Value", "ValueDescription"].lazy.compactMap { Self.accessibility(element, $0) as? String }.first
                }
            }
        }
        XCTAssertEqual(values, ["Deploy Key", "Deploy Key 2", "—"])
    }

    // MARK: The buttons

    private func press(_ identifier: String, _ index: Int = 0, in view: NSView, line: UInt = #line) throws {
        try Self.withAccessibilityElements(of: view) { elements in
            // The elements come from the last to the first.
            let found = Array(elements.filter { Self.accessibility($0, "Identifier") as? String == identifier }.reversed())
            let button = try XCTUnwrap(found.indices.contains(index) ? found[index] : nil, "no \(identifier)", line: line)
            button.perform(NSSelectorFromString("accessibilityPerformPress"))
        }
    }

    private func isEnabled(_ identifier: String, in view: NSView) -> Bool? {
        Self.withAccessibilityElements(of: view) { elements in
            elements.first { Self.accessibility($0, "Identifier") as? String == identifier }
                .flatMap { $0.value(forKey: "accessibilityEnabled") as? Bool }
        }
    }

    func testEveryButtonOfASheetDoesWhatItSays() throws {
        let library = SyncConflictViewModelTests.Library()
        library.sides = [SyncScreenStates.token(1): SyncScreenStates.allowed, SyncScreenStates.token(2): SyncScreenStates.values]
        let model = SyncConflictViewModel(calls: library.asCalls, hasSession: { true }, authenticate: { _ in .authenticated(.allow) })
        func open(_ decisions: SyncDecisions) -> NSView {
            library.decisions = decisions
            model.refresh()
            Self.turn { model.decisions == decisions }
            // As the group opens it.
            model.open(decisions.rows()[0])
            Self.turn { model.sheet?.work == nil }
            return Self.host(SyncDecisionSheetView(model: model).frame(width: 600, height: 700))
        }
        let conflict = SyncDecisions(conflicts: [SyncScreenStates.conflict(1)])
        for (choice, call) in [("keepThisMacs", "keepThisMacs 1"), ("keepTheOthers", "keepTheOthers 1"), ("keepBoth", "keepBoth 1")] {
            try press("sync-choice-\(choice)", in: open(conflict))
            Self.turn { model.sheet == nil }
            XCTAssertEqual(library.calls.filter { $0 != "list" && $0 != "sides" }.last, call)
        }
        var view = open(conflict)
        try press("sync-reveal", in: view)
        Self.turn { model.sheet?.revealed != nil }
        XCTAssertNotNil(model.sheet?.revealed)
        try press("sync-reveal", in: view)
        XCTAssertNil(model.sheet?.revealed)
        try press("sync-cancel", in: view)
        XCTAssertNil(model.sheet)

        view = open(SyncDecisions(collisions: [SyncScreenStates.collision(1)]))
        try press("sync-rename", in: view)
        Self.turn { model.sheet == nil }
        XCTAssertEqual(library.count("rename NAS (from MacBook Air)"), 1)

        let held = SyncDecisions(holds: [SyncScreenStates.hold(1, name: "A"), SyncScreenStates.hold(2, name: "B")])
        view = open(held)
        try press("sync-held-details", 1, in: view)
        XCTAssertNotNil(model.sheet?.opened)
        model.close()
        for choice in ["discard", "keep"] {
            view = open(held)
            try press("sync-\(choice)", in: view)
            Self.turn { model.sheet == nil }
            XCTAssertEqual(library.count("batch \(choice) 1,2"), 1)
            XCTAssertEqual(library.writes.suffix(2), ["\(choice) 1", "\(choice) 2"])
        }
    }

    /// Nothing can be taken back while a choice is made, but nobody has to wait for what is read after it.
    func testASheetCanBeLeftExceptDuringAChoice() {
        let subjects = [SyncDecisionRow.Subject.conflict(SyncScreenStates.conflict(1)), SyncScreenStates.held([SyncScreenStates.hold(1)])]
        for (subject, choice) in zip(subjects, ["choice-keepBoth", "keep"]) {
            for (work, canCancel) in [(nil, true), (.reading, true), (.acting, false), (.rereading, true)] as [(SyncDecisionSheet.Work?, Bool)] {
                let sheet = SyncScreenStates.sheet(subject, [SyncScreenStates.values]) { $0.work = work }
                let view = Self.host(SyncDecisionSheetContent(sheet: sheet, model: Self.idle))
                XCTAssertEqual(isEnabled("sync-cancel", in: view), canCancel, "\(choice) \(String(describing: work))")
                XCTAssertEqual(isEnabled("sync-\(choice)", in: view), work == nil, "\(choice) \(String(describing: work))")
            }
        }
    }

    /// Its page shows what is open on it now.
    func testASelectedCredentialIsReadAgain() throws {
        let reads = SyncConflictViewModelTests.Library(), names = ["a", "b"]
        let model = SyncScreenStates.windowModel(decisions: reads.asCalls) { (names.map { SyncScreenStates.listed($0, name: $0) }, []) }
        model.reloadCredentials()
        let view = Self.host(CredentialManagementView(initialRoute: .library, previewMode: true).environment(model)
            .frame(width: WorkspaceVisualContract.windowWidth, height: WorkspaceVisualContract.windowHeight))
        Self.turn { reads.count("list") > 0 }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let before = reads.count("list")
        try press("credential-b", in: view)
        Self.turn { reads.count("list") > before }
        XCTAssertEqual(reads.count("list"), before + 1)
    }

    func testTheButtonsOfAForkAndOfWhatHasToBeChanged() throws {
        var chosen: [SyncListChoice] = [], closed = 0
        let fork = SyncScreenStates.fork
        let view = Self.host(Self.chooser(.init(lists: SyncScreenStates.lists(fork)), choose: { chosen.append($0) }, close: { closed += 1 }))
        for index in 0...1 { try press("sync-use-list", index, in: view) }
        try press("sync-close", in: view)
        XCTAssertEqual(chosen, SyncScreenStates.choices(fork))
        XCTAssertEqual(closed, 1)
        let waiting = Self.host(Self.chooser(.init(lists: SyncScreenStates.lists(fork)), isChoosing: true))
        XCTAssertEqual(isEnabled("sync-use-list", in: waiting), false)
        XCTAssertEqual(isEnabled("sync-close", in: waiting), true)

        var marked: [[SyncExposureEntry]] = [], opened = 0
        var actions = SyncSettingsActions.none
        actions.markRevoked = { marked.append($0 == SyncScreenStates.digest(1) ? $1 : []) }
        actions.chooseList = { opened += 1 }
        var values = SyncScreenStates.member(SyncScreenStates.status { $0.freeze = .fork }) {
            $0.decisions.exposures = [SyncScreenStates.exposure(1, SyncScreenStates.toChange)]
        }
        let group = Self.host(SyncSettingsSection(values: values, actions: actions).frame(width: Self.groupWidth))
        for index in 0...2 { try press("settings-sync-revoked", index, in: group) }
        try press("settings-sync-choose", in: group)
        XCTAssertEqual(marked, [[3], [4], [0, 1, 2]].map { $0.map { SyncScreenStates.toChange[$0] } })
        XCTAssertEqual(opened, 1)
        XCTAssertNil(isEnabled("settings-sync-add", in: group))
        for isMarking in [false, true] {
            values.isMarkingRevoked = isMarking
            let group = Self.host(SyncSettingsSection(values: values, actions: actions).frame(width: Self.groupWidth))
            XCTAssertEqual(isEnabled("settings-sync-revoked", in: group), !isMarking)
        }
    }

    func testTheButtonsOfAPageFollowWhatIsOpen() throws {
        let expected: [String: (edit: Bool, delete: Bool)] = [
            "page: nothing to decide": (true, true), "page: conflict": (false, false), "page: conflict only on this Mac": (true, false),
            "page: held changes": (false, false), "page: collision": (false, false), "page: only the next send is missing": (false, false),
            "page: name of 64 characters": (false, false),
        ]
        let pages = try XCTUnwrap(Self.decisionParts().first { $0.name == "page" }).screens
        XCTAssertEqual(Set(pages.map(\.name)), Set(expected.keys))
        for page in pages {
            let view = Self.host(page.view), buttons = try XCTUnwrap(expected[page.name])
            XCTAssertEqual(isEnabled("credential-edit-a", in: view), buttons.edit, page.name)
            XCTAssertEqual(isEnabled("credential-delete-a", in: view), buttons.delete, page.name)
            let hasButton = ["held", "collision", "conflict"].contains { isEnabled("sync-decide-\($0)", in: view) == true }
            XCTAssertEqual(hasButton, page.name != "page: nothing to decide" && page.name != "page: only the next send is missing", page.name)
        }
    }

    func testARecycledCredentialWithAnOpenDecisionCannotBeRestored() throws {
        let view = Self.host(try XCTUnwrap(Self.decisionParts().first { $0.name == "recycle-bin" }).screens[0].view)
        for (id, canRestore) in [("0", true), ("1", false), ("2", false), ("3", false), ("4", true)] {
            XCTAssertEqual(isEnabled("credential-restore-\(id)", in: view) != nil, canRestore, id)
            XCTAssertEqual(isEnabled("credential-permanent-delete-\(id)", in: view) != nil, canRestore, id)
        }
        let texts = Self.accessibilityTexts(in: view)
        XCTAssertTrue(texts.contains("Deleted on “MacBook Air”"))
        // Its 30 days began when this Mac learnt of the deletion, not when the other Mac deleted it.
        XCTAssertEqual(["10 days remaining", "26 days remaining"].filter(texts.contains), ["10 days remaining", "26 days remaining"])
        XCTAssertEqual(texts.filter { $0 == "Choose…" }.isEmpty, false)
    }
}
