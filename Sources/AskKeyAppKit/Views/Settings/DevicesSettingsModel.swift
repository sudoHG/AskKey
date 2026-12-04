import Accelerate
import AppKit
import AskKeyDevices
import CoreImage.CIFilterBuiltins

/// What Settings → Devices keeps between redraws: the code the person is
/// typing, an inline rename and the open confirmations. Pairing, the list
/// and every rule about them belong to the coordinator; this model only
/// forwards the person's actions. It never holds or derives the Mac's
/// pairing code, and logs nothing.
@Observable
@MainActor
final class DevicesSettingsModel {
    let coordinator: DeviceCoordinator
    /// What the person typed into the code field. It is cleared once the
    /// code is accepted, so the field never shows a matching code.
    var codeEntry = ""
    var renameDraft = ""
    private(set) var renaming: DeviceID?
    private(set) var removalCandidate: DeviceID?
    private(set) var confirmingReset = false
    /// A code check or a confirmation is running; **Confirm** waits for it,
    /// so a double click can't count one entry twice.
    private(set) var isSubmitting = false
    /// **Pair Again** or **New QR Code** is replacing the session; the sheet
    /// stays open meanwhile.
    private(set) var isRestarting = false

    @ObservationIgnored private var qrCache: (text: String, image: NSImage)?

    init(coordinator: DeviceCoordinator) {
        self.coordinator = coordinator
    }

    /// Builds without CloudKit (Debug, E2E and Local builds without a
    /// provisioning profile) have no Devices section.
    var isSectionVisible: Bool { coordinator.availability != .notConfigured }

    var notice: DevicesPresentation.Notice {
        DevicesPresentation.sectionNotice(availability: availability, account: coordinator.account,
                                          deviceCount: coordinator.devices.count,
                                          storageFailureMessage: coordinator.storageFailureMessage)
    }

    var canPair: Bool {
        DevicesPresentation.canPair(availability: availability, account: coordinator.account,
                                    deviceCount: coordinator.devices.count, isPairing: coordinator.pairing != nil)
    }

    /// The coordinator's availability, except that a Mac without a Secure
    /// Enclave says so before the first attempt, not only after it.
    private var availability: DeviceServicesAvailability {
        let missingEnclave = coordinator.environment.backend?.isSecureEnclaveAvailable == false
        if coordinator.availability == .ready, !coordinator.hasIdentity, missingEnclave { return .secureEnclaveUnavailable }
        return coordinator.availability
    }

    var offersReset: Bool { DevicesPresentation.offersReset(coordinator.availability) }

    // MARK: Pairing sheet

    var isSheetPresented: Bool { coordinator.pairing != nil || isRestarting }

    var sheet: PairingSheetPresentation? {
        coordinator.pairing.map {
            PairingSheetPresentation(state: $0, feedback: coordinator.pairingFeedback,
                                     isAuthenticating: coordinator.isAuthenticatingPairing)
        }
    }

    /// Whether **Confirm** does something now: check a typed entry, or ask
    /// for system authentication again for an accepted code.
    var canConfirm: Bool {
        guard !isSubmitting else { return false }
        switch coordinator.pairing {
        case .enteringCode: return !codeEntry.isEmpty
        case .codeAccepted: return !coordinator.isAuthenticatingPairing
        default: return false
        }
    }

    /// The section appeared. The model outlives each visit to Settings, so
    /// a rename or confirmation left open on an earlier visit is closed.
    func sectionOpened() async {
        cancelRename()
        removalCandidate = nil
        confirmingReset = false
        await coordinator.devicesOpened()
    }

    func pairDevice() async {
        guard canPair else { return }
        codeEntry = ""
        await coordinator.startPairing()
    }

    /// **Confirm**: checks the typed code; a wrong or malformed entry asks
    /// for nothing. An accepted code asks for system authentication at once;
    /// after a cancelled or failed prompt, **Confirm** asks again without a
    /// new entry.
    func confirm() async {
        guard canConfirm else { return }
        isSubmitting = true
        defer { isSubmitting = false }
        if case .enteringCode = coordinator.pairing {
            await coordinator.enterPairingCode(codeEntry)
            switch coordinator.pairing {
            case .enteringCode:
                if case .wrongCode = coordinator.pairingFeedback { codeEntry = "" }
                return
            case .codeAccepted:
                codeEntry = ""
            default:
                codeEntry = ""
                return
            }
        }
        guard case .codeAccepted = coordinator.pairing else { return }
        await coordinator.confirmPairing()
    }

    /// **Cancel**, **Done**, **Close** or closing the sheet. A session that has
    /// not added the device ends with nothing stored; an added one stays.
    func closeSheet() async {
        codeEntry = ""
        qrCache = nil
        await coordinator.cancelPairing()
    }

    /// **Pair Again** after a session ended, or **New QR Code** after its QR
    /// code expired before a request was frozen (#304): ends that session
    /// and starts a new one, with a new session ID, secret and QR code, in
    /// the same sheet. Starting it needs the management session, as
    /// **Pair a Device…** does.
    func pairAgain() async {
        guard !isRestarting else { return }
        isRestarting = true
        defer { isRestarting = false }
        codeEntry = ""
        qrCache = nil
        if coordinator.pairing?.isActive == true { await coordinator.cancelPairing() }
        guard DevicesPresentation.canPair(availability: availability, account: coordinator.account,
                                          deviceCount: coordinator.devices.count, isPairing: false) else {
            await coordinator.cancelPairing()
            return
        }
        await coordinator.startPairing()
    }

    /// The QR code image, drawn once per session with Core Image.
    func qrImage(for text: String) -> NSImage? {
        if let qrCache, qrCache.text == text { return qrCache.image }
        guard let image = Self.makeQRImage(text) else { return nil }
        qrCache = (text, image)
        return image
    }

    /// `blurSigma` blurs the bitmap itself, in pixels of the 8× image.
    static func makeQRImage(_ text: String, blurSigma: Double = 0) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let outputImage = filter.outputImage,
              let grid = outputImage.cgImage ?? CIContext(options: [.useSoftwareRenderer: true])
                .createCGImage(outputImage, from: outputImage.extent) else { return nil }
        let width = grid.width * 8, height = grid.height * 8
        let gray = CGColorSpaceCreateDeviceGray()
        func bitmap() -> CGContext? {
            CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                      space: gray, bitmapInfo: CGImageAlphaInfo.none.rawValue)
        }
        guard let raster = bitmap() else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        raster.setFillColor(gray: 1, alpha: 1)
        raster.fill(rect)
        raster.interpolationQuality = .none
        raster.draw(grid, in: rect)
        let output: CGContext
        if blurSigma > 0 {
            guard let blurred = bitmap() else { return nil }
            var src = vImage_Buffer(data: raster.data, height: vImagePixelCount(height), width: vImagePixelCount(width),
                                    rowBytes: raster.bytesPerRow)
            var dst = vImage_Buffer(data: blurred.data, height: src.height, width: src.width, rowBytes: blurred.bytesPerRow)
            // A triangular kernel of radius r has variance r² / 6.
            let diameter = UInt32(2 * Int((sqrt(6) * blurSigma).rounded()) + 1)
            guard vImageTentConvolve_Planar8(&src, &dst, nil, 0, 0, diameter, diameter, 0,
                                             vImage_Flags(kvImageEdgeExtend)) == kvImageNoError else { return nil }
            output = blurred
        } else {
            output = raster
        }
        guard let image = output.makeImage() else { return nil }
        return NSImage(cgImage: image, size: rect.size)
    }

    /// What an expired QR code's frame shows (#304): a QR code of text that
    /// carries nothing and is not a link, at a pairing link's density,
    /// blurred in the bitmap itself (almost two modules' worth) so that no camera
    /// reads it, however the sheet is drawn. The expired payload is never
    /// drawn again.
    static let expiredQRImage = makeQRImage(String(String(repeating: "Ask Key expired QR code. ", count: 8).prefix(171)),
                                            blurSigma: 14)

    // MARK: Rows

    var canSaveRename: Bool { !DeviceDisplayName.clean(renameDraft).isEmpty }

    func beginRename(_ row: PairedDeviceRow) {
        removalCandidate = nil
        renaming = row.id
        renameDraft = row.displayName
    }

    func cancelRename() {
        renaming = nil
        renameDraft = ""
    }

    func saveRename() async {
        guard canSaveRename, let id = renaming, let row = coordinator.devices.first(where: { $0.id == id }) else { return }
        let renamed = await coordinator.renameDevice(row, to: renameDraft)
        if renamed || coordinator.lastIssue == .deviceNotFound { cancelRename() }
    }

    /// A delivery check needs the device services and the account the
    /// devices were paired in.
    var canTestDelivery: Bool {
        coordinator.availability == .ready && coordinator.account == .available
    }

    func testDelivery(_ row: PairedDeviceRow) async {
        guard canTestDelivery else { return }
        await coordinator.sendDeliveryCheck(to: row.id)
    }

    /// **Remove** asks first; only the confirmation removes the device. For
    /// an iPhone it is how approval stops (ADR 0014 → Revocation).
    func requestRemoval(_ row: PairedDeviceRow) {
        cancelRename()
        removalCandidate = row.id
    }

    func cancelRemoval() {
        removalCandidate = nil
    }

    func confirmRemoval() async {
        guard let id = removalCandidate else { return }
        removalCandidate = nil
        await coordinator.removeDevice(id)
        // After an account change, the new account becomes the list's once
        // the list is empty, which only an account check notices.
        if coordinator.account == .accountChanged, coordinator.devices.isEmpty {
            await coordinator.devicesOpened()
        }
    }

    // MARK: Reset

    /// **Reset Device Identity…** asks first; only the confirmation deletes
    /// the keys and the list.
    func requestReset() {
        guard offersReset else { return }
        confirmingReset = true
    }

    func cancelReset() {
        confirmingReset = false
    }

    func confirmReset() async {
        guard confirmingReset else { return }
        confirmingReset = false
        await coordinator.resetIdentity()
    }
}
