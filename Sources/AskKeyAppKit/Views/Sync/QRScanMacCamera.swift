import AppKit
import AVFoundation

/// The camera that the Mac itself prefers. No other file imports AVFoundation.
@MainActor
final class QRScanMacCamera: QRScanCamera {
    private let queue = DispatchQueue(label: "com.sudohg.askkey.camera", qos: .userInitiated)
    private var capture: Capture?

    deinit { capture?.stop() }

    var isPresent: Bool { Capture.camera != nil }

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
        stop()
        let capture = Capture(queue: queue, onFrame: onFrame, onFailure: onFailure)
        self.capture = capture
        capture.start()
    }

    func stop() {
        capture?.stop()
        capture = nil
    }

    func makePicture() -> NSView { Self.view(showing: capture?.picture) }

    /// The layer is the view's own, so it is as large as the view.
    static func view(showing picture: CALayer?) -> NSView {
        let view = NSView()
        view.layer = picture
        view.wantsLayer = true
        return view
    }

    /// One scan's session. Opening and closing a camera block, so only `queue` does either, in the order of the calls.
    private final class Capture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
        /// None while it is suspended, as the built-in one is when the lid is closed.
        static var camera: AVCaptureDevice? {
            let camera = AVCaptureDevice.systemPreferredCamera ?? .default(for: .video)
            return camera?.isSuspended == false ? camera : nil
        }

        let picture: AVCaptureVideoPreviewLayer
        private let queue: DispatchQueue
        private let lock = NSLock()
        private var wasStopped = false
        private let session = AVCaptureSession()
        private let output = AVCaptureVideoDataOutput()
        /// Lets go of a frame as soon as it was read.
        private let frames = DispatchQueue(label: "com.sudohg.askkey.camera.frames", qos: .userInitiated,
                                           autoreleaseFrequency: .workItem)
        private let onFrame: @Sendable (CVPixelBuffer) -> Void
        private let onFailure: @MainActor @Sendable () -> Void

        init(queue: DispatchQueue, onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
             onFailure: @escaping @MainActor @Sendable () -> Void) {
            (self.queue, self.onFrame, self.onFailure) = (queue, onFrame, onFailure)
            picture = AVCaptureVideoPreviewLayer(sessionWithNoConnection: session)
            picture.videoGravity = .resizeAspectFill
        }

        func start() { queue.async { self.open() } }

        /// A camera that is not open yet stays closed.
        func stop() {
            lock.withLock { wasStopped = true }
            queue.async { self.close() }
        }

        private var isStopped: Bool { lock.withLock { wasStopped } }

        private func open() {
            guard !isStopped else { return }
            guard let camera = Self.camera, let input = try? AVCaptureDeviceInput(device: camera), connect(input) else {
                return fail()
            }
            // A session also stops by itself, for example when the Mac goes to sleep.
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(ended), name: AVCaptureSession.runtimeErrorNotification, object: session)
            center.addObserver(self, selector: #selector(ended), name: AVCaptureSession.didStopRunningNotification, object: session)
            center.addObserver(self, selector: #selector(ended), name: AVCaptureDevice.wasDisconnectedNotification, object: camera)
            guard !isStopped else { return }
            session.startRunning()
            if !session.isRunning { fail() }
        }

        private func close() {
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

        @objc private func ended(_ notification: Notification) { fail() }

        private func fail() {
            Task { @MainActor [onFailure] in onFailure() }
        }

        func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
            // Reading it here keeps this queue busy, so that the output drops the frames that come meanwhile.
            if let frame = CMSampleBufferGetImageBuffer(sampleBuffer) { onFrame(frame) }
        }
    }
}
