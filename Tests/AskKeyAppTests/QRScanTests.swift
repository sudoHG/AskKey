import AVFoundation
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// When the camera of the Join sheet runs, and what a scan leaves behind (#512). No test has a real camera.
@MainActor
final class QRScanTests: AskKeyAppTestCase {
    private static let foreign = DevicesPresentation.Notice(text: "This isn't a sync link.", isWarning: true)
    private static let failure = DevicesPresentation.Notice(text: "That didn't work. Try again.", isWarning: true)
    /// What the sheet itself says under the field.
    private static let own = DevicesPresentation.Notice(text: "This link has expired.", isWarning: true)

    private var taken: [String] = []
    private var log: [String] = []

    override func setUp() async throws { AppLanguage.apply(mode: "en") }

    /// A scanner in a visible window that has looked for its camera.
    private func scanner(_ camera: QRScanTestCamera, isActive: @escaping @MainActor () -> Bool = { true },
                         retryDelays: [TimeInterval] = []) -> QRScanner {
        let focus = ManagementAuthenticationFocus(isActive: { isActive() }, yield: { _ in },
                                                  activate: { [weak self] in self?.log.append("activate, \(camera.starts) starts") },
                                                  retryDelays: retryDelays)
        let scanner = QRScanner(camera: camera, focus: focus) { [weak self] in self?.log.append("settings") }
        scanner.windowChanged(isVisible: true)
        scanner.lookForCamera()
        return scanner
    }

    private func begin(_ scanner: QRScanner) { scanner.begin { [weak self] in self?.taken.append($0) } }

    // MARK: What is read

    func testASyncLinkEndsTheScanAndIsTakenOnce() async throws {
        let camera = QRScanTestCamera(), scanner = scanner(camera), frame = try QRScanFrames.frame(QRScanFrames.link)
        begin(scanner)
        XCTAssertTrue(scanner.isScanning)
        await camera.deliver(frame)
        XCTAssertEqual(taken, [QRScanFrames.link])
        XCTAssertFalse(scanner.isScanning)
        XCTAssertNil(scanner.line(insteadOf: Self.own), "the line under a new link is empty")
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.expiredLink))
        XCTAssertEqual(taken, [QRScanFrames.link], "a second link comes too late")
        XCTAssertEqual([camera.starts, camera.stops], [1, 1])
        scanner.linkWasOpened()
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.own, "after Continue the sheet speaks again")
    }

    func testAnotherCodeIsSaidAndTheCameraGoesOn() async throws {
        let camera = QRScanTestCamera(), scanner = scanner(camera)
        begin(scanner)
        XCTAssertNil(scanner.line(insteadOf: Self.own), "a scan begins with an empty line")
        await camera.deliver(try QRScanFrames.frame([]))
        XCTAssertNil(scanner.line(insteadOf: Self.own))
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.webAddress))
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.foreign)
        await camera.deliver(try QRScanFrames.frame([]))
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.foreign, "it stays until the scan ends")
        XCTAssertTrue(scanner.isScanning)
        XCTAssertEqual([camera.starts, camera.stops, taken.count], [1, 0, 0])
        scanner.end()
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.own)
        begin(scanner)
        XCTAssertNil(scanner.line(insteadOf: Self.own), "the next scan begins with an empty line")
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.link))
        XCTAssertEqual(taken, [QRScanFrames.link])
    }

    // MARK: When the camera runs

    func testBeforeTheClickTheAppOnlyLooksForACamera() {
        let camera = QRScanTestCamera(.notAsked)
        XCTAssertTrue(scanner(camera).canBegin)
        XCTAssertEqual(camera.calls, ["isPresent", "permission"])
    }

    func testEachEndStopsTheCameraOnceAndWhatComesLaterCountsForNothing() async throws {
        let link = try QRScanFrames.frame(QRScanFrames.link), other = try QRScanFrames.frame(QRScanFrames.webAddress)
        let ends: [(name: String, line: DevicesPresentation.Notice?, end: (QRScanner, QRScanTestCamera) async -> Void)] = [
            ("a link", nil, { await $1.deliver(link) }),
            ("Back, or the sheet is gone", Self.own, { scanner, _ in scanner.end() }),
            ("the window can't be seen", Self.own, { scanner, _ in scanner.windowChanged(isVisible: false) }),
            ("the camera", Self.failure, { $1.fail() }),
        ]
        for (name, line, end) in ends {
            taken = []
            let camera = QRScanTestCamera(), scanner = scanner(camera)
            begin(scanner)
            await end(scanner, camera)
            let count = taken.count
            func check(_ moment: String) {
                XCTAssertFalse(scanner.isScanning, "\(name), \(moment)")
                XCTAssertEqual([camera.starts, camera.stops], [1, 1], "\(name), \(moment)")
                XCTAssertEqual(scanner.line(insteadOf: Self.own), line, "\(name), \(moment)")
                XCTAssertEqual(taken.count, count, "\(name), \(moment)")
            }
            check("at once")
            await camera.deliver(other)
            await camera.deliver(link)
            camera.fail()
            scanner.end()
            scanner.windowChanged(isVisible: false)
            scanner.windowChanged(isVisible: true)
            check("later")
            // Only a click starts the next scan, in which the last one's frames and failures don't count either.
            begin(scanner)
            await camera.deliver(other, toScan: 0)
            XCTAssertNil(scanner.line(insteadOf: Self.own), name)
            await camera.deliver(link, toScan: 0)
            camera.fail(scan: 0)
            XCTAssertTrue(scanner.isScanning, name)
            XCTAssertEqual([camera.starts, camera.stops, taken.count], [2, 1, count], name)
            scanner.end()
            XCTAssertEqual(scanner.line(insteadOf: Self.own), line, "\(name): the field is as it was")
        }
    }

    func testAWindowThatNobodySeesStartsNoCamera() {
        let camera = QRScanTestCamera(), scanner = scanner(camera)
        scanner.windowChanged(isVisible: false)
        begin(scanner)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual([camera.starts, camera.stops], [0, 0])
        XCTAssertTrue(scanner.canBegin)
    }

    // MARK: Without a picture

    func testWithoutACameraNothingCanBegin() {
        for camera in [QRScanTestCamera(isPresent: false), QRScanTestCamera(.restricted)] {
            let scanner = scanner(camera)
            XCTAssertFalse(scanner.canBegin)
            begin(scanner)
            XCTAssertFalse(scanner.isScanning)
            XCTAssertEqual([camera.starts, log.count], [0, 0])
        }
    }

    func testOnceAllowedTheAppComesBackAndTheScannerOpens() async throws {
        let camera = QRScanTestCamera(.notAsked)
        // Another App takes the focus after the prompt.
        var isActive = false
        let scanner = scanner(camera, isActive: { defer { isActive = true }; return isActive }, retryDelays: [0.2, 0.3])
        begin(scanner)
        await camera.waitForQuestion()
        XCTAssertFalse(scanner.isScanning, "the field stays")
        XCTAssertFalse(scanner.canBegin)
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.own)
        scanner.windowChanged(isVisible: false)
        await camera.answer(true)
        XCTAssertEqual(camera.starts, 0, "not before the App is back")
        scanner.windowChanged(isVisible: true)
        try await waitUntil { scanner.isScanning }
        XCTAssertEqual(log, ["activate, 0 starts", "activate, 0 starts"], "once more, but not when it is active")
        XCTAssertEqual(camera.calls.count { $0 == "ask" }, 1)
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.link))
        XCTAssertEqual(taken, [QRScanFrames.link])
        XCTAssertEqual([camera.starts, camera.stops], [1, 1])
    }

    func testAfterARefusalNothingChanges() async {
        let camera = QRScanTestCamera(.notAsked), scanner = scanner(camera)
        begin(scanner)
        await camera.answer(false)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertTrue(scanner.canBegin)
        XCTAssertEqual(scanner.line(insteadOf: Self.own), Self.own)
        XCTAssertEqual([camera.starts, camera.stops, log.count], [0, 0, 0])
    }

    func testALateAnswerCountsForNothing() async throws {
        let ends: [(QRScanner) -> Void] = [{ $0.end() }, { $0.linkWasOpened() }]
        for end in ends {
            for isAllowed in [true, false] {
                let camera = QRScanTestCamera(.notAsked), scanner = scanner(camera)
                begin(scanner)
                await camera.waitForQuestion()
                end(scanner)
                XCTAssertTrue(scanner.canBegin)
                await camera.answer(isAllowed)
                XCTAssertFalse(scanner.isScanning)
                XCTAssertEqual([camera.starts, camera.stops, log.count], [0, 0, 0])
            }
        }
        // The sheet is gone before the App has asked.
        let unasked = QRScanTestCamera(.notAsked), closed = scanner(unasked)
        begin(closed)
        closed.end()
        await QRScanTestCamera.settle()
        XCTAssertEqual(unasked.calls.count { $0 == "ask" }, 0)
        // The sheet is gone while the App comes back.
        let camera = QRScanTestCamera(.notAsked), scanner = scanner(camera, isActive: { false }, retryDelays: [0.2])
        begin(scanner)
        await camera.answer(true)
        scanner.end()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual([camera.starts, camera.stops, log.count], [0, 0, 1])
    }

    func testAnEarlierRefusalOpensTheSettings() {
        let camera = QRScanTestCamera(.refused), scanner = scanner(camera)
        XCTAssertTrue(scanner.canBegin)
        begin(scanner)
        XCTAssertEqual(log, ["settings"])
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual([camera.starts, camera.calls.count { $0 == "ask" }], [0, 0])
    }

    func testACameraThatDoesNotOpenLeadsToTheFieldAndItsLine() {
        let camera = QRScanTestCamera(opens: false), scanner = scanner(camera)
        begin(scanner)
        XCTAssertFalse(scanner.isScanning)
        XCTAssertEqual(scanner.line(insteadOf: nil), Self.failure)
        XCTAssertEqual([camera.starts, camera.stops], [1, 1])
        XCTAssertTrue(scanner.canBegin, "the person can try again")
        scanner.linkWasOpened()
        XCTAssertNil(scanner.line(insteadOf: nil))
    }

    // MARK: No trace

    func testAScanLeavesNothingOfTheLinkInTheScanner() async throws {
        let camera = QRScanTestCamera(), scanner = scanner(camera)
        begin(scanner)
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.webAddress))
        await camera.deliver(try QRScanFrames.frame(QRScanFrames.link))
        XCTAssertEqual(taken, [QRScanFrames.link])
        var dumped = "", secret = QRScanFrames.link
        dump(scanner, to: &dumped)
        XCTAssertTrue(dumped.contains("QRScanTestCamera"), "it was dumped")
        secret.removeFirst(PairingQRPayload.prefix.count)
        for text in [dumped, "\(scanner)", String(reflecting: scanner)] {
            for part in [secret, QRScanFrames.webAddress, "askkey.sudohg.com"] { XCTAssertFalse(text.contains(part), text) }
        }
    }

    func testOneFileUsesTheCameraAndNoneOfTheScannerLogs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        var importing: [String] = [], scanner = 0
        for case let file as URL in try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
        where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            if text.contains("import AVFoundation") { importing.append(file.lastPathComponent) }
            // The Join sheet takes the link.
            guard file.lastPathComponent.hasPrefix("QRScan") || file.lastPathComponent == "SyncJoinSheet.swift" else { continue }
            scanner += 1
            let words = #"\b(print|debugPrint|dump|NSLog|os_log|Logger|OSLog|UserDefaults|NSPasteboard|FileManager)\b|import os\b"#
            XCTAssertNil(text.range(of: words, options: .regularExpression), file.lastPathComponent)
        }
        XCTAssertEqual(importing, ["QRScanMacCamera.swift"])
        XCTAssertEqual(scanner, 6)
    }

    // MARK: The sheet

    func testTheLinkStandsInTheFieldAsIfItWasPasted() async throws {
        let sheet = QRScanTestSheet(.link(.notALink), camera: QRScanTestCamera(), link: "something else")
        XCTAssertEqual(sheet.buttons, ["sync-scan", "sync-cancel", "sync-continue"])
        XCTAssertEqual(sheet.line, "This isn't a sync link.")
        sheet.press("sync-scan")
        XCTAssertEqual(sheet.buttons, ["sync-back", "sync-cancel"])
        XCTAssertNil(sheet.link, "the picture takes the place of the field")
        XCTAssertNil(sheet.line)
        await sheet.camera.deliver(try QRScanFrames.frame(QRScanFrames.link))
        sheet.settle()
        XCTAssertEqual(sheet.link, QRScanFrames.link)
        XCTAssertNil(sheet.line)
        XCTAssertEqual(sheet.buttons, ["sync-scan", "sync-cancel", "sync-continue"])
        XCTAssertEqual(sheet.opened, [], "nothing goes on before Continue")
        XCTAssertEqual(sheet.camera.stops, 1)
        sheet.press("sync-continue")
        XCTAssertEqual(sheet.opened, [QRScanFrames.link])
        XCTAssertEqual(sheet.line, "This isn't a sync link.", "the sheet's own line is back")
    }

    func testBackLeavesTheFieldAsItWas() async throws {
        let sheet = QRScanTestSheet(.link(.expired), camera: QRScanTestCamera(), link: "typed before")
        let height = sheet.view.fittingSize.height
        sheet.press("sync-scan")
        let scanning = sheet.view.fittingSize.height
        await sheet.camera.deliver(try QRScanFrames.frame(QRScanFrames.webAddress))
        sheet.settle()
        XCTAssertEqual(sheet.line, "This isn't a sync link.")
        XCTAssertEqual(sheet.view.fittingSize.height, scanning, "the line has its place from the start")
        sheet.press("sync-back")
        XCTAssertEqual(sheet.link, "typed before")
        XCTAssertEqual(sheet.line, "This link has expired.")
        XCTAssertEqual(sheet.view.fittingSize.height, height)
        XCTAssertEqual([sheet.camera.starts, sheet.camera.stops], [1, 1])
    }

    func testTheCameraStopsWithTheSheetItsStepAndItsWindow() {
        let ends: [(String, (QRScanTestSheet) -> Void)] = [
            ("Cancel, and the sheet is still there", { sheet in
                sheet.press("sync-cancel")
                XCTAssertEqual(sheet.cancels, 1)
            }),
            ("the sheet is closed", { $0.close() }),
            ("the App shows another step", { $0.show(.refused(.device(.managementRequired))) }),
            ("the window is hidden, minimized or covered", { $0.window.isSeen = false }),
        ]
        for (name, end) in ends {
            let sheet = QRScanTestSheet(camera: QRScanTestCamera())
            sheet.press("sync-scan")
            XCTAssertEqual([sheet.camera.starts, sheet.camera.stops], [1, 0], name)
            end(sheet)
            XCTAssertEqual([sheet.camera.starts, sheet.camera.stops], [1, 1], name)
            sheet.window.isSeen = true
            sheet.settle()
            XCTAssertEqual([sheet.camera.starts, sheet.camera.stops], [1, 1], "\(name): no scan by itself")
        }
    }

    func testTheButtonIsOffWithoutACameraAndWhileThePromptIsOpen() async {
        let forbidden = QRScanTestSheet(camera: QRScanTestCamera(.restricted))
        XCTAssertEqual(forbidden.isEnabled("sync-scan"), false)
        XCTAssertEqual(forbidden.camera.calls, ["isPresent", "permission"], "the App looks once")
        let asking = QRScanTestSheet(camera: QRScanTestCamera(.notAsked), link: "typed before")
        XCTAssertEqual(asking.isEnabled("sync-scan"), true)
        XCTAssertEqual(asking.camera.calls, ["isPresent", "permission"])
        asking.press("sync-scan")
        await asking.camera.waitForQuestion()
        XCTAssertEqual(asking.isEnabled("sync-scan"), false)
        XCTAssertEqual(asking.link, "typed before")
        await asking.camera.answer(false)
        asking.settle()
        XCTAssertEqual(asking.isEnabled("sync-scan"), true)
        XCTAssertEqual(asking.camera.starts, 0)
        // Continue ends the question, also when the sheet stays on this step.
        asking.press("sync-scan")
        await asking.camera.waitForQuestion()
        asking.press("sync-continue")
        XCTAssertEqual(asking.opened, ["typed before"])
        XCTAssertEqual(asking.isEnabled("sync-scan"), true)
        await asking.camera.answer(false)
    }

    /// The layer that shows the Mac's own camera, here without one, laid out by SwiftUI as in the sheet.
    func testTheCamerasLayerIsAsLargeAsThePicture() throws {
        let camera = QRScanTestCamera(), scanner = scanner(camera)
        let layer = AVCaptureVideoPreviewLayer(sessionWithNoConnection: AVCaptureSession())
        let picture = QRScanMacCamera.view(showing: layer)
        camera.view = picture
        let window = QRScanTestWindow(contentRect: CGRect(x: 0, y: 0, width: 512, height: 400), styleMask: .borderless,
                                      backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: QRScanStep(scanner: scanner) { Text(verbatim: "Field") })
        window.settle()
        begin(scanner)
        for width: CGFloat in [512, 320, 640] {
            window.setContentSize(CGSize(width: width, height: 400))
            window.contentView?.layoutSubtreeIfNeeded()
            window.settle()
            XCTAssertEqual(picture.bounds.size, CGSize(width: width, height: width * 9 / 16))
            XCTAssertTrue(picture.layer === layer)
            XCTAssertEqual(layer.bounds, picture.bounds)
        }
    }

    /// The App does not come to the front for a sheet that is gone.
    func testTheQuestionEndsWithItsStep() async {
        let camera = QRScanTestCamera(.notAsked), scanner = scanner(camera)
        let view = NSHostingView(rootView: AnyView(QRScanStep(scanner: scanner) { Text(verbatim: "Field") }))
        let window = QRScanTestWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: .borderless,
                                      backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.settle()
        begin(scanner)
        await camera.waitForQuestion()
        view.rootView = AnyView(EmptyView())
        window.settle()
        await camera.answer(true)
        XCTAssertEqual([camera.starts, log.count], [0, 0])
        XCTAssertTrue(window.occlusionState.contains(.visible))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}
