import AskKeyDevices
import Foundation

/// Pairing links (#304, ADR 0013 → iPhone app): the Mac's QR code is
/// `https://askkey.sudohg.com/pair#…`, which the iPhone Camera, Safari or
/// Messages hand to the app as a universal link. A link never pairs by
/// itself: it shows a confirmation in the pairing sheet, and only
/// **Continue** does what a scan does. The link and its payload stay in
/// memory and never go into a log, a notification or an accessibility value.
extension AppModel {
    /// After a request's page was closed for a link, the link shows when
    /// the sheet's dismissal ends, or after this long at the latest.
    static let linkPresentationFallback: TimeInterval = 1

    /// A link from `onOpenURL` or a browsing-web user activity. Until the
    /// app is set up (launching, the welcome screen, the unusable-identity
    /// screen and its reset) only the latest link is kept, in memory.
    public func openPairingLink(_ url: URL) {
        let text = url.absoluteString
        if pairing?.showsLink(text) == true { return }
        heldPairingLink = text
        presentHeldPairingLink()
    }

    /// Shows the held link once nothing stands in its way. A pairing session
    /// that is open refuses it; a running Face ID prompt is waited out; an
    /// open request's page is closed first (the request stays in Requests).
    func presentHeldPairingLink() {
        guard let text = heldPairingLink, stage == .ready, let services else { return }
        if let flow = pairing, flow.isSessionOpen {
            heldPairingLink = nil
            flow.refuseLink()
            return
        }
        guard !isAuthenticating else { return }
        if openedRequest != nil {
            openedRequest = nil
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(Self.linkPresentationFallback * 1_000_000_000))
                self?.presentHeldPairingLink()
            }
            return
        }
        heldPairingLink = nil
        let flow = pairing ?? PairingFlowModel(messenger: services.messenger, camera: environment.camera,
                                               deviceName: environment.deviceName(), host: self)
        if let problem = linkProblem(text) {
            flow.showLinkProblem(problem)
        } else {
            flow.showLink(text)
        }
        if pairing == nil { pairing = flow }
    }

    /// The request's page finished closing; a link that waited for it shows now.
    public func requestPageDismissed() {
        presentHeldPairingLink()
    }

    /// What the scanner would say about this text now, or nil for a
    /// current pairing link. **Continue** checks the expiry again.
    private func linkProblem(_ text: String) -> ScanProblem? {
        do {
            let qr = try PairingQRPayload(text: text)
            return environment.clock.now() < qr.qrExpiry ? nil : .expired
        } catch {
            return ScanProblem(error)
        }
    }
}
