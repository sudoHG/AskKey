import AppKit
import Foundation

@MainActor
struct ClipboardController {
    /// What one copy put there, until it is cleared.
    @MainActor
    struct Copy {
        fileprivate let pasteboard: NSPasteboard
        fileprivate let value: String
        fileprivate let changeCount: Int

        /// Clears it now, unless something else was copied since.
        func clear() {
            guard pasteboard.changeCount == changeCount, pasteboard.string(forType: .string) == value else { return }
            pasteboard.clearContents()
        }
    }

    // org.nspasteboard.ConcealedType tells clipboard managers not to record the value.
    private static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    private let pasteboard: NSPasteboard

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// Whoever keeps the answer can clear it before `delay` seconds are over.
    @discardableResult
    func copy(_ value: String, clearAfter delay: Double) -> Copy {
        pasteboard.clearContents()
        pasteboard.declareTypes([.string, Self.concealedType], owner: nil)
        pasteboard.setString(value, forType: .string)
        pasteboard.setString("", forType: Self.concealedType)
        let copy = Copy(pasteboard: pasteboard, value: value, changeCount: pasteboard.changeCount)
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            copy.clear()
        }
        return copy
    }
}
