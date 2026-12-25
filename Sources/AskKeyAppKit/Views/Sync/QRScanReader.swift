import AskKeyDevices
import CoreVideo
import Vision

/// Looks for a sync link in one frame of the camera. What it returns is used once and kept nowhere.
enum QRScanReader {
    enum Reading: Equatable, Sendable {
        case nothing
        /// QR codes, and none of them is a sync link. Their text goes nowhere.
        case other
        case link(String)
    }

    static func read(_ frame: CVPixelBuffer) -> Reading {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        try? VNImageRequestHandler(cvPixelBuffer: frame).perform([request])
        let codes = request.results ?? []
        // Also an expired link, which the person is told after Continue, as for a pasted one.
        let link = codes.lazy.compactMap(\.payloadStringValue).first { (try? SyncEnrollmentLink(text: $0)) != nil }
        return link.map(Reading.link) ?? (codes.isEmpty ? .nothing : .other)
    }
}
