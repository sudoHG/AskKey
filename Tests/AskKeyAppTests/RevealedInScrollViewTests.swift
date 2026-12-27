import AppKit
import SwiftUI
import XCTest
@testable import AskKeyAppKit

/// A question opens below its button, which may be the last thing that the window shows.
@MainActor
final class RevealedInScrollViewTests: AskKeyAppTestCase {
    private typealias States = SyncRecoveryScreenStates

    @Observable
    @MainActor
    final class Page {
        var values = States.member(SyncScreenStates.status())
    }

    private struct PageView: View {
        let page: Page

        var body: some View {
            ScrollView {
                VStack(spacing: 0) {
                    Color.clear.frame(height: 400)
                    SyncSettingsSection(values: page.values, actions: .none)
                    Color.clear.frame(height: 400)
                }
            }
        }
    }

    func testAQuestionThatThePersonOpensIsScrolledIntoView() async throws {
        let page = Page()
        let content = NSHostingView(rootView: PageView(page: page))
        content.sizingOptions = []
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 300), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = content
        defer { window.close() }
        content.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(Self.views(NSScrollView.self, in: content).first)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0)

        // One that stands there by itself moves nothing.
        page.values = States.member(SyncScreenStates.status()) { $0.departures = [States.departure(5, "iMac")] }
        await settle(content)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0)
        XCTAssertTrue(Self.views(RevealedInScrollView.Row.self, in: content).isEmpty)

        page.values = States.asking(.leave(.asked))
        await settle(content)
        let row = try XCTUnwrap(Self.views(RevealedInScrollView.Row.self, in: content).first)
        XCTAssertGreaterThan(row.bounds.height, 30)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
        XCTAssertTrue(scroll.contentView.bounds.contains(row.convert(row.bounds, to: scroll.contentView)))

        // Once: the person may scroll away from it.
        scroll.contentView.scroll(to: .zero)
        page.values = States.asking(.leave(.asked), isRunning: true)
        await settle(content)
        XCTAssertEqual(scroll.documentVisibleRect.minY, 0)

        // Another question takes the same place.
        page.values = States.asking(.deleteLibrary)
        await settle(content)
        XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 0)
    }

    private func settle(_ content: NSView) async {
        for _ in 0..<5 {
            content.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func views<Wanted: NSView>(_ type: Wanted.Type, in view: NSView) -> [Wanted] {
        [view as? Wanted].compactMap { $0 } + view.subviews.flatMap { views(type, in: $0) }
    }
}
