import CryptoKit
import Darwin
import Foundation

/// One persisted local-erase checkpoint. The App seals every record it writes
/// with a per-erase random nonce and an HMAC-SHA256 tag, so recovery acts only
/// on records this App wrote under the current App key. A journal written by
/// 0.7.x holds only a bare state and is never authenticated.
public struct LocalVaultEraseJournalRecord: Equatable, Sendable {
    public let state: LocalVaultEraseState
    let nonce: Data?
    let tag: Data?

    /// A record without authentication, as 0.7.x wrote it.
    public init(unauthenticated state: LocalVaultEraseState) {
        self.init(state: state, nonce: nil, tag: nil)
    }

    init(state: LocalVaultEraseState, nonce: Data?, tag: Data?) {
        self.state = state
        self.nonce = nonce
        self.tag = tag
    }
}

/// The tag covers `AskKey local erase journal v1` (with its NUL), the 32-byte
/// nonce and the state's raw value, under a key derived from the App key with
/// HKDF-SHA256, an empty salt and the info `AskKey local erase journal key v1`
/// (with its NUL). The nonce has a fixed length, so the input is unambiguous.
enum LocalVaultEraseJournalAuthentication {
    static let nonceLength = 32
    static let tagLength = 32
    static let tagLabel = Data("AskKey local erase journal v1\0".utf8)
    static let keyInfo = Data("AskKey local erase journal key v1\0".utf8)

    static func newNonce() -> Data {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    }

    static func seal(_ state: LocalVaultEraseState, nonce: Data, using appKey: SymmetricKey) -> LocalVaultEraseJournalRecord {
        let tag = HMAC<SHA256>.authenticationCode(for: authenticated(state, nonce: nonce), using: key(appKey))
        return LocalVaultEraseJournalRecord(state: state, nonce: nonce, tag: Data(tag))
    }

    static func verifies(_ record: LocalVaultEraseJournalRecord, using appKey: SymmetricKey) -> Bool {
        guard let nonce = record.nonce, let tag = record.tag,
              nonce.count == nonceLength, tag.count == tagLength else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(
            tag, authenticating: authenticated(record.state, nonce: nonce), using: key(appKey)
        )
    }

    private static func authenticated(_ state: LocalVaultEraseState, nonce: Data) -> Data {
        tagLabel + nonce + Data(state.rawValue.utf8)
    }

    private static func key(_ appKey: SymmetricKey) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: appKey, salt: Data(), info: keyInfo, outputByteCount: 32)
    }
}

public protocol LocalVaultEraseJournalStore: AnyObject {
    /// Throws `LocalVaultEraseError.unverifiedJournal` for a journal that is
    /// not a small regular file in a known format.
    func load() throws -> LocalVaultEraseJournalRecord?
    func save(_ record: LocalVaultEraseJournalRecord) throws
    func clear() throws
}

public final class FileLocalVaultEraseJournalStore: LocalVaultEraseJournalStore {
    private struct Envelope: Codable {
        let version: Int
        let state: LocalVaultEraseState
        let nonce: Data
        let tag: Data
    }

    private static let maximumSize = 4096
    private let url: URL
    private let fileManager: FileManager

    public init(url: URL, fileManager: FileManager = .default) {
        self.url = url
        self.fileManager = fileManager
    }

    public func load() throws -> LocalVaultEraseJournalRecord? {
        guard let data = try readJournal() else { return nil }
        if let envelope = try? JSONDecoder().decode(Envelope.self, from: data), envelope.version == 1 {
            return LocalVaultEraseJournalRecord(state: envelope.state, nonce: envelope.nonce, tag: envelope.tag)
        }
        // 0.7.x wrote the bare state.
        if let state = try? JSONDecoder().decode(LocalVaultEraseState.self, from: data) {
            return LocalVaultEraseJournalRecord(unauthenticated: state)
        }
        throw LocalVaultEraseError.unverifiedJournal
    }

    public func save(_ record: LocalVaultEraseJournalRecord) throws {
        let directory = url.deletingLastPathComponent()
        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: NSNumber(value: 0o700)]
        )
        let data: Data
        if let nonce = record.nonce, let tag = record.tag {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            data = try encoder.encode(Envelope(version: 1, state: record.state, nonce: nonce, tag: tag))
        } else {
            data = try JSONEncoder().encode(record.state)
        }
        try data.write(to: url, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: url.path
        )
    }

    /// Removes the journal entry itself: a regular file or a link, never what
    /// a link points to and never a directory.
    public func clear() throws {
        var status = stat()
        guard lstat(url.path, &status) == 0 else {
            if errno == ENOENT { return }
            throw LocalVaultEraseError.unverifiedJournal
        }
        let type = status.st_mode & S_IFMT
        guard type == S_IFREG || type == S_IFLNK else { throw LocalVaultEraseError.unverifiedJournal }
        try fileManager.removeItem(at: url)
    }

    /// Reads at most `maximumSize` bytes from a regular file without following
    /// a link or blocking on a special file. A missing path is no journal.
    private func readJournal() throws -> Data? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw LocalVaultEraseError.unverifiedJournal
        }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_size <= Int64(Self.maximumSize) else {
            throw LocalVaultEraseError.unverifiedJournal
        }
        var buffer = [UInt8](repeating: 0, count: Self.maximumSize + 1)
        var count = 0
        while count < buffer.count {
            let read = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress! + count, $0.count - count)
            }
            if read < 0 {
                if errno == EINTR { continue }
                throw LocalVaultEraseError.unverifiedJournal
            }
            if read == 0 { break }
            count += read
        }
        guard count <= Self.maximumSize else { throw LocalVaultEraseError.unverifiedJournal }
        return Data(buffer.prefix(count))
    }
}
