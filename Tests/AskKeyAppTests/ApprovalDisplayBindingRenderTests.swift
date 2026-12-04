import AppKit
import SwiftUI
import XCTest
import AskKeyBroker
@testable import AskKeyAppKit

/// Renders, in English and Simplified Chinese, the real approval panel for a
/// read request whose requester name imitates the title's trusted half, and
/// for a modify that replaces a value and changes where it is delivered,
/// each collapsed and with Details open, as 2x PNGs. Nothing is ordered in.
/// Set `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to its
/// `approval-display-binding` folder.
@MainActor
final class ApprovalDisplayBindingRenderTests: AskKeyAppTestCase {
    private var directory: URL!
    private var keepsRenders = false
    private var previousIcon: NSImage?

    override func setUp() async throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("approval-display-binding", isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyApprovalDisplayBindingRenders-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = NSApplication.shared
        previousIcon = NSApp.applicationIconImage
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSApp.applicationIconImage = NSImage(contentsOf: root.appendingPathComponent("assets/AppIcon.icon/Assets/AppIcon.png"))
    }

    override func tearDown() async throws {
        NSApp.applicationIconImage = previousIcon
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    func testHostileRequesterAndDeliveryChangeCardsRenderInBothLanguages() throws {
        var names: [String] = []
        try ApprovalCardFixtures.withLanguages { language in
            let tag = language == "en" ? "en" : "zh"
            for expanded in [false, true] {
                let state = expanded ? "details" : "collapsed"
                let hostile = FrozenAgentApprovalPrompt(request: ApprovalDisplayBindingTests.request(.read),
                    trustedCredentialName: "prod-db", expiresAt: Date().addingTimeInterval(299), timedAllowanceEnabled: true,
                    detailsExpanded: expanded, finish: { _ in XCTFail("Rendering must never decide") })
                let first = "01-\(tag)-hostile-requester-\(state)"
                try render(hostile, as: first)
                let delivery = ApprovalDisplayBindingTests.deliveryChangePrompt(expanded: expanded)
                let second = "02-\(tag)-modify-delivery-change-\(state)"
                try render(delivery, as: second)
                names += [first, second]
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(Set(files), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 8)
    }

    // MARK: Rendering

    /// The same panel assembly as live presentation, on a 1440 × 900 screen.
    private func render(_ prompt: FrozenAgentApprovalPrompt, as name: String) throws {
        let panel = AppDelegate.makeFrozenApprovalPanel(prompt, visibleFrame: { _ in NSRect(x: 0, y: 0, width: 1440, height: 900) })
        panel.appearance = NSAppearance(named: .aqua)
        defer { panel.contentViewController = nil; panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        for _ in 0..<8 {
            panel.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertFalse(panel.isVisible)
        if let title = topmostScrollView(in: content), let document = title.documentView {
            XCTAssertLessThanOrEqual(document.frame.height, title.contentView.bounds.height + 1,
                                     "\(name): the whole title is in view without scrolling")
        }
        let frame = try XCTUnwrap(content.superview)
        _ = try RemoteApprovalRenderTests.render(frame) // warm lazy image drawing
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        try export(frame, as: name)
    }

    /// The card's first scrolling region is its title.
    private func topmostScrollView(in root: NSView) -> NSScrollView? {
        var pending = [root]
        var found: [NSScrollView] = []
        while let view = pending.popLast() {
            if let scroll = view as? NSScrollView, !scroll.isHidden { found.append(scroll) }
            pending.append(contentsOf: view.subviews)
        }
        return found.max { $0.convert($0.bounds, to: nil).maxY < $1.convert($1.bounds, to: nil).maxY }
    }

    /// Writes the PNG and fails when it is nearly a single color, as a view
    /// that drew nothing would be.
    private func export(_ view: NSView, as name: String) throws {
        let bitmap = try RemoteApprovalRenderTests.render(view)
        var colors = Set<String>()
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 12) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: 12) {
                guard let color = bitmap.colorAt(x: x, y: y) else { continue }
                colors.insert(String(format: "%.2f %.2f %.2f", color.redComponent, color.greenComponent, color.blueComponent))
            }
        }
        XCTAssertGreaterThan(colors.count, 8, "\(name) drew nothing")
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5_000, "\(name) did not render")
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
