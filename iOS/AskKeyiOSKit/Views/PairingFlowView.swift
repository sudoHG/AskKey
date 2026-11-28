import SwiftUI
import UIKit

/// The pairing sheet: scanner or a pairing link's confirmation, pairing
/// code, and the outcome. Every screen uses `PairingScreen`: its content
/// centered, its actions at the bottom (#304).
struct PairingFlowView: View {
    let model: PairingFlowModel
    let onClose: () -> Void

    var body: some View {
        content
            .tabScaffold()
            .interactiveDismissDisabled(model.isSessionOpen)
            .task(id: model.stage == .scanning) {
                // The camera is asked for only when the scanner shows, not for a link.
                if model.stage == .scanning { await model.prepareCamera() }
            }
            .task(id: model.runGeneration) { await model.run() }
    }

    @ViewBuilder private var content: some View {
        switch model.stage {
        case .scanning, .sending:
            ScannerContent(camera: model.camera, problem: model.scanProblem, isSending: model.stage == .sending,
                           onDismissProblem: model.dismissScanProblem, onCancel: onClose,
                           linkRefused: model.linkRefused, onDismissLinkRefusal: model.dismissLinkRefusal) {
                QRScannerView { text in Task { await model.handleScanned(text) } }
            }
        case .confirmingLink:
            PairingLinkContent(onContinue: { Task { await model.continueWithLink() } }, onCancel: onClose)
        case .linkProblem(let problem):
            PairingLinkProblemContent(problem: problem, onDone: onClose)
        case .waitingForCode:
            PairingCodeContent(display: nil, isConfirming: false, problem: nil, onConfirm: {}, onCancel: onClose,
                               linkRefused: model.linkRefused, onDismissLinkRefusal: model.dismissLinkRefusal)
        case .code(let display):
            PairingCodeContent(display: display, isConfirming: model.isConfirming, problem: model.confirmProblem,
                               onConfirm: { Task { await model.confirm() } }, onCancel: onClose,
                               linkRefused: model.linkRefused, onDismissLinkRefusal: model.dismissLinkRefusal)
        case .paired(let name):
            PairingResultContent(outcome: .paired(macName: name), onDone: onClose)
        case .failed(let failure):
            PairingResultContent(outcome: .failed(failure), onDone: onClose)
        }
    }
}

/// The QR scanner: the title, the one-line instruction to scan only the QR
/// code shown on your own Mac, and the camera, centered above Cancel. A
/// refused code replaces them with its symbol, title and line, and **Scan
/// Again**.
struct ScannerContent<Preview: View>: View {
    let camera: CameraAccess
    let problem: ScanProblem?
    let isSending: Bool
    let onDismissProblem: () -> Void
    let onCancel: () -> Void
    /// A pairing link arrived while this pairing's request is being sent (#304).
    var linkRefused = false
    var onDismissLinkRefusal: () -> Void = {}
    @ViewBuilder var preview: Preview

    var body: some View {
        PairingScreen {
            if linkRefused { LinkRefusedNotice(onDismiss: onDismissLinkRefusal) }
        } center: {
            if let problem {
                PairingProblemMessage(problem: problem)
            } else {
                VStack(spacing: 10) {
                    Text("scanner.title", bundle: .kit)
                        .font(.title.bold())
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    Text("scanner.instruction", bundle: .kit)
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                        .overlay { cameraArea }
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.top, 14)
                }
            }
        } actions: {
            if problem != nil {
                PairingButton(title: "scanner.scanAgain", action: onDismissProblem)
            }
            PairingButton(title: "common.cancel", kind: .neutral, action: onCancel)
        }
    }

    @ViewBuilder private var cameraArea: some View {
        if camera == .authorized, !isSending {
            preview
        } else {
            ZStack {
                Color.black.opacity(0.85)
                VStack(spacing: 12) {
                    Image(systemName: isSending ? "hourglass" : "camera.fill")
                        .font(.system(size: 40))
                    Text(cameraMessage, bundle: .kit)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    if camera == .denied, !isSending {
                        Button {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        } label: {
                            Text("scanner.openSettings", bundle: .kit).font(.callout.bold())
                        }
                    }
                }
                .foregroundStyle(.white)
                .padding(24)
            }
        }
    }

    private var cameraMessage: LocalizedStringKey {
        if isSending { return "scanner.sending" }
        switch camera {
        case .authorized, .notDetermined: return "scanner.camera.notDetermined"
        case .denied: return "scanner.camera.denied"
        case .restricted: return "scanner.camera.restricted"
        case .unavailable: return "scanner.camera.unavailable"
        }
    }
}

/// The pairing code to enter on the Mac, centered with the instruction and
/// the one-line approval statement under it (ADR 0014, #336; shortened in
/// #304), above **Confirm Pairing** and **Cancel Pairing**. Before the
/// challenge and the reveal it says there is no code yet and not to enter
/// one on the Mac. Ask Key never sends the code in a notification or a message.
struct PairingCodeContent: View {
    let display: PairingCodeDisplay?
    let isConfirming: Bool
    let problem: ConfirmProblem?
    let onConfirm: () -> Void
    let onCancel: () -> Void
    /// A pairing link arrived while this pairing is open (#304).
    var linkRefused = false
    var onDismissLinkRefusal: () -> Void = {}

    var body: some View {
        PairingScreen {
            if linkRefused { LinkRefusedNotice(onDismiss: onDismissLinkRefusal) }
        } center: {
            if let display {
                code(display)
            } else {
                PairingMessage(symbol: "hourglass", tint: Color(uiColor: .systemGray),
                               title: Text("pairing.noCode.title", bundle: .kit),
                               detail: Text("pairing.noCode.detail", bundle: .kit))
            }
        } actions: {
            if let display, !display.confirmed {
                PairingButton(title: "pairing.confirm", action: onConfirm)
                    .disabled(isConfirming)
            }
            PairingButton(title: "pairing.cancel", kind: .destructive, action: onCancel)
        }
    }

    private func code(_ display: PairingCodeDisplay) -> some View {
        VStack(spacing: 16) {
            Text("pairing.title", bundle: .kit)
                .font(.title.bold())
                .accessibilityAddTraits(.isHeader)
            // The code is display text only: no identifier, never logged.
            Text(verbatim: display.digits)
                .font(.system(size: 60, weight: .semibold, design: .rounded).monospacedDigit())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 18)
                .background(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground)))
            Text("pairing.code.instruction \(display.macName)", bundle: .kit)
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if display.confirmed {
                Label { Text("pairing.confirmed", bundle: .kit) } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
                .font(.callout)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("pairing.approval", bundle: .kit)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if let problem {
                    Label { Text(Self.explanation(problem), bundle: .kit) } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    static func explanation(_ problem: ConfirmProblem) -> LocalizedStringKey {
        switch problem {
        case .cancelled: return "pairing.confirm.cancelled"
        case .failed: return "pairing.confirm.failed"
        case .unavailable: return "pairing.confirm.unavailable"
        }
    }
}

/// Paired or failed, in the request outcome page's look (#347): a green
/// check or a red cross, the title and one line, above **Done**.
struct PairingResultContent: View {
    enum Outcome: Hashable {
        case paired(macName: String)
        case failed(PairingFailure)
    }

    let outcome: Outcome
    let onDone: () -> Void

    var body: some View {
        PairingScreen {
            switch outcome {
            case .paired(let name):
                PairingMessage(symbol: "checkmark.circle.fill", tint: .green,
                               title: Text("pairing.paired.title", bundle: .kit),
                               detail: Text("pairing.paired.detail \(name)", bundle: .kit))
            case .failed(let failure):
                PairingMessage(symbol: "xmark.circle.fill", tint: .red,
                               title: Text("pairing.failed.title", bundle: .kit),
                               detail: Text(Self.explanation(failure), bundle: .kit))
            }
        } actions: {
            PairingButton(title: "common.done", kind: .neutral, action: onDone)
        }
    }

    static func explanation(_ failure: PairingFailure) -> LocalizedStringKey {
        switch failure {
        case .noChallenge: return "pairing.failed.noChallenge"
        case .cancelledByMac: return "pairing.failed.cancelledByMac"
        case .expired: return "pairing.failed.expired"
        case .conflictingChallenge: return "pairing.failed.conflictingChallenge"
        case .deviceLimitReached: return "pairing.failed.deviceLimitReached"
        case .keyConflict: return "pairing.failed.keyConflict"
        case .ended: return "pairing.failed.ended"
        }
    }
}

/// A pairing link opened outside the scanner (#304, ADR 0013 → iPhone app):
/// the scanner's one-line instruction, and nothing is sent before
/// **Continue**. The link appears nowhere on the screen or in its
/// accessibility values.
struct PairingLinkContent: View {
    let onContinue: () -> Void
    let onCancel: () -> Void

    var body: some View {
        PairingScreen {
            PairingMessage(symbol: "laptopcomputer.and.iphone", tint: .accentColor,
                           title: Text("pairing.link.title", bundle: .kit),
                           detail: Text("scanner.instruction", bundle: .kit))
        } actions: {
            PairingButton(title: "pairing.link.continue", action: onContinue)
            PairingButton(title: "common.cancel", kind: .neutral, action: onCancel)
        }
    }
}

/// A pairing link that does not decode or has expired, in one line; the
/// camera stays off.
struct PairingLinkProblemContent: View {
    let problem: ScanProblem
    let onDone: () -> Void

    var body: some View {
        PairingScreen {
            PairingProblemMessage(problem: problem)
        } actions: {
            PairingButton(title: "common.done", kind: .neutral, action: onDone)
        }
    }
}
