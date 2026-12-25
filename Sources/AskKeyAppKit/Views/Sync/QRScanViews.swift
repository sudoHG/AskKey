import AppKit
import SwiftUI

/// The step with the link's field. The camera's picture takes the place of the field while a scan runs.
struct QRScanStep<Field: View>: View {
    let scanner: QRScanner
    @ViewBuilder let field: Field

    var body: some View {
        ZStack {
            if scanner.isScanning { QRScanPicture(scanner: scanner) } else { field }
        }
        .background(QRScanWindowReader(scanner: scanner))
        .onAppear(perform: scanner.lookForCamera)
        .onDisappear(perform: scanner.end)
    }
}

/// **Scan QR Code…**, or **Back** while a scan runs.
struct QRScanButton: View {
    let scanner: QRScanner
    let take: @MainActor (String) -> Void

    var body: some View {
        if scanner.isScanning {
            SyncSheetButton(title: "Back", identifier: "back", role: .plain, action: scanner.end)
        } else {
            SyncSheetButton(title: "Scan QR Code…", identifier: "scan", role: .plain) { scanner.begin(take) }
                .disabled(!scanner.canBegin)
        }
    }
}

private struct QRScanPicture: View {
    let scanner: QRScanner

    var body: some View {
        // Black until the camera has its first frame.
        Color.black
            .overlay { Camera(scanner: scanner) }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(.rect(cornerRadius: Theme.Radius.control))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.control).stroke(Theme.separator))
            .accessibilityHidden(true)
    }

    private struct Camera: NSViewRepresentable {
        let scanner: QRScanner

        func makeNSView(context: Context) -> NSView { scanner.makePicture() }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}

/// Tells the scanner whether anything of the sheet's window can be seen.
private struct QRScanWindowReader: NSViewRepresentable {
    let scanner: QRScanner

    func makeNSView(context: Context) -> Reader { Reader(scanner: scanner) }
    func updateNSView(_ view: Reader, context: Context) {}

    final class Reader: NSView {
        private let scanner: QRScanner

        init(scanner: QRScanner) {
            self.scanner = scanner
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                NotificationCenter.default.addObserver(self, selector: #selector(read), name: NSWindow.didChangeOcclusionStateNotification,
                                                       object: window)
            }
            read()
        }

        @objc private func read() {
            scanner.windowChanged(isVisible: window?.occlusionState.contains(.visible) == true)
        }
    }
}
