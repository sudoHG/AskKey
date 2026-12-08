import Darwin
import Foundation

/// Transactional writer for one user-level client configuration file that
/// Ask Key edits in place (ADR 0016).
///
/// Reads open the file without following links and check the descriptor: a
/// regular file owned by the user, with one link, readable by the user and
/// not writable by group or others. Every ancestor must be a real directory
/// (only the system `/tmp` and `/var` aliases are accepted), and the parent
/// must be owned by the user and not writable by group or others.
///
/// A write compares the file with the snapshot read when the change was
/// planned, takes a private backup, and follows the Claude settings writer's
/// swap-and-check (`replaceClaude`): the replacement goes to an exclusive
/// temporary that already has the file's mode, is swapped in atomically, the
/// displaced file must still be the planned snapshot, and the result is read
/// back. A missing file is created `0600` with exclusive creation, in
/// directories created `0700`.
struct ClientConfigFileWriter: Sendable {
    struct Snapshot: Equatable, Sendable {
        let bytes: Data
        let mode: UInt32
    }

    /// What one write changed. `before` is nil when Ask Key created the file.
    struct Receipt: Equatable, Sendable {
        let before: Snapshot?
        let after: Snapshot
        let backup: URL?
    }

    enum Failure: Error, Equatable, Sendable {
        case unsafeFile
        case unsafeDirectory
        case unsafeBackupDirectory
        case fileTooLarge
        /// The file changed after it was planned. Nothing was written, or
        /// Ask Key's write was undone and the other writer's file is back.
        case concurrentModification
        /// Another writer replaced the file while Ask Key swapped it. Both
        /// files are kept: the configuration path holds the newest file and
        /// `preserved` holds the one Ask Key displaced.
        case interveningWriter(preserved: URL)
        case backupFailed
        case writeFailed
        /// The readback rejected the written file; the original is back.
        case readbackFailed
        /// The file no longer holds exactly what Ask Key wrote, so it was
        /// left alone.
        case restoreFailed
    }

    enum SwapStep: Sendable { case willSwap, didSwap }

    let fileURL: URL
    let backupDirectory: URL
    /// Names temporaries (`.askkey-<name>-…`) and backups (`<name>-….bak`).
    let name: String
    let maximumBytes: Int
    /// Observes each swap. Tests use it to act as another writer in the
    /// window around the swap; it never changes what the writer does.
    var swapObserver: @Sendable (SwapStep) -> Void = { _ in }

    init(fileURL: URL, backupDirectory: URL, name: String, maximumBytes: Int = 1_048_576) {
        self.fileURL = fileURL.standardizedFileURL
        self.backupDirectory = backupDirectory.standardizedFileURL
        self.name = name
        self.maximumBytes = maximumBytes
    }

    private var directory: URL { fileURL.deletingLastPathComponent() }

    /// The file as it is now, or nil when it does not exist.
    func read() throws -> Snapshot? {
        try inspect(directory, failure: .unsafeDirectory)
        return try snapshot(at: fileURL)
    }

    /// Replaces the file, or creates it when `expected` is nil, only while it
    /// still matches `expected`. `readback` receives the bytes read back from
    /// disk; if it throws, the original is restored.
    @discardableResult
    func write(_ replacement: Data, expecting expected: Snapshot?,
               readback: (Data) throws -> Void = { _ in }) throws -> Receipt {
        guard replacement.count <= maximumBytes else { throw Failure.fileTooLarge }
        guard try read() == expected else { throw Failure.concurrentModification }
        let after = Snapshot(bytes: replacement, mode: expected?.mode ?? 0o600)
        let receipt: Receipt
        if let expected {
            receipt = Receipt(before: expected, after: after, backup: try writeBackup(expected.bytes))
            try swapAndCheck(expected: expected, replacement: after)
        } else {
            try ensure(directory, failure: .unsafeDirectory)
            try create(after)
            receipt = Receipt(before: nil, after: after, backup: nil)
        }
        let published: Snapshot?
        do { published = try read() } catch {
            try rollback(receipt)
            throw Failure.writeFailed
        }
        guard let published, published == after else {
            try rollback(receipt)
            throw Failure.concurrentModification
        }
        do { try readback(published.bytes) } catch {
            try rollback(receipt)
            throw Failure.readbackFailed
        }
        return receipt
    }

    /// Restores the original bytes and mode, or removes a file Ask Key
    /// created, only while the file holds exactly what Ask Key wrote.
    func rollback(_ receipt: Receipt) throws {
        let current: Snapshot?
        do { current = try read() } catch { throw Failure.restoreFailed }
        if current == receipt.before { return }
        guard current == receipt.after else { throw Failure.restoreFailed }
        guard let before = receipt.before else { return try removeCreated(receipt.after) }
        do {
            try swapAndCheck(expected: receipt.after, replacement: before)
        } catch Failure.interveningWriter(let preserved) {
            throw Failure.interveningWriter(preserved: preserved)
        } catch {
            throw Failure.restoreFailed
        }
        guard (try? read()) == before else { throw Failure.restoreFailed }
    }
}

private extension ClientConfigFileWriter {
    func temporary(holding snapshot: Snapshot) throws -> URL {
        let temporary: URL
        do {
            temporary = try ClientConfigFileIO.writeExclusiveTemporary(
                snapshot.bytes, in: directory, prefix: ".askkey-\(name)-"
            )
        } catch { throw Failure.writeFailed }
        guard chmod(temporary.path, mode_t(snapshot.mode)) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw Failure.writeFailed
        }
        return temporary
    }

    func create(_ after: Snapshot) throws {
        let temporary = try temporary(holding: after)
        do {
            try ClientConfigFileIO.renameExclusively(from: temporary, to: fileURL)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            if case ClientConfigFileIO.Failure.exclusiveExists = error { throw Failure.concurrentModification }
            throw Failure.writeFailed
        }
    }

    func swapAndCheck(expected: Snapshot, replacement: Snapshot) throws {
        let temporary = try temporary(holding: replacement)
        var removeTemporary = true
        defer { if removeTemporary { try? FileManager.default.removeItem(at: temporary) } }
        guard try read() == expected else { throw Failure.concurrentModification }
        swapObserver(.willSwap)
        try swap(temporary)
        swapObserver(.didSwap)
        do {
            guard try snapshot(at: temporary) == expected else { throw Failure.concurrentModification }
        } catch {
            // Another writer's file was displaced. Put it back only while Ask
            // Key's replacement still occupies the path; otherwise keep both.
            guard (try? snapshot(at: fileURL)) == replacement else {
                removeTemporary = false
                throw Failure.interveningWriter(preserved: temporary)
            }
            swapObserver(.willSwap)
            let swappedBack = (try? swap(temporary)) != nil
            swapObserver(.didSwap)
            // A save between that check and the swap now sits in the
            // temporary: delete it only if it is exactly Ask Key's bytes.
            guard swappedBack, (try? snapshot(at: temporary))?.bytes == replacement.bytes else {
                removeTemporary = false
                throw Failure.interveningWriter(preserved: temporary)
            }
            throw Failure.concurrentModification
        }
    }

    func swap(_ temporary: URL) throws {
        let result = temporary.path.withCString { source in
            fileURL.path.withCString { destination in
                renamex_np(source, destination, UInt32(RENAME_SWAP))
            }
        }
        guard result == 0 else { throw Failure.concurrentModification }
    }

    func removeCreated(_ after: Snapshot) throws {
        let quarantine = directory.appendingPathComponent(".askkey-\(name)-\(UUID().uuidString)")
        do { try ClientConfigFileIO.renameExclusively(from: fileURL, to: quarantine) }
        catch { throw Failure.restoreFailed }
        guard (try? snapshot(at: quarantine)) == after else {
            // Another writer replaced the file in the meantime: put it back,
            // or keep it where it is and say so.
            do { try ClientConfigFileIO.renameExclusively(from: quarantine, to: fileURL) }
            catch { throw Failure.interveningWriter(preserved: quarantine) }
            throw Failure.restoreFailed
        }
        do { try FileManager.default.removeItem(at: quarantine) } catch { throw Failure.restoreFailed }
    }

    func writeBackup(_ bytes: Data) throws -> URL {
        try ensure(backupDirectory, failure: .unsafeBackupDirectory)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var excluded = backupDirectory
        do { try excluded.setResourceValues(values) } catch { throw Failure.unsafeBackupDirectory }
        let backup = backupDirectory.appendingPathComponent("\(name)-\(UUID().uuidString).bak")
        do {
            try ClientConfigFileIO.publishAtomically(
                bytes, to: backup, mode: 0o600, exclusive: true, temporaryPrefix: ".askkey-\(name)-backup-"
            )
        } catch { throw Failure.backupFailed }
        return backup
    }

    /// Opens without following links and checks the descriptor it reads.
    func snapshot(at url: URL) throws -> Snapshot? {
        var descriptor: Int32
        repeat {
            descriptor = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK) }
        } while descriptor < 0 && errno == EINTR
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw Failure.unsafeFile
        }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1,
              info.st_mode & 0o022 == 0, info.st_mode & 0o400 != 0 else { throw Failure.unsafeFile }
        guard info.st_size <= maximumBytes else { throw Failure.fileTooLarge }
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress, $0.count) }
            if count == 0 { break }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { throw Failure.unsafeFile }
            bytes.append(buffer, count: count)
            guard bytes.count <= maximumBytes else { throw Failure.fileTooLarge }
        }
        return Snapshot(bytes: bytes, mode: UInt32(info.st_mode & 0o777))
    }

    /// Every ancestor must be a real directory; an existing leaf must be
    /// owned by the user and not writable by group or others.
    func inspect(_ directory: URL, failure: Failure) throws {
        try CodexHookDirectorySafety.inspect(directory, error: failure)
        var info = stat()
        guard directory.path.withCString({ lstat($0, &info) }) == 0 else {
            if errno == ENOENT { return }
            throw failure
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == getuid(), info.st_mode & 0o022 == 0 else {
            throw failure
        }
    }

    /// Creates missing directories `0700`, from the root down, then checks
    /// the whole path again.
    func ensure(_ directory: URL, failure: Failure) throws {
        try inspect(directory, failure: failure)
        var missing: [URL] = []
        var current = directory
        var info = stat()
        while current.path != "/", current.path.withCString({ lstat($0, &info) }) != 0 {
            guard errno == ENOENT else { throw failure }
            missing.insert(current, at: 0)
            current = current.deletingLastPathComponent()
        }
        for component in missing {
            if mkdir(component.path, 0o700) == 0 {
                guard chmod(component.path, 0o700) == 0 else { throw failure }
            } else if errno != EEXIST {
                throw failure
            }
            try inspect(component, failure: failure)
        }
        try inspect(directory, failure: failure)
    }
}
