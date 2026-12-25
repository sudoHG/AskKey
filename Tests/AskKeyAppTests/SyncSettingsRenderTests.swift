import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// Draws every state of the sync group and of its two sheets off screen, in English and Simplified Chinese, light and dark,
/// at twice the point size (#499). The group is as wide as the content of Settings, a sheet has its own size, and no window
/// opens. Set `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs, in its `sync` folder: one per state, and one per part,
/// language and appearance with all of its states and their names.
@MainActor
final class SyncSettingsRenderTests: AskKeyAppTestCase {
    struct Screen {
        let name: String
        let view: AnyView
    }
    typealias Part = (name: String, screens: [Screen], isSheet: Bool)

    static let groupWidth = WorkspaceVisualContract.windowWidth - WorkspaceVisualContract.sidebarWidth
        - 2 * Theme.Spacing.xxl

    override func setUp() {
        super.setUp()
        AppLanguage.apply(mode: "en")
    }

    func testEveryStateIsDrawnInBothLanguagesAndAppearances() throws { try Self.draw(Self.parts()) }

    /// For the parts of `SyncRecoveryRenderTests` too. Some states hold a sentence, so `parts` is made for each language.
    static func draw(_ parts: @autoclosure () -> [Part],
                     setLanguage: @MainActor (String) -> Void = { AppLanguage.apply(mode: $0) }) throws {
        let previous = AppLanguage.current
        defer { AppLanguage.apply(mode: previous) }
        let directory = try outputDirectory()
        for (language, tag) in [("en", "en"), ("zh-Hans", "zh")] {
            setLanguage(language)
            for (part, screens, isSheet) in parts() {
                var light = try draw(screens, .aqua, isSheet: isSheet), dark = try draw(screens, .darkAqua, isSheet: isSheet)
                // A busy CI machine has laid out one drawing of a screen a few points lower. A real difference is there again.
                for index in screens.indices where light[index].size != dark[index].size {
                    light[index] = try draw([screens[index]], .aqua, isSheet: isSheet)[0]
                    dark[index] = try draw([screens[index]], .darkAqua, isSheet: isSheet)[0]
                }
                try keep(part, screens.map(\.name), light: light, dark: dark, tag, in: directory)
            }
        }
    }

    /// The scanner of the Join sheet, and the field without a camera and after its failure (#512). The camera is the tests' own
    /// and shows a drawn picture.
    func testTheScannerIsDrawnInBothLanguagesAndAppearances() async throws {
        let previous = AppLanguage.current
        defer { AppLanguage.apply(mode: previous) }
        let directory = try Self.outputDirectory()
        for (language, tag) in [("en", "en"), ("zh-Hans", "zh")] {
            AppLanguage.apply(mode: language)
            let light = try await drawScanner(.aqua), dark = try await drawScanner(.darkAqua)
            let heights = light.map(\.image.size.height)
            XCTAssertEqual(Set(heights[0...2]).count, 1, "\(tag): the scanner keeps its height")
            XCTAssertEqual(Set(heights[3...4]).count, 1, "\(tag): the field keeps its height")
            try Self.keep("scan", light.map(\.name), light: light.map(\.image), dark: dark.map(\.image), tag, in: directory)
        }
    }

    private func drawScanner(_ appearance: NSAppearance.Name) async throws -> [(name: String, image: NSBitmapImageRep)] {
        var drawn: [(name: String, image: NSBitmapImageRep)] = []
        func draw(_ name: String, _ sheet: QRScanTestSheet) throws {
            sheet.settle()
            XCTAssertEqual(sheet.view.bounds.width, BackupSheetMetrics.width, name)
            XCTAssertLessThanOrEqual(sheet.view.bounds.height, WorkspaceVisualContract.windowHeight, name)
            drawn.append((name, try RemoteApprovalRenderTests.render(sheet.view)))
        }
        for (name, picture, code) in [("scanner, no frame yet", nil, nil), ("scanner", QRScanFrames.link, nil),
                                      ("scanner, not a sync link", QRScanFrames.webAddress, QRScanFrames.webAddress)] {
            let image = try picture.map(Self.pictureOfAnotherMac)
            let sheet = QRScanTestSheet(camera: QRScanTestCamera(picture: image), appearance: appearance)
            sheet.press("sync-scan")
            if let code { await sheet.camera.deliver(try QRScanFrames.frame(code)) }
            XCTAssertEqual(sheet.buttons, ["sync-back", "sync-cancel"], name)
            try draw(name, sheet)
        }
        try draw("no camera", QRScanTestSheet(camera: QRScanTestCamera(isPresent: false), appearance: appearance))
        let failed = QRScanTestSheet(camera: QRScanTestCamera(opens: false), appearance: appearance)
        failed.press("sync-scan")
        try draw("the camera failed", failed)
        return drawn
    }

    /// What a camera sees of the other Mac: a window with `text` as its QR code, a little turned, in a dim room.
    private static func pictureOfAnotherMac(_ text: String) throws -> NSImage {
        let code = try XCTUnwrap(DevicesSettingsModel.makeQRImage(text))
        return NSImage(size: CGSize(width: 1920, height: 1080), flipped: false) { area in
            NSGradient(starting: NSColor(red: 0.42, green: 0.38, blue: 0.34, alpha: 1),
                       ending: NSColor(red: 0.20, green: 0.19, blue: 0.20, alpha: 1))?.draw(in: area, angle: -70)
            let turn = NSAffineTransform()
            turn.translateX(by: area.midX + 40, yBy: area.midY - 20)
            turn.rotate(byDegrees: 4)
            turn.concat()
            func box(_ width: CGFloat, _ height: CGFloat, _ radius: CGFloat, _ color: NSColor) {
                color.setFill()
                let box = CGRect(x: -width / 2, y: -height / 2, width: width, height: height)
                NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius).fill()
            }
            box(1400, 900, 36, NSColor(white: 0.05, alpha: 1))
            box(1340, 840, 12, NSColor(red: 0.45, green: 0.56, blue: 0.68, alpha: 1))
            box(640, 720, 18, NSColor(white: 0.96, alpha: 1))
            NSGraphicsContext.current?.imageInterpolation = .none
            code.draw(in: CGRect(x: -260, y: -260, width: 520, height: 520))
            return true
        }
    }

    /// Both appearances of a part's screens in one language, which have to differ, as files.
    private static func keep(_ part: String, _ names: [String], light: [NSBitmapImageRep], dark: [NSBitmapImageRep], _ tag: String,
                      in directory: URL?) throws {
        for (index, name) in names.enumerated() {
            XCTAssertEqual(light[index].size, dark[index].size, "\(part) \(name)")
            XCTAssertNotEqual(try png(light[index]), try png(dark[index]), "\(part) \(name) has one appearance")
        }
        guard let directory else { return }
        for (images, appearance) in [(light, "light"), (dark, "dark")] {
            for (index, name) in names.enumerated() {
                let file = String(format: "%@-%02d-%@-%@-%@", part, index + 1, fileName(name), tag, appearance)
                try png(images[index]).write(to: directory.appendingPathComponent(file + ".png"), options: .atomic)
            }
            let sheet = try overview(zip(names, images).map { ($0, $1) }, isDark: appearance == "dark")
            try png(sheet).write(to: directory.appendingPathComponent("overview-\(part)-\(tag)-\(appearance).png"), options: .atomic)
        }
    }

    /// Devices as Settings will show it, a paired iPhone above the group: for a Mac in no library and for a member.
    func testTheGroupStandsBelowThePairedDevices() async throws {
        let previous = AppLanguage.current
        defer { AppLanguage.apply(mode: previous) }
        let directory = try Self.outputDirectory()
        let harness = try DeviceCoordinatorHarness()
        defer { try? harness.close() }
        await harness.coordinator.launch()
        try await harness.pairPhone()
        let devices = DevicesSettingsSection(model: DevicesSettingsModel(coordinator: harness.coordinator))
        let width = WorkspaceVisualContract.windowWidth - WorkspaceVisualContract.sidebarWidth
        for (name, state) in [("no-library", "no library"), ("member", "member, synced")] {
            let values = try XCTUnwrap(SyncScreenStates.group().first { $0.name == state }).values
            for (language, tag) in [("en", "en"), ("zh-Hans", "zh")] {
                AppLanguage.apply(mode: language)
                // The spacing and the insets are those of the Settings page.
                let page = Self.host(VStack(alignment: .leading, spacing: Theme.Spacing.xl) {
                    devices
                    SyncSettingsSection(values: values, actions: .none)
                }.padding(Theme.Spacing.xxl).frame(width: width).background(Theme.windowBackground))
                let alone = Self.host(devices.padding(Theme.Spacing.xxl).frame(width: width))
                XCTAssertGreaterThan(page.bounds.height, alone.bounds.height + 100, "\(name) \(tag)")
                let image = try Self.png(RemoteApprovalRenderTests.render(page))
                try directory.map { try image.write(to: $0.appendingPathComponent("page-\(name)-\(tag)-light.png"), options: .atomic) }
            }
        }
    }

    /// A sheet keeps its height while the person types, is told that a code was wrong, authenticates or waits, and from one
    /// short step to the next.
    func testASheetKeepsItsHeightWhileAStepWaits() throws {
        defer { AppLanguage.apply(mode: "en") }
        for language in ["en", "zh-Hans"] {
            AppLanguage.apply(mode: language)
            try checkStepHeights(language)
        }
    }

    private func checkStepHeights(_ language: String) throws {
        let add = Dictionary(uniqueKeysWithValues: SyncScreenStates.addScreens().map { ($0.name, $0.values) })
        let join = Dictionary(uniqueKeysWithValues: SyncScreenStates.joinScreens().map { ($0.name, $0.values) })
        func height(add name: String) throws -> CGFloat {
            Self.host(SyncAddSheet(values: try XCTUnwrap(add[name], name), actions: .none)).bounds.height
        }
        func height(join name: String) throws -> CGFloat {
            Self.host(SyncJoinSheet(values: try XCTUnwrap(join[name], name), actions: .none, camera: QRScanTestCamera())).bounds.height
        }
        for steps in [["preparing", "link", "link expired"],
                      ["waiting", "code 1, empty", "code 1, wrong", "code 2", "uploading", "adding", "adding, waiting for iCloud"],
                      ["consent", "consent, failed"],
                      ["consent, founder", "consent, authenticating", "consent, cancelled"]] {
            XCTAssertEqual(Set(try steps.map(height(add:))).count, 1, "\(language) \(steps)")
        }
        for steps in [["link, empty", "link, not a sync link", "link, expired", "waiting for code 1", "authenticating",
                       "authentication cancelled", "waiting for the Add", "getting the library", "library, waiting for iCloud",
                       "library gone", "changes missing", "merging"],
                      ["both codes", "code 2, wrong", "both codes, authenticating"],
                      ["plan", "plan, without Allow", "plan, authentication cancelled", "plan, waiting for iCloud"]] {
            XCTAssertEqual(Set(try steps.map(height(join:))).count, 1, "\(language) \(steps)")
        }
    }

    /// Each view that is drawn on its own subscribes to the language, so a switch reaches all of it (#266).
    func testALanguageSwitchReachesTheGroupAndEverySheet() throws {
        defer { AppLanguage.apply(mode: "en") }
        // The countdown of a link runs on between two drawings.
        let names: Set<String> = ["no library", "every notice at once", "joining, plan ready", "Allow setting unreadable",
                                  "link expired", "code 1, wrong", "consent, founder", "uploading", "link, not a sync link",
                                  "both codes", "authentication cancelled", "plan, changed", "joined",
                                  "every kind to decide", "every field", "rename", "of each kind", "two Macs", "two lists",
                                  "the group of two Macs"]
        // It makes the sentences from the values.
        let group = SyncScreenStates.exposureGroups().filter { $0.name == "two Macs" }.map { state in
            Screen(name: "the group of two Macs", view: AnyView(SyncSettingsSection(values: state.values, actions: .none)))
        }
        var compared = Set<String>()
        for part in Self.parts() + [("group", group, false)] {
            for screen in part.screens where names.contains(screen.name) {
                func open() -> NSView {
                    Self.host(screen.view.frame(width: 760, height: 1_400, alignment: .top))
                }
                AppLanguage.apply(mode: "zh-Hans")
                func drawn(_ view: NSView) throws -> Data { try Self.png(RemoteApprovalRenderTests.render(view)) }
                let switched = open(), chinese = try drawn(switched)
                AppLanguage.apply(mode: "en")
                XCTAssertNotEqual(chinese, try drawn(switched), "\(part.name) \(screen.name) kept the language")
                // A caret blinks, so the two can differ for a while. A text that kept its language differs each time.
                let end = Date(timeIntervalSinceNow: 3)
                var isSame = try drawn(switched) == drawn(open())
                while !isSame, Date() < end {
                    RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
                    isSame = try drawn(switched) == drawn(open())
                }
                XCTAssertTrue(isSame, "a part of \(part.name) \(screen.name) kept the language")
                compared.insert(screen.name)
            }
        }
        XCTAssertEqual(compared, names)
    }

    // MARK: Accessibility

    /// A code is on the screen and nowhere else: VoiceOver says where it belongs, and what is typed is no value either.
    func testNoCodeReachesTheAccessibilityTree() throws {
        let codes = [SyncScreenStates.joinerCode, SyncScreenStates.memberCode].flatMap { [$0.digits, $0.formatted] }
        func texts(_ view: some View) -> [String] { Self.accessibilityTexts(in: Self.host(view)).filter { !$0.isEmpty } }
        var read: [String: [String]] = [:]
        for state in SyncScreenStates.addScreens() where state.name.hasPrefix("code") {
            read["add: " + state.name] = texts(SyncAddSheet(values: state.values, actions: .none, entry: state.entry))
        }
        for state in SyncScreenStates.joinScreens() where state.name.contains("code") {
            read["join: " + state.name] = texts(SyncJoinSheet(values: state.values, actions: .none, camera: QRScanTestCamera(), entry: state.entry))
        }
        for (name, texts) in read {
            for code in codes { XCTAssertFalse(texts.contains { $0.contains(code) }, "\(name): \(texts)") }
        }
        // The tree was read: it names the Mac on which each code belongs.
        XCTAssertEqual(read["add: code 2"]?.contains("Enter this code on “MacBook Air”."), true)
        XCTAssertEqual(read["join: both codes"]?.contains("Enter this code on “Mac Studio”."), true)
    }

    /// The field itself says which Mac shows its code. One of the sheets has that sentence nowhere else.
    func testTheFieldForACodeNamesTheMacThatShowsIt() throws {
        let add = try XCTUnwrap(SyncScreenStates.addScreens().first { $0.name == "code 1, typed" })
        let join = try XCTUnwrap(SyncScreenStates.joinScreens().first { $0.name == "code 2, typed" })
        for (view, mac) in [(Self.host(SyncAddSheet(values: add.values, actions: .none, entry: add.entry)), SyncScreenStates.air),
                            (Self.host(SyncJoinSheet(values: join.values, actions: .none, camera: QRScanTestCamera(), entry: join.entry)),
                             SyncScreenStates.studio)] {
            Self.withAccessibilityElements(of: view) { elements in
                let fields = elements.filter { Self.accessibility($0, "Identifier") as? String == "sync-code-entry" }
                XCTAssertFalse(fields.isEmpty)
                for field in fields {
                    XCTAssertEqual(Self.accessibility(field, "Label") as? String, "Enter the code shown on “\(mac)”.")
                }
            }
        }
    }

    /// The names that do not sync take their own height in the group, and scroll from the height of the backup's lists on.
    func testTheGroupGrowsWithItsNamesUpToALimit() {
        func height(_ count: Int, hugsContent: Bool) -> CGFloat {
            let names = SyncScreenStates.names(count).values.map(\.name).sorted()
            return Self.host(BackupNameLists(lists: [.init(id: "names", title: nil, names: names)], hugsContent: hugsContent)
                .frame(width: Self.groupWidth)).bounds.height
        }
        let row = (height(6, hugsContent: true) - height(3, hugsContent: true)) / 3
        XCTAssertEqual(height(8, hugsContent: true), height(6, hugsContent: true) + 2 * row, accuracy: 1)
        XCTAssertLessThan(height(8, hugsContent: true), BackupSheetMetrics.listMaxHeight)
        XCTAssertEqual(height(40, hugsContent: true), BackupSheetMetrics.listMaxHeight)
        XCTAssertEqual(height(8, hugsContent: false), BackupSheetMetrics.listMaxHeight, "a backup's sheet stays as it was")
        // And so does the group around them.
        func group(_ count: Int) -> CGFloat {
            let values = SyncScreenStates.member(SyncScreenStates.refused(count)) { $0.credentials = SyncScreenStates.names(count) }
            return Self.host(SyncSettingsSection(values: values, actions: .none).frame(width: Self.groupWidth)).bounds.height
        }
        XCTAssertEqual(group(8), group(6) + 2 * row, accuracy: 1)
    }

    /// However long a group's name is, one credential takes two lines of the merge plan.
    func testALongSummaryEndsAfterTwoLines() {
        func height(_ name: String) -> CGFloat {
            let plan = SyncMergePlanValues(added: 1, changed: [.init(name: "NAS", settings: [.group(name)])])
            return Self.host(SyncJoinSheet(values: SyncScreenStates.join(.plan(plan, isChanged: false)), actions: .none, camera: QRScanTestCamera())).bounds.height
        }
        let two = height(String(repeating: "Synthetic Servers ", count: 5))
        XCTAssertGreaterThan(two, height("Servers"))
        XCTAssertEqual(height(String(repeating: "Synthetic Servers ", count: 30)), two)
    }

    /// Return and the button may both arrive for one entry, which counts once: the entry is gone when it has been sent.
    func testOneEntryIsSentOnce() throws {
        var sent: [String] = []
        let add = SyncAddActions.entering { sent.append("add " + $0) }, join = SyncJoinActions.entering { sent.append("join " + $0) }
        let addState = try XCTUnwrap(SyncScreenStates.addScreens().first { $0.name == "code 1, typed" })
        let joinState = try XCTUnwrap(SyncScreenStates.joinScreens().first { $0.name == "code 2, typed" })
        for view in [Self.host(SyncAddSheet(values: addState.values, actions: add, entry: addState.entry)),
                     Self.host(SyncJoinSheet(values: joinState.values, actions: join, camera: QRScanTestCamera(), entry: joinState.entry))] {
            try Self.withAccessibilityElements(of: view) { elements in
                let confirm = try XCTUnwrap(elements.first { Self.accessibility($0, "Identifier") as? String == "sync-confirm" })
                for _ in 1...2 { confirm.perform(NSSelectorFromString("accessibilityPerformPress")) }
            }
        }
        XCTAssertEqual(sent, ["add " + addState.entry, "join " + joinState.entry])
    }

    /// The sheet keeps no choice of its own, so a plan that is opened again has the switch as the person left it, and with it
    /// the permissions that Merge brings.
    func testTheSwitchOfTheMergePlanIsKeptOutsideTheSheet() throws {
        var chosen: [Bool] = []
        for (isOn, permission) in [(true, "Allow"), (false, "Ask every time")] {
            let values = SyncScreenStates.join(.plan(SyncScreenStates.plan, isChanged: false), usesAllowRemote: isOn)
            let view = Self.host(SyncJoinSheet(values: values, actions: .choosing({ chosen.append($0) }), camera: QRScanTestCamera()))
            XCTAssertTrue(Self.accessibilityTexts(in: view).contains(permission))
            try Self.withAccessibilityElements(of: view) { elements in
                let toggle = try XCTUnwrap(elements.first { Self.accessibility($0, "Identifier") as? String == "sync-allow-remote" })
                XCTAssertEqual((Self.accessibility(toggle, "Value") as? NSNumber)?.boolValue, isOn)
                toggle.perform(NSSelectorFromString("accessibilityPerformPress"))
            }
        }
        XCTAssertEqual(chosen, [false, true])
    }

    func testMergeCannotBePressedWhileSomethingStopsTheJoin() throws {
        let cases: [(stop: SyncStop?, merges: Int)] = [(nil, 1), (.iCloud, 0)]
        for (stop, expected) in cases {
            var merges = 0
            let values = SyncScreenStates.join(.plan(SyncScreenStates.plan, isChanged: false), stop: stop)
            let view = Self.host(SyncJoinSheet(values: values, actions: .choosing({ _ in }, merge: { merges += 1 }), camera: QRScanTestCamera()))
            try Self.withAccessibilityElements(of: view) { elements in
                let merge = try XCTUnwrap(elements.first { Self.accessibility($0, "Identifier") as? String == "sync-merge" })
                merge.perform(NSSelectorFromString("accessibilityPerformPress"))
            }
            XCTAssertEqual(merges, expected)
        }
    }

    /// What VoiceOver can read of a view: every label, value, title, help, placeholder and identifier.
    static func accessibilityTexts(in view: NSView) -> [String] {
        withAccessibilityElements(of: view) { elements in
            elements.flatMap { element in
                ["Label", "Value", "ValueDescription", "Title", "Help", "PlaceholderValue", "Identifier"]
                    .compactMap { accessibility(element, $0) }.map { "\($0)" }
            }
        }
    }

    /// SwiftUI builds its elements only while an assistive application is there, and for a view in a window. This process
    /// says for that time that there is one, and the window is never shown. `window` already has the view.
    static func withAccessibilityElements<Result>(of view: NSView, in window: NSWindow? = nil,
                                                  _ use: ([NSObject]) throws -> Result) rethrows -> Result {
        NSApp.setValue(true, forKey: "accessibilityEnhancedUserInterface")
        defer { NSApp.setValue(false, forKey: "accessibilityEnhancedUserInterface") }
        let window = window ?? NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        if window.contentView !== view { window.contentView = view }
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        var elements: [NSObject] = [], open: [NSObject] = [view]
        while let element = open.popLast(), elements.count < 1_000 {
            elements.append(element)
            open += (accessibility(element, "Children") as? [NSObject]) ?? []
        }
        return try use(elements)
    }

    /// The elements of SwiftUI answer to the accessibility methods without declaring the protocol.
    static func accessibility(_ element: NSObject, _ name: String) -> Any? {
        let name = "accessibility" + name
        return element.responds(to: NSSelectorFromString(name)) ? element.value(forKey: name) : nil
    }

    // MARK: Parts

    private static func parts() -> [Part] {
        [
            ("group", (SyncScreenStates.group() + SyncScreenStates.decisionGroups()).map { state in
                Screen(name: state.name, view: AnyView(SyncSettingsSection(values: state.values, actions: .none)
                    .frame(width: groupWidth).padding(Theme.Spacing.lg).background(Theme.windowBackground)))
            }, false),
            ("add", SyncScreenStates.addScreens().map { state in
                Screen(name: state.name,
                       view: AnyView(SyncAddSheet(values: state.values, actions: .none, entry: state.entry)))
            }, true),
            ("join", SyncScreenStates.joinScreens().map { state in
                Screen(name: state.name,
                       view: AnyView(SyncJoinSheet(values: state.values, actions: .none, camera: QRScanTestCamera(),
                                                 link: state.link, entry: state.entry)))
            }, true),
        ] + decisionParts()
    }

    private static func fileName(_ name: String) -> String {
        name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
            .split(separator: "-").joined(separator: "-")
    }

    private static func outputDirectory() throws -> URL? {
        guard let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] else { return nil }
        let directory = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent("sync", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    // MARK: Drawing

    private static func draw(_ screens: [Screen], _ appearance: NSAppearance.Name, isSheet: Bool) throws -> [NSBitmapImageRep] {
        try screens.map { screen in
            try autoreleasepool {
                let hosting = host(screen.view, appearance)
                XCTAssertGreaterThan(hosting.bounds.height, 60, screen.name)
                if isSheet {
                    XCTAssertEqual(hosting.bounds.width, BackupSheetMetrics.width, screen.name)
                    XCTAssertLessThanOrEqual(hosting.bounds.height, WorkspaceVisualContract.windowHeight, screen.name)
                }
                return try RemoteApprovalRenderTests.render(hosting)
            }
        }
    }

    static func host(_ view: some View, _ appearance: NSAppearance.Name = .aqua) -> NSView {
        _ = NSApplication.shared
        let hosting = NSHostingView(rootView: view)
        hosting.appearance = NSAppearance(named: appearance)
        hosting.frame = CGRect(origin: .zero, size: hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        return hosting
    }

    static func png(_ bitmap: NSBitmapImageRep) throws -> Data {
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    /// All states of a part on one image, row by row, each under its number and name.
    private static func overview(_ states: [(name: String, image: NSBitmapImageRep)], isDark: Bool) throws -> NSBitmapImageRep {
        let columns = 3, gap: CGFloat = 32, caption: CGFloat = 28
        let width = states.map(\.image.size.width).max() ?? 0
        let rows = stride(from: 0, to: states.count, by: columns).map { Array(states[$0..<min($0 + columns, states.count)]) }
        let heights = rows.map { row in (row.map(\.image.size.height).max() ?? 0) + caption + gap }
        let size = CGSize(width: CGFloat(columns) * (width + gap) + gap, height: heights.reduce(gap, +))
        let sheet = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * 2), pixelsHigh: Int(size.height * 2), bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        sheet.size = size
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
        (isDark ? NSColor(white: 0.24, alpha: 1) : NSColor(white: 0.82, alpha: 1)).setFill()
        CGRect(origin: .zero, size: size).fill()
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14, weight: .semibold), .foregroundColor: isDark ? NSColor.white : NSColor.black,
        ]
        var top = size.height - gap
        for (row, states) in rows.enumerated() {
            for (column, state) in states.enumerated() {
                let left = gap + CGFloat(column) * (width + gap), number = row * columns + column + 1
                ("\(number)  \(state.name)" as NSString).draw(at: CGPoint(x: left, y: top - caption + 8), withAttributes: attributes)
                state.image.draw(in: CGRect(x: left, y: top - caption - state.image.size.height,
                                            width: state.image.size.width, height: state.image.size.height))
            }
            top -= heights[row]
        }
        return sheet
    }
}

extension SyncSettingsActions {
    static var none: Self {
        Self(addMac: {}, joinLibrary: {}, continueAdd: {}, reviewMerge: {}, cancelBegun: {}, dismiss: { _ in },
             ignoreSetAside: {}, setAllowRemote: { _ in })
    }
}

extension SyncAddActions {
    static var none: Self { entering { _ in } }

    static func entering(_ enter: @escaping (String) -> Void) -> Self {
        Self(copy: { _ in }, renew: {}, enter: enter, add: { _ in }, cancel: {}, close: {})
    }
}

extension SyncJoinActions {
    static var none: Self { entering { _ in } }

    static func entering(_ enter: @escaping (String) -> Void) -> Self {
        Self(open: { _ in }, enter: enter, confirm: {}, setAllowRemote: { _ in }, merge: {}, cancel: {}, close: {})
    }

    static func choosing(_ setAllowRemote: @escaping (Bool) -> Void, merge: @escaping () -> Void = {}) -> Self {
        Self(open: { _ in }, enter: { _ in }, confirm: {}, setAllowRemote: setAllowRemote, merge: merge, cancel: {}, close: {})
    }
}
