import CryptoKit
import Foundation

/// Adds, verifies and removes Ask Key's MCP entry for OpenCode's CLI and
/// terminal UI in the global `~/.config/opencode/opencode.json` or
/// `opencode.jsonc` (ADR 0016).
///
/// Ask Key edits the file itself, byte for byte outside its own member, and
/// never runs `opencode mcp add`, which cannot add a local command
/// non-interactively, or `opencode mcp list`, which starts every configured
/// server. Project, system and managed configuration, plugins and
/// `OPENCODE_CONFIG*` overrides are not followed. OpenCode itself loads the
/// configuration only when that leaves every global file unchanged: see the
/// verification extension.
public struct OpenCodeMCPAdapter: Sendable {
    /// Serializes Ask Key's writes to OpenCode's files within this process.
    private static let mutationLock = NSLock()

    public let homeDirectory: URL
    public let helperURL: URL
    public let brokerSocketPath: String
    public let signing: CodexHelperSigning
    public var commandTimeout: TimeInterval = 12
    public var terminationGrace: TimeInterval = 0.2
    let opencodeCandidates: [URL]
    let files: OpenCodeConfigFiles

    /// - Parameters:
    ///   - backupDirectory: Ask Key's private directory for these files' backups.
    ///   - opencodeCandidates: Where to look for `opencode`, in order. Defaults
    ///     to `~/.opencode/bin` (its installer's location), `~/.local/bin`,
    ///     `/opt/homebrew/bin` and `/usr/local/bin`.
    public init(
        homeDirectory: URL,
        helperURL: URL,
        backupDirectory: URL,
        brokerSocketPath: String,
        signing: CodexHelperSigning = .executable,
        opencodeCandidates: [URL]? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.helperURL = helperURL
        self.brokerSocketPath = brokerSocketPath
        self.signing = signing
        self.opencodeCandidates = opencodeCandidates ?? [
            homeDirectory.appendingPathComponent(".opencode/bin/opencode"),
            homeDirectory.appendingPathComponent(".local/bin/opencode"),
            URL(fileURLWithPath: "/opt/homebrew/bin/opencode"),
            URL(fileURLWithPath: "/usr/local/bin/opencode"),
        ]
        files = OpenCodeConfigFiles(
            directory: homeDirectory.appendingPathComponent(".config/opencode", isDirectory: true),
            backupDirectory: backupDirectory
        )
    }

    var entry: OpenCodeMCPEntry { OpenCodeMCPEntry(helperPath: helperURL.path) }

    /// Detects OpenCode, runs the preflight, chooses the file and reads the
    /// entry. Writes nothing: `opencode --version` runs with a disposable
    /// home, and OpenCode's configuration is not loaded.
    public func plan() throws -> OpenCodeMCPPlan {
        try planned().plan
    }

    /// Adds the entry when `plan` found none, then verifies the connection and
    /// undoes the write if verification fails. An untrusted helper stops
    /// before anything is written. A matching entry is only verified. The
    /// file must still be exactly as it was planned. The backup is deleted
    /// once the file is verified or restored, and kept only when recovery is
    /// incomplete.
    public func connect(_ plan: OpenCodeMCPPlan) throws -> OpenCodeMCPStatus {
        try Self.mutationLock.withLock {
            let (current, target, detection) = try planned()
            guard current == plan else { throw OpenCodeMCPError.configurationChanged }
            switch current.state {
            case .different: throw OpenCodeMCPError.conflictingEntry
            case .disabled: throw OpenCodeMCPError.disabledEntry
            case .duplicate: throw OpenCodeMCPError.duplicateEntry
            case .matching: return try status(detection)
            case .absent: break
            }
            guard signing.isTrusted(helperURL) else { throw OpenCodeMCPError.verificationFailed("helper_signature") }
            let replacement = try entry.inserting(into: target.snapshot?.bytes)
            let receipt = try write(replacement, to: target, readback: entry.requireMatching)
            do {
                let status = try status(detection)
                guard status.connected else { throw OpenCodeMCPError.verificationFailed(status.reason) }
                discardBackup(of: receipt)
                return status
            } catch {
                let original = OpenCodeMCPError(error)
                do { try rollback(receipt, with: target.writer) } catch {
                    throw OpenCodeMCPError.rollbackFailed(
                        original: original, cleanup: OpenCodeMCPError(error), backup: receipt.backup
                    )
                }
                discardBackup(of: receipt)
                throw original
            }
        }
    }

    /// The current connection. Nothing is written: OpenCode's `debug config`
    /// runs only when every global file already has `$schema`. It holds the
    /// mutation lock so that it never reads during Ask Key's own write.
    public func verify() throws -> OpenCodeMCPStatus {
        try Self.mutationLock.withLock { try status(detect()) }
    }

    /// Removes the entry, in either shape, only while it is exactly what Ask
    /// Key writes; every other byte of the file is kept. Returns false when
    /// there is no entry. Does not require OpenCode to be installed.
    @discardableResult
    public func remove() throws -> Bool {
        try Self.mutationLock.withLock {
            let target = try files.target()
            guard let snapshot = target.snapshot else { return false }
            let inspection = try entry.inspect(snapshot.bytes)
            switch inspection.state {
            case .absent: return false
            case .different: throw OpenCodeMCPError.conflictingEntry
            case .disabled: throw OpenCodeMCPError.disabledEntry
            case .duplicate: throw OpenCodeMCPError.duplicateEntry
            case .matching: break
            }
            guard let shape = inspection.shape else { return false }
            let receipt = try write(entry.removing(shape, from: snapshot.bytes), to: target,
                                    readback: entry.requireAbsent)
            discardBackup(of: receipt)
            return true
        }
    }
}

extension OpenCodeMCPAdapter {
    func planned() throws -> (plan: OpenCodeMCPPlan, target: OpenCodeConfigFiles.Target, detection: Detection) {
        let detection = try detect()
        let target = try files.target()
        let plan = OpenCodeMCPPlan(
            version: detection.version,
            file: target.file,
            state: try entry.inspect(target.snapshot?.bytes).state,
            fingerprint: target.snapshot.map(Self.fingerprint)
        )
        return (plan, target, detection)
    }

    @discardableResult
    func write(_ replacement: Data, to target: OpenCodeConfigFiles.Target,
               readback: (Data) throws -> Void) throws -> ClientConfigFileWriter.Receipt {
        do { return try target.writer.write(replacement, expecting: target.snapshot, readback: readback) }
        catch { throw OpenCodeMCPError(error) }
    }

    /// Undoes a write. Verification loads the files in OpenCode only when
    /// they all have `$schema`, so OpenCode should never stamp one; as a
    /// defence, a file that holds exactly Ask Key's bytes with that stamp,
    /// and Ask Key's mode and group, is still Ask Key's write and is restored
    /// too. Anything else is left alone.
    func rollback(_ receipt: ClientConfigFileWriter.Receipt, with writer: ClientConfigFileWriter) throws {
        do {
            try writer.rollback(receipt)
        } catch ClientConfigFileWriter.Failure.restoreFailed {
            guard let stamped = OpenCodeMCPEntry.schemaStamped(receipt.after.bytes),
                  let current = try? writer.read(),
                  current == .init(bytes: stamped, mode: receipt.after.mode, group: receipt.after.group) else {
                throw OpenCodeMCPError.restoreFailed
            }
            do { try writer.rollback(.init(before: receipt.before, after: current, backup: receipt.backup)) }
            catch { throw OpenCodeMCPError(error) }
        } catch {
            throw OpenCodeMCPError(error)
        }
    }

    /// A completed transaction needs no backup; recovery failures keep theirs
    /// and report its path.
    func discardBackup(of receipt: ClientConfigFileWriter.Receipt) {
        if let backup = receipt.backup { try? FileManager.default.removeItem(at: backup) }
    }

    static func fingerprint(_ snapshot: ClientConfigFileWriter.Snapshot) -> Data {
        var hash = SHA256()
        hash.update(data: snapshot.bytes)
        withUnsafeBytes(of: snapshot.mode.bigEndian) { hash.update(bufferPointer: $0) }
        withUnsafeBytes(of: snapshot.group.bigEndian) { hash.update(bufferPointer: $0) }
        return Data(hash.finalize())
    }
}
