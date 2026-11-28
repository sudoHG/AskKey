import AskKeyDevices
import Foundation

/// What the pairing sheet shows for one coordinator state (ADR 0013 →
/// Pairing). The state carries no code, so neither does anything here:
/// the sheet never shows the Mac's code. Before the person confirms on the
/// Mac, nothing says whether the iPhone has confirmed. Pairing an iPhone
/// makes it an approver (ADR 0014, #336), so the sheet says so before the
/// QR code and again before the system authentication that confirms it.
/// The QR code is a pairing link that the iPhone Camera opens, and an
/// expired one offers **New QR Code** (#304). Each step says one short
/// sentence (the maintainer's cut, #304).
struct PairingSheetPresentation: Equatable {
    enum Stage: Equatable {
        case preparing
        /// The QR code until `expiresAt`; after it, the expired QR code.
        case qrCode(text: String, expiresAt: Date)
        /// The QR code expired before a request was frozen, and its session
        /// has ended too: still the expired QR code with **New QR Code**.
        case qrCodeExpired
        case waitingForIPhone
        /// The six-digit field. `accepted` once the code matched: the field
        /// takes no further entry and **Confirm** asks for system authentication.
        case codeEntry(accepted: Bool)
        case waitingForIPhoneConfirmation
        case paired
        case ended(canPairAgain: Bool)
        case failed
    }

    let stage: Stage
    let title: String
    let message: String?
    /// The device that scanned the QR code, as it describes itself.
    let peer: PairingPeer?
    /// The result of the person's last action, shown under the field.
    let feedback: String?
    /// A wrong or malformed entry, or a cancelled or failed authentication.
    let feedbackIsWarning: Bool

    init(state: PairingSheetState, feedback: PairingFeedback?, isAuthenticating: Bool) {
        var peer: PairingPeer?
        var feedbackText: String?
        var feedbackIsWarning = true
        let stage: Stage
        let title: String
        var message: String?
        switch state {
        case .preparing:
            stage = .preparing
            title = appLocalized("Scan with Your iPhone")
            message = appLocalized("Preparing…")
        case .showingQRCode(let text, let expiresAt):
            stage = .qrCode(text: text, expiresAt: expiresAt)
            title = appLocalized("Scan with Your iPhone")
            message = Self.cameraInstruction
        case .qrCodeExpired:
            stage = .qrCodeExpired
            title = appLocalized("Scan with Your iPhone")
            message = Self.cameraInstruction
        case .waitingForIPhone(let waitingPeer, _):
            stage = .waitingForIPhone
            peer = waitingPeer
            title = appLocalized("Waiting for the iPhone")
            message = Self.waitingInstruction
        case .enteringCode(let enteringPeer, _):
            stage = .codeEntry(accepted: false)
            peer = enteringPeer
            title = appLocalized("Enter the Pairing Code")
            message = Self.codeInstruction
            feedbackText = Self.entryFeedback(feedback)
        case .codeAccepted(let acceptedPeer):
            stage = .codeEntry(accepted: true)
            peer = acceptedPeer
            title = appLocalized("Confirm Pairing")
            message = Self.becomesApprover(acceptedPeer)
                ? appLocalizedFormat("Once confirmed, “%@” can approve this Mac's agent requests.", acceptedPeer.displayName)
                : appLocalized("Confirm to finish pairing.")
            if isAuthenticating {
                feedbackText = appLocalized("Waiting for system authentication…")
                feedbackIsWarning = false
            } else {
                feedbackText = Self.authenticationFeedback(feedback)
            }
        case .waitingForIPhoneConfirmation(let confirmingPeer):
            stage = .waitingForIPhoneConfirmation
            peer = confirmingPeer
            title = appLocalized("Confirm on the iPhone")
            message = appLocalized("Tap Confirm Pairing on the iPhone to finish.")
        case .paired(let pairedPeer):
            stage = .paired
            title = appLocalized("Paired")
            message = Self.becomesApprover(pairedPeer)
                ? appLocalizedFormat("“%@” can now approve this Mac's agent requests.", pairedPeer.displayName)
                : appLocalizedFormat("This Mac and “%@” are paired.", pairedPeer.displayName)
        case .ended(let reason):
            stage = .ended(canPairAgain: reason != .identityUnusable && reason != .deviceLimitReached)
            title = appLocalized("Pairing Ended")
            message = Self.endMessage(reason)
        case .failed(let failure):
            stage = .failed
            title = appLocalized("Pairing Couldn't Start")
            message = Self.startFailureMessage(failure)
        }
        self.stage = stage
        self.title = title
        self.message = message
        self.peer = peer
        self.feedback = feedbackText
        self.feedbackIsWarning = feedbackIsWarning
    }

    /// Before the QR code, and while it is expired: the iPhone will approve
    /// this Mac's agent requests (ADR 0014 → Mac App, #336).
    var showsApprovalStatement: Bool {
        switch stage {
        case .preparing, .qrCode, .qrCodeExpired: return true
        default: return false
        }
    }

    /// The QR code is a pairing link (ADR 0013 → Pairing, step 1, #304):
    /// the iPhone Camera opens it in Ask Key or, without the app, on a page
    /// that leads to installing it, so the sheet shows no install link.
    static var cameraInstruction: String {
        appLocalized("Scan with the iPhone Camera. If Ask Key isn't installed, scanning leads you to install it.")
    }

    /// In place of an expired QR code, above **New QR Code**.
    static var expiredQRCode: String {
        appLocalized("QR code expired.")
    }

    /// Before the QR code, and while it is expired.
    static var approvalStatement: String {
        appLocalized("Once paired, this iPhone can approve agent requests.")
    }

    /// While the Mac waits for the iPhone's verified reveal (ADR 0013 →
    /// Pairing, step 4).
    static var waitingInstruction: String {
        appLocalized("If the iPhone has shown a code for over 10 seconds, cancel and pair again.")
    }

    /// A pairing with a device whose card says iOS adds it with the approval
    /// flag; the platform is what the device declares (ADR 0014 → Approvers).
    static func becomesApprover(_ peer: PairingPeer) -> Bool {
        peer.platform == .iOS
    }

    /// Only the iPhone's own pairing screen shows the code (ADR 0013 →
    /// Pairing, step 5); Ask Key never sends it in a notification or a message.
    static var codeInstruction: String {
        appLocalized("Enter only the code shown in Ask Key on the iPhone.")
    }

    /// "iPhone (not verified)": the platform is what the device says about itself.
    static func peerPlatform(_ peer: PairingPeer) -> String {
        appLocalizedFormat("%@ (not verified)", DevicesPresentation.platformName(peer.platform))
    }

    static func entryFeedback(_ feedback: PairingFeedback?) -> String? {
        switch feedback {
        case .invalidCodeFormat:
            return appLocalized("Enter the six half-width digits shown on the iPhone.")
        case .wrongCode(let remaining):
            return AppLanguage.localizedCount("That code doesn't match. %lld attempts left.",
                                              oneKey: "That code doesn't match. %lld attempt left.",
                                              count: remaining, language: AppLanguage.current)
        case .authenticationCancelled, .authenticationFailed, nil:
            return nil
        }
    }

    static func authenticationFeedback(_ feedback: PairingFeedback?) -> String? {
        switch feedback {
        case .authenticationCancelled:
            return appLocalized("System authentication was cancelled; you can confirm again.")
        case .authenticationFailed:
            return appLocalized("System authentication didn't succeed; you can confirm again.")
        case .invalidCodeFormat, .wrongCode, nil:
            return nil
        }
    }

    static func endMessage(_ reason: PairingEndReason) -> String {
        switch reason {
        case .cancelled:
            return appLocalized("Pairing was cancelled.")
        case .codeMismatch:
            return appLocalized("The code didn't match three times, so pairing ended.")
        case .commitmentMismatch, .conflictingChallenge:
            return appLocalized("The iPhone's answer didn't match, so pairing ended.")
        case .cancelledByPeer, .noChallenge:
            return appLocalized("Pairing was cancelled on the iPhone.")
        case .undoneByPeer:
            return appLocalized("The iPhone undid this pairing, so the device was removed.")
        case .secondRequest:
            return appLocalized("Another device also scanned this QR code, so pairing ended.")
        case .expired:
            return appLocalized("The pairing session expired.")
        case .deviceLimitReached:
            return appLocalized("8 devices are already paired; remove one to pair another.")
        case .keyConflict:
            return appLocalized("This device's keys conflict with a paired device.")
        case .peerRemoved:
            return appLocalized("The device was removed while pairing, so pairing ended.")
        case .identityUnusable:
            return appLocalized("This Mac's device keys no longer work; reset the device identity in Settings.")
        }
    }

    static func startFailureMessage(_ failure: PairingStartFailure) -> String {
        switch failure {
        case .managementRequired:
            return appLocalized("Unlock credential management to pair a device.")
        case .secureEnclaveUnavailable:
            return appLocalized("This Mac has no Secure Enclave, so it can't keep device keys safe and can't pair.")
        case .accountUnavailable(let status):
            return DevicesPresentation.accountMessage(status)
                ?? appLocalized("Ask Key can't reach iCloud right now; check the connection.")
        case .iCloudUnavailable:
            return appLocalized("Ask Key couldn't prepare its iCloud inbox; check the connection and try again.")
        case .identityUnusable:
            return appLocalized("This Mac's device keys no longer work; reset the device identity, then pair again.")
        case .storageUnavailable:
            return appLocalized("Ask Key couldn't read or save this Mac's device keys; try again.")
        case .keyCreationFailed:
            return appLocalized("The Secure Enclave didn't create the keys; try again.")
        }
    }
}
