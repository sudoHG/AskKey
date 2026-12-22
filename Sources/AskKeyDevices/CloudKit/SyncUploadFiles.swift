import Foundation

/// The files that one send's assets are uploaded from. They hold only sealed bodies, in a private
/// directory of that send's own, which goes when the send ends.
final class SyncUploadFiles: Sendable {
    private let directory: URL

    init(in root: URL) {
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    func write(_ sealed: Data) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath: url.path, contents: sealed, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return url
    }

    func remove() { try? FileManager.default.removeItem(at: directory) }
}
