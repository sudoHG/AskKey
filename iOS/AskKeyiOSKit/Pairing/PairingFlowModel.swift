import AskKeyDevices
import Foundation
import Observation

/// The responder's side of pairing (ADR 0013 → Pairing), from scanning the
/// Mac's QR code to the Mac's verified confirmation.
///
/// The code is shown only on the pairing screen, and only once the
/// messenger reports `showingCode`, which it does after a verified challenge
/// that matches the QR code and after CloudKit saved this iPhone's reveal.
/// The code never goes into a notification, a log or a test identifier.
///
/// A pairing link opened outside the scanner (#304, ADR 0013 → iPhone app)
/// shows a confirmation first, and only **Continue** does what a scan does.
/// The link's text is kept only in memory and out of `Stage`, so printing a
/// stage never reveals it.
@MainActor
@Observable
public final class PairingFlowModel: Identifiable {
    public enum Stage: Hashable, Sendable {
        case scanning
        /// A pairing link was opened: nothing is sent until **Continue**.
        case confirmingLink
        /// A pairing link that does not decode or has expired, with the
        /// scanner's explanation for it.
        case linkProblem(ScanProblem)
        /// The scanned code is being checked and the request created.
        case sending
        /// The request is sent; there is no code yet.
        case waitingForCode
        case code(PairingCodeDisplay)
        /// The Mac's verified confirmation arrived; the Mac is on the list.
        case paired(macName: String)
        case failed(PairingFailure)
    }

    public let id = UUID()
    public internal(set) var stage: Stage = .scanning
    public internal(set) var scanProblem: ScanProblem?
    public internal(set) var confirmProblem: ConfirmProblem?
    public internal(set) var isConfirming = false
    public internal(set) var camera: CameraAccess
    /// A pairing link was refused because this session is open; the screen
    /// says to finish or cancel this pairing first.
    public internal(set) var linkRefused = false
    /// Changes when a finished flow takes a new link, so the screen runs
    /// the polling loop again.
    public internal(set) var runGeneration = 0

    @ObservationIgnored private let messenger: DeviceMessenger
    /// The link waiting for **Continue**, in memory only.
    @ObservationIgnored private var linkText: String?
    @ObservationIgnored private var linkExpiry: Task<Void, Never>?
    @ObservationIgnored private let cameraAccess: any CameraAccessChecking
    @ObservationIgnored private let deviceName: String
    @ObservationIgnored private weak var host: AppModel?
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var permit: DeviceSendPermit?
    @ObservationIgnored private var joined = false
    /// The last refused text, so a code that stays in view is not handled again.
    @ObservationIgnored private var rejectedText: String?
    @ObservationIgnored private var finished = false

    /// How often the inbox is fetched while the pairing screen is open.
    static let pollInterval: TimeInterval = 1

    init(messenger: DeviceMessenger, camera: any CameraAccessChecking, deviceName: String, host: AppModel?) {
        self.messenger = messenger
        cameraAccess = camera
        self.camera = camera.access()
        self.deviceName = deviceName
        self.host = host
    }

    /// Whether closing the sheet would leave a session open; the sheet then
    /// offers only Cancel.
    public var isSessionOpen: Bool {
        switch stage {
        case .sending, .waitingForCode, .code: return true
        case .scanning, .confirmingLink, .linkProblem, .paired, .failed: return false
        }
    }

    // MARK: Scanning

    /// Asks for camera access the first time the scanner opens.
    public func prepareCamera() async {
        camera = cameraAccess.access()
        guard camera == .notDetermined else { return }
        _ = await cameraAccess.requestAccess()
        camera = cameraAccess.access()
    }

    /// A QR code was read. Anything but a current Ask Key pairing code is
    /// refused with its own message, and the scanner keeps running. The
    /// scanner already shows the instruction, so a pairing link read here
    /// needs no confirmation (#304).
    public func handleScanned(_ text: String) async {
        guard stage == .scanning, !finished, text != rejectedText else { return }
        await send(text) { problem in
            self.stage = .scanning
            self.rejectedText = text
            self.scanProblem = problem
        }
    }

    public func dismissScanProblem() {
        scanProblem = nil
        rejectedText = nil
    }

    /// Checks the code and sends the pairing request, as a scan does; a
    /// refused code goes to `refused` with its explanation.
    private func send(_ text: String, refused: (ScanProblem) -> Void) async {
        let attempt = UUID()
        self.attempt = attempt
        stage = .sending
        scanProblem = nil
        do {
            guard let host else { throw DeviceTransportError.notAuthenticated }
            if !host.accountChecked || host.accountNotice != nil { await host.refreshAccount() }
            guard !finished, self.attempt == attempt else { return }
            guard host.accountChecked, host.accountNotice == nil, host.services?.messenger === messenger else {
                throw DeviceTransportError.notAuthenticated
            }
            let permit = try messenger.upgradeAccess.permit()
            self.permit = permit
            try await messenger.joinPairing(scannedText: text, displayName: deviceName, attempt: attempt, permit: permit)
            guard self.attempt == attempt, !finished else { return }
            joined = true
            stage = .waitingForCode
            await refresh()
        } catch {
            guard self.attempt == attempt, !finished else { return }
            if permit?.isValid == false { return abandonForAccountChange() }
            if error as? DeviceIdentityError == .unusable {
                stage = .scanning
                host?.identityBecameUnusable()
                return
            }
            let problem = ScanProblem(error)
            if problem == .failed { AppLog.failure("Starting pairing", error) }
            refused(problem)
        }
    }

    // MARK: Pairing links

    /// A pairing link that decoded and has not expired (#304): the
    /// confirmation, in place of the scanner, a confirmation or a finished
    /// pairing's result. Never while a session is open.
    func showLink(_ text: String, until deadline: Date, clock: any DeviceClock) {
        guard !isSessionOpen else { return refuseLink() }
        startOver()
        linkText = text
        stage = .confirmingLink
        linkExpiry = Task { [weak self] in
            do {
                while clock.now() < deadline { try await clock.sleep(until: deadline) }
            } catch { return }
            guard !Task.isCancelled else { return }
            self?.showLinkProblem(.expired)
        }
    }

    private func clearLink() {
        linkExpiry?.cancel()
        linkExpiry = nil
        linkText = nil
    }

    deinit { linkExpiry?.cancel() }

    /// A pairing link that does not decode or has expired: the scanner's
    /// explanation, without turning the camera on.
    func showLinkProblem(_ problem: ScanProblem) {
        guard !isSessionOpen else { return refuseLink() }
        startOver()
        stage = .linkProblem(problem)
    }

    /// A link opened while this session is open changes nothing; the screen
    /// says to finish or cancel this pairing first.
    func refuseLink() {
        linkRefused = true
    }

    public func dismissLinkRefusal() {
        linkRefused = false
    }

    /// Whether the confirmation already shows this link, which arrives
    /// twice when the system delivers it both as a URL and as an activity.
    func showsLink(_ text: String) -> Bool {
        linkText == text
    }

    /// **Continue**: exactly what a scan does with the link, including the
    /// expiry check. A refused code shows its explanation.
    public func continueWithLink() async {
        guard stage == .confirmingLink, let text = linkText, !finished else { return }
        clearLink()
        await send(text) { problem in self.stage = .linkProblem(problem) }
    }

    /// Clears what an earlier scan, link or ended session left. A finished
    /// flow's polling loop has stopped, so the screen starts it again.
    private func startOver() {
        if finished { runGeneration += 1 }
        finished = false
        joined = false
        clearLink()
        rejectedText = nil
        scanProblem = nil
        confirmProblem = nil
        isConfirming = false
        linkRefused = false
    }

    // MARK: Session

    /// Fetches the inbox about once a second while the screen is open; the
    /// messenger's timers withdraw a request that got no challenge within 60
    /// seconds and end the session at its expiry.
    public func run() async {
        while !Task.isCancelled, !finished {
            if joined { await refresh() }
            try? await Task.sleep(nanoseconds: UInt64(Self.pollInterval * 1_000_000_000))
        }
    }

    /// One fetch, then the screen follows the session's phase.
    func refresh() async {
        guard joined, !finished else { return }
        if let host {
            await host.processInbox()
        } else {
            _ = try? await messenger.poll()
        }
        // The timers also run when no fetch could, for example while iCloud
        // is unavailable, so a request without a challenge is still withdrawn.
        try? await messenger.advanceTimers()
        await followPhase()
    }

    private func followPhase() async {
        guard joined, !finished else { return }
        let phase = await messenger.pairingPhase
        guard permit?.isValid == true else { return abandonForAccountChange() }
        switch phase {
        case nil, .waitingForChallenge?:
            stage = .waitingForCode
        case .showingCode(let code, let peer, let confirmed)?:
            stage = .code(PairingCodeDisplay(digits: code.formatted, macName: peer.displayName, confirmed: confirmed))
        case .paired(let peer, _)?:
            finished = true
            stage = .paired(macName: peer.displayName)
            host?.pairingSucceeded(with: peer.deviceID)
        case .ended(let reason)?:
            end(reason)
        default:
            // Initiator phases never occur on the responder.
            break
        }
    }

    private func end(_ reason: PairingEndReason) {
        finished = true
        switch reason {
        case .identityUnusable:
            host?.identityBecameUnusable()
        case .cancelled:
            // This side cancelled; the sheet is closing.
            break
        default:
            stage = .failed(PairingFailure(reason))
        }
    }

    /// Signs the confirmation with the approval key, which asks for Face ID
    /// or Touch ID every time with no passcode button. This Face ID is also
    /// the consent to approve the Mac's agent requests (ADR 0014, #336), so
    /// its reason names the Mac and approval. A cancelled or failed prompt
    /// sends nothing; the person can confirm again.
    public func confirm() async {
        guard case .code(let display) = stage, !display.confirmed, !isConfirming, !finished else { return }
        isConfirming = true
        confirmProblem = nil
        defer { isConfirming = false }
        let reason = String(localized: "pairing.confirm.reason \(display.macName)", bundle: .kit)
        // The Face ID prompt makes the app inactive; the privacy cover stays off for it.
        host?.isAuthenticating = true
        defer { host?.isAuthenticating = false }
        do {
            try await messenger.confirmPairing(approvalReason: reason)
        } catch let error as DeviceIdentityError {
            switch error {
            case .authenticationCancelled: confirmProblem = .cancelled
            case .authenticationFailed: confirmProblem = .failed
            case .authenticationUnavailable: confirmProblem = .unavailable
            case .unusable, .secureEnclaveUnavailable, .keyCreationFailed:
                finished = true
                host?.identityBecameUnusable()
                return
            }
        } catch {
            // The session moved on (it ended, or this side already
            // confirmed); the phase below shows where it stands.
        }
        await followPhase()
    }

    /// Cancel: ends the session and tells the Mac, by a withdrawal when no
    /// challenge has arrived. It changes nothing once the Mac is on the list.
    func abandonForAccountChange() {
        guard !finished else { return }
        clearLink()
        stage = .failed(.ended)
        finished = true
        if let attempt { Task { await messenger.abandonPairingForAccountChange(attempt: attempt) } }
        attempt = nil
    }

    func cancelIfOpen() async {
        guard !finished else { return }
        clearLink()
        finished = true
        if let attempt { await messenger.cancelPairingAttempt(attempt) }
        attempt = nil
    }
}

/// What the pairing screen shows. Like `PairingCode`, its description and
/// mirror are redacted, so printing a stage never reveals the code.
public struct PairingCodeDisplay: Hashable, Sendable, CustomStringConvertible, CustomDebugStringConvertible,
                                  CustomReflectable {
    /// Two groups of three digits, `123 456`.
    public let digits: String
    public let macName: String
    /// This iPhone confirmed; the code stays until the Mac confirms too.
    public let confirmed: Bool

    public init(digits: String, macName: String, confirmed: Bool) {
        self.digits = digits
        self.macName = macName
        self.confirmed = confirmed
    }

    public var description: String { "PairingCodeDisplay(redacted, confirmed: \(confirmed))" }
    public var debugDescription: String { description }
    public var customMirror: Mirror { Mirror(self, children: [:]) }
}

public enum ScanProblem: Hashable, Sendable {
    /// Not an Ask Key pairing code at all.
    case notAPairingCode
    /// It starts like one but is damaged or from another version.
    case invalid
    case expired
    /// The code holds this iPhone's own keys or a paired device's.
    case keyConflict
    case deviceLimitReached
    case failed

    init(_ error: Error) {
        switch error {
        case PairingQRPayloadError.notAPairingCode: self = .notAPairingCode
        case PairingQRPayloadError.malformed: self = .invalid
        case PairingQRPayloadError.expired: self = .expired
        case DeviceMessengerError.keyConflict: self = .keyConflict
        case DeviceMessengerError.deviceLimitReached: self = .deviceLimitReached
        default: self = .failed
        }
    }
}

public enum ConfirmProblem: Hashable, Sendable {
    case cancelled
    case failed
    /// Face ID or Touch ID is off for Ask Key, or locked after failed attempts.
    case unavailable
}

public enum PairingFailure: Hashable, Sendable {
    /// No challenge within 60 seconds: the request was withdrawn. The person
    /// cancels on the Mac and enters no code there.
    case noChallenge
    case cancelledByMac
    case expired
    case conflictingChallenge
    case deviceLimitReached
    case keyConflict
    case ended

    init(_ reason: PairingEndReason) {
        switch reason {
        case .noChallenge: self = .noChallenge
        case .cancelledByPeer, .undoneByPeer: self = .cancelledByMac
        case .expired: self = .expired
        case .conflictingChallenge: self = .conflictingChallenge
        case .deviceLimitReached: self = .deviceLimitReached
        case .keyConflict: self = .keyConflict
        default: self = .ended
        }
    }
}
