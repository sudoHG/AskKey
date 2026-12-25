import AppKit
import CoreVideo

/// The camera that the scanner of a sync link looks through. The App's own one is `QRScanMacCamera`.
@MainActor
protocol QRScanCamera: AnyObject {
    var isPresent: Bool { get }
    var permission: QRScanPermission { get }
    /// Shows the system's prompt, and says whether the camera may be used.
    func askForPermission() async -> Bool
    /// Returns at once. `onFrame` gets one frame at a time, on a queue of the camera's: those that come while it reads are
    /// dropped. `onFailure`: the camera did not open, or it ended by itself.
    func start(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onFailure: @escaping @MainActor @Sendable () -> Void)
    func stop()
    /// What the started camera sees, mirrored as in a video call.
    func makePicture() -> NSView
}

enum QRScanPermission {
    case allowed
    /// Nobody has answered the system's prompt yet.
    case notAsked
    case refused
    /// By Screen Time or a device management profile, so the person can't change it.
    case restricted
}
