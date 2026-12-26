import AppKit
import SwiftUI

/// Behind a row that a button opens below itself: scrolls the page so far that the whole row shows, once. Without it, a question
/// below the last visible button looks as if the click had done nothing.
struct RevealedInScrollView: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Row() }
    func updateNSView(_ view: NSView, context: Context) {}

    final class Row: NSView {
        private var isRevealed = false

        override func layout() {
            super.layout()
            guard !isRevealed, window != nil, !bounds.isEmpty else { return }
            isRevealed = true
            // The rows below it take their places in the same pass.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                scrollToVisible(bounds)
            }
        }
    }
}
