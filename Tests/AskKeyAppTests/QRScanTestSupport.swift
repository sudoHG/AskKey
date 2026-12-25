import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// The camera of the tests. It opens nothing, notes what it is asked, and delivers what a test gives it, also long after it
/// was stopped.
@MainActor
final class QRScanTestCamera: QRScanCamera {
    private let present: Bool
    private let allowed: QRScanPermission
    private let opens: Bool
    private let picture: NSImage?
    /// Another view than the drawn picture's.
    var view: NSView?
    private(set) var calls: [String] = []
    private var scans: [(onFrame: @Sendable (CVPixelBuffer) -> Void, onFailure: @MainActor @Sendable () -> Void)] = []
    private var question: CheckedContinuation<Bool, Never>?
    private let queue = DispatchQueue(label: "qr-scan-test-camera")

    init(_ permission: QRScanPermission = .allowed, isPresent: Bool = true, opens: Bool = true, picture: NSImage? = nil) {
        (allowed, present, self.opens, self.picture) = (permission, isPresent, opens, picture)
    }

    var starts: Int { calls.count { $0 == "start" } }
    var stops: Int { calls.count { $0 == "stop" } }
    func forgetCalls() { calls = [] }

    var isPresent: Bool {
        calls.append("isPresent")
        return present
    }

    var permission: QRScanPermission {
        calls.append("permission")
        return allowed
    }

    func askForPermission() async -> Bool {
        calls.append("ask")
        return await withCheckedContinuation { question = $0 }
    }

    func start(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onFailure: @escaping @MainActor @Sendable () -> Void) {
        calls.append("start")
        scans.append((onFrame, onFailure))
        if !opens { onFailure() }
    }

    func stop() { calls.append("stop") }

    func makePicture() -> NSView {
        calls.append("makePicture")
        return view ?? Picture(image: picture)
    }

    // MARK: What a test makes it do

    /// Until the scanner has asked, for five seconds at most.
    func waitForQuestion() async {
        for _ in 0..<500 where question == nil { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(question != nil, "the scanner did not ask")
    }

    func answer(_ isAllowed: Bool) async {
        await waitForQuestion()
        question?.resume(returning: isAllowed)
        question = nil
        await Self.settle()
    }

    /// Off the main thread, as a camera does. By default it is the running scan's.
    func deliver(_ frame: CVPixelBuffer, toScan index: Int? = nil) async {
        let onFrame = scans[index ?? scans.count - 1].onFrame
        nonisolated(unsafe) let frame = frame
        await withCheckedContinuation { done in
            queue.async {
                onFrame(frame)
                done.resume()
            }
        }
        await Self.settle()
    }

    func fail(scan index: Int? = nil) { scans[index ?? scans.count - 1].onFailure() }

    /// The main queue has done all that was on it.
    static func settle() async {
        for _ in 1...5 { await withCheckedContinuation { done in DispatchQueue.main.async { done.resume() } } }
    }

    private final class Picture: NSView {
        private let image: NSImage?

        init(image: NSImage?) {
            self.image = image
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        /// Mirrored, as `QRScanCamera` asks.
        override func draw(_ dirtyRect: NSRect) {
            let mirror = NSAffineTransform()
            mirror.translateX(by: bounds.width, yBy: 0)
            mirror.scaleX(by: -1, yBy: 1)
            mirror.concat()
            image?.draw(in: bounds)
        }
    }
}

enum QRScanFrames {
    /// CI has no GPU to rely on.
    private static let context = CIContext(options: [.useSoftwareRenderer: true])

    static func qrCode(_ message: Data) -> CIImage? {
        let filter = CIFilter.qrCodeGenerator()
        (filter.message, filter.correctionLevel) = (message, "M")
        return filter.outputImage
    }

    static func aztecCode(_ message: Data) -> CIImage? {
        let filter = CIFilter.aztecCodeGenerator()
        filter.message = message
        return filter.outputImage
    }

    /// Frames of a camera, 1920 × 1080 pixels, with codes of 4 pixels per module that are slightly turned.
    static func frame(_ messages: [Data], drawnBy draw: (Data) -> CIImage? = QRScanFrames.qrCode) throws -> CVPixelBuffer {
        let area = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        var image = CIImage(color: CIColor(red: 0.55, green: 0.5, blue: 0.45)).cropped(to: area)
        for (index, message) in messages.enumerated() {
            let place = CGAffineTransform(scaleX: 4, y: 4).rotated(by: index.isMultiple(of: 2) ? 0.06 : -0.09)
                .concatenating(CGAffineTransform(translationX: 260 + 640 * CGFloat(index), y: 420))
            image = try XCTUnwrap(draw(message)).samplingNearest().transformed(by: place).composited(over: image)
        }
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
        let frame = try XCTUnwrap(buffer)
        context.render(image, to: frame)
        return frame
    }

    static func frame(_ texts: String...) throws -> CVPixelBuffer { try frame(texts.map { Data($0.utf8) }) }

    static let webAddress = "https://example.com/pair"
    static let link = SyncScreenStates.link(expiresAt: Date().addingTimeInterval(299)).text
    static let expiredLink = SyncScreenStates.link(expiresAt: SyncScreenStates.synced.addingTimeInterval(-86_400)).text

    /// As long as a sync link, for a purpose that nothing has yet.
    static var otherPurposeLink: String {
        get throws {
            var bytes = try SyncEnrollmentLink(text: link).bytes
            bytes[PairingQRPayload.byteCount] = SyncEnrollmentLink.purpose + 1
            return PairingQRPayload.prefix + Base64URL.encode(bytes)
        }
    }

    /// The code that pairs an iPhone.
    static var phoneLink: String {
        get throws {
            try PairingQRPayload(sessionID: XCTUnwrap(PairingSessionID(rawValue: Data(repeating: 7, count: 16))),
                                 secret: Data(repeating: 9, count: 32), qrExpiry: Date().addingTimeInterval(299),
                                 initiatorID: SyncScreenStates.card.deviceID, cardCommitment: Data(repeating: 5, count: 32)).text
        }
    }
}

/// A window that is never shown and says that it can be seen, until a test says otherwise.
final class QRScanTestWindow: NSWindow {
    var isSeen = true {
        didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
    }

    override var occlusionState: NSWindow.OcclusionState { isSeen ? .visible : [] }

    /// SwiftUI has drawn what changed.
    func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
}

/// The Join sheet in such a window, used through its accessibility elements.
@MainActor
final class QRScanTestSheet {
    let camera: QRScanTestCamera
    let window: QRScanTestWindow
    let view: NSHostingView<SyncJoinSheet>
    private(set) var opened: [String] = []
    private(set) var cancels = 0

    init(_ stage: SyncJoinValues.Stage = .link(nil), camera: QRScanTestCamera, link: String = "",
         appearance: NSAppearance.Name = .aqua) {
        self.camera = camera
        _ = NSApplication.shared
        view = NSHostingView(rootView: SyncJoinSheet(values: SyncScreenStates.join(stage), actions: .none, camera: camera, link: link))
        window = QRScanTestWindow(contentRect: CGRect(origin: .zero, size: view.fittingSize), styleMask: .borderless,
                                  backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = view
        show(stage, link: link)
    }

    /// Other values for the same sheet. What it keeps itself, the link too, stays.
    func show(_ stage: SyncJoinValues.Stage, link: String = "") {
        view.rootView = SyncJoinSheet(values: SyncScreenStates.join(stage), actions: actions, camera: camera, link: link)
        settle()
    }

    private var actions: SyncJoinActions {
        SyncJoinActions(open: { [weak self] in self?.opened.append($0) }, enter: { _ in }, confirm: {}, setAllowRemote: { _ in },
                        merge: {}, cancel: { [weak self] in self?.cancels += 1 }, close: {})
    }

    func settle() {
        window.settle()
        window.setContentSize(view.fittingSize)
        view.layoutSubtreeIfNeeded()
    }

    func press(_ button: String) {
        XCTAssertEqual(isEnabled(button), true, button)
        elements { _ = $0[button]?.perform(NSSelectorFromString("accessibilityPerformPress")) }
        settle()
    }

    func isEnabled(_ button: String) -> Bool? {
        elements { $0[button].map { ($0.value(forKey: "accessibilityEnabled") as? NSNumber)?.boolValue == true } }
    }

    var link: String? { elements { $0["sync-link-entry"].flatMap { SyncSettingsRenderTests.accessibility($0, "Value") as? String } } }
    var line: String? { elements { $0["sync-feedback"].flatMap { SyncSettingsRenderTests.accessibility($0, "Value") as? String } } }
    /// The identifiers of the sheet's buttons, from the leading edge on.
    var buttons: [String] {
        elements { elements in
            ["sync-scan", "sync-back", "sync-cancel", "sync-continue"].compactMap { name in
                elements[name].map { (name, ($0.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue.minX ?? 0) }
            }.sorted { $0.1 < $1.1 }.map(\.0)
        }
    }

    func close() {
        window.contentView = NSView()
        settle()
    }

    private func elements<Result>(_ use: ([String: NSObject]) -> Result) -> Result {
        SyncSettingsRenderTests.withAccessibilityElements(of: view, in: window) { elements in
            use(Dictionary(elements.compactMap { element in
                (SyncSettingsRenderTests.accessibility(element, "Identifier") as? String).map { ($0, element) }
            }) { first, _ in first })
        }
    }
}
