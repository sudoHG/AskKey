import AppKit
import CoreVideo
import Observation

/// Scans the other Mac's QR code in the Join sheet (credential-sync spec → Mac App and copy). The camera runs only while
/// the picture is there, and every way out of a scan goes through `end()`. No text of a code is kept.
@MainActor
@Observable
final class QRScanner {
    private enum Step: Equatable {
        case field
        /// The system's prompt is open, or it was answered just now.
        case asking
        /// `sawOther`: a QR code that is no sync link was there.
        case scanning(sawOther: Bool)
    }

    /// What stands under the field.
    private enum Line {
        case sheet, empty, failure
    }

    private var step = Step.field
    private var line = Line.sheet
    private var hasCamera = false
    @ObservationIgnored private var isWindowVisible = false
    /// Counts the scans that have ended, so that what a camera or the prompt says later is known to be too late.
    @ObservationIgnored private var ended = 0
    @ObservationIgnored private let camera: any QRScanCamera
    @ObservationIgnored private let focus: ManagementAuthenticationFocus
    @ObservationIgnored private let openSettings: @MainActor () -> Void

    init(camera: any QRScanCamera, focus: ManagementAuthenticationFocus = .application,
         openSettings: @escaping @MainActor () -> Void = QRScanner.openCameraSettings) {
        (self.camera, self.focus, self.openSettings) = (camera, focus, openSettings)
    }

    var isScanning: Bool {
        if case .scanning = step { true } else { false }
    }

    var canBegin: Bool { hasCamera && step == .field }

    /// The line under the picture or the field, where the sheet itself would say `own`.
    func line(insteadOf own: DevicesPresentation.Notice?) -> DevicesPresentation.Notice? {
        switch (step, line) {
        case (.scanning(sawOther: true), _): .init(text: appLocalized("This isn't a sync link."), isWarning: true)
        case (.scanning(sawOther: false), _), (_, .empty): nil
        case (_, .failure): .init(text: appLocalized("That didn't work. Try again."), isWarning: true)
        case (_, .sheet): own
        }
    }

    func makePicture() -> NSView { camera.makePicture() }

    // MARK: What the person does

    func lookForCamera() {
        hasCamera = camera.isPresent && camera.permission != .restricted
    }

    /// `take` gets the link.
    func begin(_ take: @escaping @MainActor (String) -> Void) {
        guard canBegin else { return }
        switch camera.permission {
        case .allowed: open(take)
        case .notAsked: ask(take)
        case .refused: openSettings()
        case .restricted: hasCamera = false
        }
    }

    /// **Continue**: from now on the sheet's own line counts again. The prompt may still be open, and its answer opens no
    /// scanner over that line.
    func linkWasOpened() {
        end()
        line = .sheet
    }

    /// Shows the field again as it was. It may be called more than once.
    func end() {
        guard step != .field else { return }
        let ranCamera = isScanning
        ended += 1
        step = .field
        if ranCamera { camera.stop() }
    }

    /// The App keeps a window that it hides, so nothing disappears then. Before a scan, the prompt may stand in front.
    func windowChanged(isVisible: Bool) {
        isWindowVisible = isVisible
        if !isVisible, isScanning { end() }
    }

    // MARK: A scan

    private func ask(_ take: @escaping @MainActor (String) -> Void) {
        step = .asking
        let scan = ended
        Task {
            // The sheet may be gone by now.
            guard scan == ended else { return }
            let isAllowed = await camera.askForPermission()
            guard scan == ended else { return }
            guard isAllowed else { return end() }
            // As after a Touch ID prompt, macOS may hand the focus to another App once more when its prompt has closed. That
            // App's window may cover this one, which ends a scan, so the scanner opens when this is over.
            focus.activate()
            var waited: TimeInterval = 0
            for delay in focus.retryDelays {
                try? await Task.sleep(for: .seconds(delay - waited))
                guard scan == ended else { return }
                waited = delay
                if !focus.isActive() { focus.activate() }
            }
            open(take)
        }
    }

    private func open(_ take: @escaping @MainActor (String) -> Void) {
        guard isWindowVisible else { return end() }
        step = .scanning(sawOther: false)
        let scan = ended
        camera.start { [weak self] frame in
            let reading = QRScanReader.read(frame)
            guard reading != .nothing else { return }
            Task { @MainActor in self?.saw(reading, in: scan, take) }
        } onFailure: { [weak self] in
            guard let self, scan == ended else { return }
            line = .failure
            end()
        }
    }

    private func saw(_ reading: QRScanReader.Reading, in scan: Int, _ take: @MainActor (String) -> Void) {
        guard scan == ended else { return }
        if case .link(let text) = reading {
            line = .empty
            end()
            take(text)
        } else if step != .scanning(sawOther: true) {
            step = .scanning(sawOther: true)
        }
    }

    static func openCameraSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera") else { return }
        NSWorkspace.shared.open(url)
    }
}
