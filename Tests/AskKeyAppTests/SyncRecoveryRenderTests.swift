import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyVault

/// Draws every state of the recovery key and of the ways out of a library off screen (#513): in the sync group, in the sheets
/// that remove a Mac, make a key and restore, and on the first-run page. As `SyncSettingsRenderTests`, into the same folder.
@MainActor
final class SyncRecoveryRenderTests: AppLanguageExperienceTestSupport {
    private typealias States = SyncRecoveryScreenStates
    private typealias Base = SyncScreenStates
    private typealias Renders = SyncSettingsRenderTests
    private typealias Screen = SyncSettingsRenderTests.Screen

    func testEveryStateIsDrawnInBothLanguagesAndAppearances() throws {
        let vault = welcomeModel()
        try Renders.draw(parts() + [firstRunPages(vault)]) { language in
            AppLanguage.apply(mode: language)
            // The first-run page has a language of its own.
            vault.languageMode = language
        }
    }

    /// Nothing moves while the person reads what a choice does, authenticates, waits or is told why it failed.
    func testASheetKeepsItsHeightWhileAStepWaits() {
        let remove = Dictionary(uniqueKeysWithValues: States.removeScreens().map { ($0.name, $0.values) })
        let key = Dictionary(uniqueKeysWithValues: States.keyScreens().map { ($0.name, $0.stage) })
        let restore = Dictionary(uniqueKeysWithValues: States.restoreScreens().map { ($0.name, $0.values) })
        func check(_ names: [String], _ language: String, _ view: (String) -> some View) {
            let heights = names.map { Renders.host(view($0)).bounds.height }
            XCTAssertEqual(Set(heights).count, 1, "\(language) \(Array(zip(names, heights)))")
        }
        defer { AppLanguage.apply(mode: "en") }
        for language in ["en", "zh-Hans"] {
            AppLanguage.apply(mode: language)
            for names in [["confirm, keep the key", "confirm, clear the key", "confirm, replace the key", "authenticating",
                           "authentication cancelled", "failed"],
                          ["one Mac stays, keep the key", "one Mac stays, clear the key"]] {
                check(names, language) { SyncRemoveSheet(values: remove[$0]!, actions: .none) }
            }
            check(["new key", "new key, another group typed", "new key, last group typed", "new key, not saved"], language) {
                SyncRecoveryKeySheet(stage: key[$0]!, actions: .none)
            }
            for names in [["key", "key, opens nothing", "key, replaced", "key, failed", "reading"],
                          ["preview", "preview, authenticating", "preview, authentication cancelled", "preview, failed"]] {
                check(names, language) { SyncRestoreSheet(values: restore[$0]!, actions: .none) }
            }
        }
    }

    /// Each view that is drawn on its own subscribes to the language, so a switch reaches all of it (#266).
    func testALanguageSwitchReachesTheGroupAndEachSheet() throws {
        defer { AppLanguage.apply(mode: "en") }
        // A spinner turns on between two drawings, so no state with one is here.
        let names: Set<String> = [
            "Start Over, 3 undecided", "Leave failed", "delete the library", "remove the key failed", "a Mac left", "after a restore",
            "no key, offered", "removed by a Mac", "lost or not", "confirm, its key", "one Mac stays, clear the key",
            "it added six Macs", "failed", "new key", "failed for good", "key, typo", "library", "preview, changed",
            "founding stopped", "restored, offer",
        ]
        var compared = Set<String>()
        for part in parts() {
            for screen in part.screens where names.contains(screen.name) {
                func open() -> NSView {
                    Renders.host(screen.view.frame(width: 760, height: 1_400, alignment: .top))
                }
                AppLanguage.apply(mode: "zh-Hans")
                func drawn(_ view: NSView) throws -> Data { try Renders.png(RemoteApprovalRenderTests.render(view)) }
                let switched = open(), chinese = try drawn(switched)
                AppLanguage.apply(mode: "en")
                XCTAssertNotEqual(chinese, try drawn(switched), "\(part.name) \(screen.name) kept the language")
                // A caret can differ between two drawings, but a text that kept its language does each time.
                XCTAssertTrue(try (0..<5).contains { _ in try drawn(switched) == drawn(open()) },
                              "a part of \(part.name) \(screen.name) kept the language")
                compared.insert(screen.name)
            }
        }
        XCTAssertEqual(compared, names)
    }

    // MARK: The key is a secret

    /// VoiceOver reads the key where it is shown and where it was typed, and no other element has any part of it.
    func testOnlyTheElementsThatShowTheKeyHaveIt() {
        let key = States.key.groupedText
        let parts = [key.replacingOccurrences(of: "-", with: "")] + key.split(separator: "-").map(String.init)
        /// The identifiers of the elements that have a part of the key in what VoiceOver can read.
        func holders(_ view: some View) -> Set<String> {
            Renders.withAccessibilityElements(of: Renders.host(view)) { elements in
                XCTAssertGreaterThan(elements.count, 2)
                return Set(elements.filter { element in
                    let texts = ["Label", "Value", "ValueDescription", "Title", "Help", "PlaceholderValue", "Identifier"]
                        .compactMap { Renders.accessibility(element, $0) }.map { "\($0)" }
                    return texts.contains { text in parts.contains { text.contains($0) } }
                }.map { (Renders.accessibility($0, "Identifier") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "none" })
            }
        }
        let shown = "backup-recovery-key", lastGroup = "backup-confirm-last-group", field = "backup-import-recovery-key"
        for state in States.keyScreens() {
            let isKey = state.name.hasPrefix("new key")
            XCTAssertEqual(holders(SyncRecoveryKeySheet(stage: state.stage, actions: .none, lastGroup: state.entry)),
                           Set((isKey ? [shown] : []) + (state.entry.isEmpty ? [] : [lastGroup])), "key: \(state.name)")
        }
        for state in States.removeScreens() {
            XCTAssertEqual(holders(SyncRemoveSheet(values: state.values, actions: .none)),
                           state.name == "new key" ? [shown] : [], "remove: \(state.name)")
        }
        for state in States.restoreScreens() {
            let isField = state.name.hasPrefix("key") && !state.key.isEmpty
            XCTAssertEqual(holders(SyncRestoreSheet(values: state.values, actions: .none, key: state.key)),
                           state.name == "restored, new key" ? [shown] : isField ? [field] : [], "restore: \(state.name)")
        }
        for state in States.group() {
            XCTAssertEqual(holders(SyncSettingsSection(values: state.values, actions: .none)), [], "group: \(state.name)")
        }
    }

    /// The typed key stays only until it has opened something, also when the sheet comes back to its first screen.
    func testTheTypedKeyLeavesItsFieldOnceItHasOpenedTheLibrary() {
        final class Model: ObservableObject {
            @Published var stage = SyncRestoreValues.Stage.key(nil)
        }
        struct Host: View {
            @ObservedObject var model: Model

            var body: some View {
                SyncRestoreSheet(values: SyncRestoreValues(stage: model.stage), actions: .none, key: States.key.groupedText)
                    .frame(width: 560, height: 620)
            }
        }
        func hasKey(after stages: [SyncRestoreValues.Stage]) -> Bool {
            let model = Model()
            let view = Renders.host(Host(model: model))
            for stage in stages {
                model.stage = stage
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                view.layoutSubtreeIfNeeded()
            }
            return Renders.accessibilityTexts(in: view).contains { $0.contains(States.key.groupedText) }
        }
        XCTAssertTrue(hasKey(after: []))
        XCTAssertTrue(hasKey(after: [.reading, .key(.typo)]), "the person corrects it")
        XCTAssertFalse(hasKey(after: [.reading, .library(.init(macs: [], lastActive: SyncScreenStates.synced)), .key(nil)]))
    }

    /// What is typed of a new key goes with its screen, also when the sheet comes back to one.
    func testTheLastGroupLeavesItsFieldWithTheKey() {
        final class Model: ObservableObject {
            @Published var stage = States.newKey()
            /// What stands in the field from the start. Nothing is typed again.
            @Published var entry = States.lastGroup
        }
        struct Host: View {
            @ObservedObject var model: Model

            var body: some View {
                SyncRecoveryKeySheet(stage: model.stage, actions: .none, lastGroup: model.entry).frame(width: 560, height: 620)
            }
        }
        func hasGroup(after stages: [SyncRecoveryKeyStage]) -> Bool {
            let model = Model(), view = Renders.host(Host(model: model))
            for stage in stages {
                (model.stage, model.entry) = (stage, "")
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                view.layoutSubtreeIfNeeded()
            }
            return Renders.accessibilityTexts(in: view).contains(States.lastGroup)
        }
        XCTAssertTrue(hasGroup(after: []))
        XCTAssertTrue(hasGroup(after: [States.newKey(isConfirmed: true), States.newKey(isConfirmed: true, .other)]), "it is the same screen")
        XCTAssertFalse(hasGroup(after: [.working, States.newKey()]))
    }

    /// Where one row alone stands beside the one with the button, it is as tall as the row that restored the click (#299), and
    /// an open question below them changes nothing about that.
    func testOneRowAloneBesideAButtonIsTall() throws {
        func height(_ name: String) throws -> CGFloat {
            let values = try XCTUnwrap(States.group().first { $0.name == name }).values
            return Renders.host(SyncSettingsSection(values: values, actions: .none).frame(width: Renders.groupWidth)).bounds.height
        }
        let intro = try height("no library")
        XCTAssertEqual(try height("unreadable"), intro, accuracy: 1)
        XCTAssertGreaterThan(try height("unreadable, Leave"), intro + 40)
    }

    /// Without such a button the status is as tall as ever, however few rows there are (#499).
    func testTheStatusIsNoTallerAboveTheMembers() {
        for library in [nil, SyncLibraryValues(flows: States.flows)] {
            let heights = (1...4).map { count in
                let values = Base.waiting(.temporarilyUnavailable) {
                    $0.library = library
                    $0.admissions = Base.admissions(Array([Base.studio, Base.air, Base.mini, "iMac"].prefix(count)))
                }
                return Renders.host(SyncSettingsSection(values: values, actions: .none).frame(width: Renders.groupWidth)).bounds.height
            }
            let steps = zip(heights, heights.dropFirst()).map { $1 - $0 }
            for step in steps { XCTAssertEqual(step, steps[0], accuracy: 0.5, "\(heights)") }
        }
    }

    // MARK: What the buttons do

    /// Each button of the group reaches its own action, with the Mac it is about.
    func testTheButtonsOfTheGroupReachTheirActions() {
        var performed: [SyncGroupAction] = []
        var actions = SyncSettingsActions.none
        actions.perform = { performed.append($0) }
        for (name, values) in States.group() {
            let buttons = SyncSettingsPresentation(values).rows.flatMap(\.libraryButtons)
            let view = Renders.host(SyncSettingsSection(values: values, actions: actions))
            performed = []
            Renders.withAccessibilityElements(of: view) { elements in
                let shown = elements.filter { element in
                    let identifier = Renders.accessibility(element, "Identifier") as? String
                    return buttons.contains { "settings-sync-\($0.identifier)" == identifier }
                }
                for element in shown { element.perform(NSSelectorFromString("accessibilityPerformPress")) }
            }
            XCTAssertEqual(performed.map { "\($0)" }.sorted(), buttons.filter(\.isEnabled).map { "\($0.action)" }.sorted(), name)
        }
    }

    /// **Remove…** is about the Mac in whose row it stands.
    func testRemoveIsAboutTheMacOfItsRow() throws {
        var performed: [SyncGroupAction] = []
        var actions = SyncSettingsActions.none
        actions.perform = { performed.append($0) }
        let values = States.member(), view = Renders.host(SyncSettingsSection(values: values, actions: actions))
        func text(_ element: NSObject) -> [String] {
            ["Label", "Value"].compactMap { Renders.accessibility(element, $0) as? String }
        }
        func below(_ element: NSObject) -> [NSObject] {
            [element] + ((Renders.accessibility(element, "Children") as? [NSObject]) ?? []).flatMap(below)
        }
        try Renders.withAccessibilityElements(of: view) { elements in
            let rows = elements.filter { Renders.accessibility($0, "Identifier") as? String == "settings-sync-member" }.map(below)
            XCTAssertEqual(rows.count, 3)
            for entry in values.admissions {
                let row = try XCTUnwrap(rows.first { $0.flatMap(text).contains(entry.name) }, entry.name)
                let button = row.first { Renders.accessibility($0, "Identifier") as? String == "settings-sync-remove" }
                performed = []
                button?.perform(NSSelectorFromString("accessibilityPerformPress"))
                XCTAssertEqual(performed, entry.admission == values.ownAdmission ? [] : [.remove(entry.admission)], entry.name)
            }
        }
    }

    /// Every button of every sheet, in the order in which it stands there. One that is off does nothing.
    func testTheButtonsOfTheSheetsReachTheirActions() throws {
        typealias Case = (name: String, identifiers: [String], actions: [String])
        var performed: [String] = []
        func press(_ identifiers: [String], in view: some View) throws -> [String] {
            performed = []
            try Renders.withAccessibilityElements(of: Renders.host(view)) { elements in
                for identifier in identifiers {
                    let button = try XCTUnwrap(elements.first { Renders.accessibility($0, "Identifier") as? String == identifier },
                                               identifier)
                    button.perform(NSSelectorFromString("accessibilityPerformPress"))
                }
            }
            return performed
        }
        let copy = "backup-copy-recovery-key"
        let keyCases: [Case] = [
            ("offer", ["sync-later", "sync-create-key"], ["later", "create"]), ("at work", ["sync-close"], ["close"]),
            ("failed", ["sync-close", "sync-try-again"], ["close", "try again"]), ("new key", ["sync-done", copy], ["copy"]),
            ("key overtaken", ["sync-close"], ["close"]),
            ("new key, last group typed", ["sync-close", "sync-done", copy], ["close", "done", "copy"]),
        ]
        for (name, identifiers, actions) in keyCases {
            let stage = try XCTUnwrap(States.keyScreens().first { $0.name == name }).stage
            let key = SyncRecoveryKeySheet(stage: stage, actions: .recording { performed.append($0) })
            XCTAssertEqual(try press(identifiers, in: key), actions, name)
            let remove = SyncRemoveSheet(values: States.remove(.recoveryKey(stage)), actions: .recording { performed.append($0) })
            XCTAssertEqual(try press(identifiers, in: remove), actions, "remove: \(name)")
            let restore = SyncRestoreSheet(values: States.restore(.recoveryKey(stage)), actions: .recording { performed.append($0) })
            XCTAssertEqual(try press(identifiers, in: restore), actions, "restore: \(name)")
        }
        let removeCases: [Case] = [
            ("lost or not", ["sync-cancel", "sync-lost", "sync-not-lost"], ["cancel", "answer true", "answer false"]),
            ("lost or not, can't begin", ["sync-cancel", "sync-lost", "sync-not-lost"], ["cancel"]),
            ("confirm", ["sync-back", "sync-cancel", "sync-remove"], ["back", "cancel", "remove"]),
            ("authenticating", ["sync-back", "sync-cancel", "sync-remove"], ["cancel"]),
            ("removing", ["sync-close"], ["close"]), ("removing, new key", ["sync-cancel"], ["cancel"]),
        ]
        for (name, identifiers, actions) in removeCases {
            let values = try XCTUnwrap(States.removeScreens().first { $0.name == name }).values
            let sheet = SyncRemoveSheet(values: values, actions: .recording { performed.append($0) })
            XCTAssertEqual(try press(identifiers, in: sheet), actions, "remove: \(name)")
        }
        let preview = ["sync-export-backup", "sync-cancel", "sync-restore"]
        let restoreCases: [Case] = [
            ("key", ["sync-cancel", "sync-continue"], ["cancel"]),
            ("key, typed", ["sync-cancel", "sync-continue"], ["cancel", "open " + States.key.groupedText]),
            ("reading", ["sync-cancel"], ["cancel"]), ("library", ["sync-cancel", "sync-continue"], ["cancel", "review"]),
            ("preview", preview, ["export", "cancel", "restore"]), ("preview, adds nothing", preview, ["export", "cancel"]),
            ("preview, authenticating", preview, ["cancel"]), ("replacing", ["sync-close"], ["close"]),
            ("founding stopped", ["sync-close"], ["close"]),
        ]
        for (name, identifiers, actions) in restoreCases {
            let state = try XCTUnwrap(States.restoreScreens().first { $0.name == name })
            let sheet = SyncRestoreSheet(values: state.values, actions: .recording { performed.append($0) }, key: state.key)
            XCTAssertEqual(try press(identifiers, in: sheet), actions, "restore: \(name)")
        }
        let chooser = Self.chooser(Self.choosers()[0].content) { performed.append($0) }
        XCTAssertEqual(try press(["sync-use-list", "sync-cancel"], in: chooser), ["choose", "cancel"])
    }

    /// What the first screen of a Remove says and offers is not only in its values.
    func testARemoveDrawsWhyItCantBeginAndOnlyTheChoicesThatItHas() throws {
        func texts(_ name: String) throws -> [String] {
            let values = try XCTUnwrap(States.removeScreens().first { $0.name == name }).values
            return Renders.accessibilityTexts(in: Renders.host(SyncRemoveSheet(values: values, actions: .none)))
        }
        let reason = SyncFailure.stopped(.needsNewerVersion).notice.text
        XCTAssertTrue(try texts("lost or not, can't begin").contains(reason))
        XCTAssertFalse(try texts("lost or not").contains(reason))
        XCTAssertTrue(try texts("confirm, keep the key").contains("Replace…"))
        XCTAssertFalse(try texts("confirm, no replacement").contains("Replace…"))
    }

    func testEachChoiceForTheKeyReachesItsAction() throws {
        var performed: [String] = []
        let values = try XCTUnwrap(States.removeScreens().first { $0.name == "confirm, keep the key" }).values
        let sheet = SyncRemoveSheet(values: values, actions: .recording { performed.append($0) })
        try Renders.withAccessibilityElements(of: Renders.host(sheet)) { elements in
            for title in ["Clear", "Replace…", "Keep"] {
                let button = try XCTUnwrap(elements.first { element in
                    ["Label", "Title"].contains { Renders.accessibility(element, $0) as? String == title }
                        && Renders.accessibility(element, "Role") as? String == NSAccessibility.Role.button.rawValue
                }, title)
                button.perform(NSSelectorFromString("accessibilityPerformPress"))
            }
        }
        XCTAssertEqual(performed, ["choose clear", "choose replace", "choose keep"])
    }

    func testOnlyAPreviewThatHasChangedSaysSo() throws {
        for state in States.restoreScreens() {
            let texts = Renders.accessibilityTexts(in: Renders.host(SyncRestoreSheet(values: state.values, actions: .none, key: state.key)))
            XCTAssertEqual(texts.contains("Something changed. Review it again."), state.name == "preview, changed", state.name)
        }
    }

    /// Return in a field does what the button does that it stands above, and nothing while that is off.
    func testReturnSubmitsAFieldOnlyWhenItsButtonIsOn() throws {
        var performed: [String] = []
        func submitted(_ view: some View) throws -> [String] {
            performed = []
            let hosted = Renders.host(view)
            let window = NSWindow(contentRect: hosted.frame, styleMask: .borderless, backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            window.contentView = hosted
            hosted.layoutSubtreeIfNeeded()
            let field = try XCTUnwrap(Self.fields(in: hosted).first)
            XCTAssertTrue(window.makeFirstResponder(field))
            try XCTUnwrap(field.currentEditor()).doCommand(by: #selector(NSResponder.insertNewline(_:)))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            return performed
        }
        for (isConfirmed, entry, actions) in [(true, States.lastGroup, ["done"]), (false, "10P3", []), (false, "", [])] {
            let sheet = SyncRecoveryKeySheet(stage: States.newKey(isConfirmed: isConfirmed), actions: .recording { performed.append($0) },
                                             lastGroup: entry)
            XCTAssertEqual(try submitted(sheet), actions, "last group: \(entry)")
        }
        let key = States.key.groupedText
        for (entry, actions) in [(key, ["open \(key)"]), ("  ", []), ("", [])] {
            let sheet = SyncRestoreSheet(values: States.restore(.key(nil)), actions: .recording { performed.append($0) }, key: entry)
            XCTAssertEqual(try submitted(sheet), actions, "key: \(entry)")
        }
    }

    private static func fields(in view: NSView) -> [NSTextField] {
        view.subviews.flatMap { [$0 as? NSTextField].compactMap { $0 } + fields(in: $0) }.filter(\.isEditable)
    }

    // MARK: The first-run page

    /// Both links are there only for a Mac on which they work, and none by default.
    func testTheFirstRunPageOffersOnlyWhatItIsGiven() {
        let vault = welcomeModel()
        func links(_ view: FirstRunOnboardingView) -> [String] {
            let page = view.environment(vault).frame(width: 776, height: 620)
            return Renders.withAccessibilityElements(of: Renders.host(page)) { elements in
                let identifiers = elements.compactMap { Renders.accessibility($0, "Identifier") as? String }
                return ["welcome-restore-backup", "welcome-join-library", "welcome-restore-icloud"].filter(identifiers.contains)
            }
        }
        XCTAssertEqual(links(firstRunPage(joins: false, restores: false)), ["welcome-restore-backup"])
        XCTAssertEqual(links(FirstRunOnboardingView(onCreateCredential: {}, onImportCredential: {})), ["welcome-restore-backup"])
        XCTAssertEqual(links(firstRunPage(joins: true, restores: false)), ["welcome-restore-backup", "welcome-join-library"])
        XCTAssertEqual(links(firstRunPage(joins: false, restores: true)), ["welcome-restore-backup", "welcome-restore-icloud"])
        XCTAssertEqual(links(firstRunPage(joins: true, restores: true)),
                       ["welcome-restore-backup", "welcome-join-library", "welcome-restore-icloud"])
    }

    private func welcomeModel() -> VaultViewModel {
        makeViewModel(preferences: AppPreferences(defaults: defaults), login: LoginItemProbe())
    }

    private func firstRunPage(joins: Bool, restores: Bool) -> FirstRunOnboardingView {
        FirstRunOnboardingView(onCreateCredential: {}, onImportCredential: {}, onJoinLibrary: joins ? {} : nil,
                               onRestoreFromICloud: restores ? {} : nil, initialLaunchAtLoginEnabled: true)
    }

    private func firstRunPages(_ vault: VaultViewModel) -> Renders.Part {
        ("first-run", [("as before", false, false), ("join", true, false), ("restore", false, true), ("both", true, true)]
            .map { name, joins, restores in
                Screen(name: name, view: AnyView(firstRunPage(joins: joins, restores: restores).environment(vault)
                    .frame(width: 776, height: 620)))
            }, false)
    }

    // MARK: Parts

    /// A fork in the sheet of a restore. This Mac is on none of its lists.
    private static func choosers() -> [(name: String, content: SyncChooserSheet.Content)] {
        let lists = Base.lists(.init(branches: Base.fork.branches, ownAdmission: Base.digest(9)))
        let failure = SyncFailure.refused(.device(.iCloudUnavailable)).notice
        return [("two lists", nil), ("no connection", failure), ("a list changed", SyncConflictViewModel.changed)]
            .map { ($0, .init(lists: lists, feedback: $1)) }
    }

    private static func chooser(_ content: SyncChooserSheet.Content,
                                _ record: @escaping (String) -> Void = { _ in }) -> SyncChooserSheet {
        SyncChooserSheet(content: content, isChoosing: false, isInRestore: true, choose: { _ in record("choose") },
                         close: { record("cancel") })
    }

    private func parts() -> [Renders.Part] {
        [
            ("ways-out", States.group().map { state in
                Screen(name: state.name, view: AnyView(SyncSettingsSection(values: state.values, actions: .none)
                    .frame(width: Renders.groupWidth).padding(Theme.Spacing.lg).background(Theme.windowBackground)))
            }, false),
            ("remove", States.removeScreens().map { state in
                Screen(name: state.name, view: AnyView(SyncRemoveSheet(values: state.values, actions: .none)))
            }, true),
            ("recovery-key", States.keyScreens().map { state in
                Screen(name: state.name,
                       view: AnyView(SyncRecoveryKeySheet(stage: state.stage, actions: .none, lastGroup: state.entry)))
            }, true),
            ("restore", States.restoreScreens().map { state in
                Screen(name: state.name, view: AnyView(SyncRestoreSheet(values: state.values, actions: .none, key: state.key)))
            }, true),
            ("restore-chooser", Self.choosers().map { name, content in
                Screen(name: name, view: AnyView(Self.chooser(content)))
            }, true),
        ]
    }
}

extension SyncRecoveryKeyActions {
    static var none: Self { recording { _ in } }

    static func recording(_ record: @escaping (String) -> Void) -> Self {
        Self(create: { record("create") }, later: { record("later") }, tryAgain: { record("try again") }, copy: { record("copy") },
             type: { _ in record("type") }, done: { record("done") }, close: { record("close") })
    }
}

extension SyncRemoveActions {
    static var none: Self { recording { _ in } }

    static func recording(_ record: @escaping (String) -> Void) -> Self {
        Self(answer: { record("answer \($0)") }, back: { record("back") }, choose: { record("choose \($0)") },
             remove: { record("remove") }, cancel: { record("cancel") }, close: { record("close") }, recoveryKey: .recording(record))
    }
}

extension SyncRestoreActions {
    static var none: Self { recording { _ in } }

    static func recording(_ record: @escaping (String) -> Void) -> Self {
        Self(type: { _ in record("type") }, open: { record("open \($0)") }, review: { record("review") }, exportBackup: { record("export") },
             restore: { record("restore") }, cancel: { record("cancel") }, close: { record("close") }, recoveryKey: .recording(record))
    }
}
