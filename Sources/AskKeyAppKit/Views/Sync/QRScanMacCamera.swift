import AppKit
import AVFoundation

/// The Mac's default camera. No other file imports AVFoundation.
@MainActor
final class QRScanMacCamera: QRScanCamera {
    /// Opening and closing a camera block, and a stop has to come after the start before it.
    private let queue = DispatchQueue(label: "com.sudohg.askkey.camera", qos: .userInitiated)
    private var capture: Capture?

    var isPresent: Bool { AVCaptureDevice.default(for: .video) != nil }

    var permission: QRScanPermission {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .allowed
        case .notDetermined: .notAsked
        case .denied: .refused
        case .restricted: .restricted
        @unknown default: .restricted
        }
    }

    func askForPermission() async -> Bool { await AVCaptureDevice.requestAccess(for: .video) }

    func start(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onFailure: @escaping @MainActor @Sendable () -> Void) {
        let capture = Capture(onFrame: onFrame, onFailure: onFailure)
        self.capture = capture
        queue.async { capture.start() }
    }

    func stop() {
        guard let capture else { return }
        self.capture = nil
        queue.async { capture.stop() }
    }

    func makePicture() -> NSView {
        let view = NSView()
        view.layer = capture?.picture
        view.wantsLayer = true
        return view
    }

    /// One scan's session. Only the camera's queue changes it.
    private final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        let picture: AVCaptureVideoPreviewLayer
        private let session = AVCaptureSession()
        private let output = AVCaptureVideoDataOutput()
        /// Lets go of a frame as soon as it was read.
        private let frames = DispatchQueue(label: "com.sudohg.askkey.camera.frames", qos: .userInitiated,
                                           autoreleaseFrequency: .workItem)
        private let onFrame: @Sendable (CVPixelBuffer) -> Void
        private let onFailure: @MainActor @Sendable () -> Void

        init(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onFailure: @escaping @MainActor @Sendable () -> Void) {
            (self.onFrame, self.onFailure) = (onFrame, onFailure)
            picture = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            picture.videoGravity = .resizeAspectFill
        }

        func start() {
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
                  connect(input) else { return fail() }
            // A session also stops by itself, for example when the Mac goes to sleep.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(fail), name: AVCaptureSession.runtimeErrorNotification, object: session)
            center.addObserver(self, selector: #selector(fail), name: AVCaptureSession.didStopRunningNotification, object: session)
            center.addObserver(self, selector: #selector(fail), name: AVCaptureDevice.wasDisconnectedNotification, object: camera)
            session.startRunning()
            if !session.isRunning { fail() }
        }

        func stop() {
            NotificationCenter.default.removeObserver(self)
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }

        private func connect(_ input: AVCaptureDeviceInput) -> Bool {
            session.beginConfiguration()
            defer { session.commitConfiguration() }
            guard session.canAddInput(input) else { return false }
            session.addInput(input)
            // Enough for a code across a desk. A camera without it keeps the preset for high quality.
            if session.canSetSessionPreset(.hd1920x1080) { session.sessionPreset = .hd1920x1080 }
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frames)
            guard session.canAddOutput(output), let port = input.ports.first(where: { $0.mediaType == .video }) else { return false }
            session.addOutput(output)
            let connection = AVCaptureConnection(inputPort: port, videoPreviewLayer: picture)
            guard session.canAddConnection(connection) else { return false }
            session.addConnection(connection)
            // By itself macOS mirrors a built-in camera and no other.
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = true
            }
            return true
        }

        @objc private func fail() {
            Task { @MainActor [onFailure] in onFailure() }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            // Reading it here keeps this queue busy, so that the output drops the frames that come meanwhile.
            if let frame = CMSampleBufferGetImageBuffer(sampleBuffer) { onFrame(frame) }
        }
    }
}
