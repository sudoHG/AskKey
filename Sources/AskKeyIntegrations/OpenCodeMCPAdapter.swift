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
/// `OPENCODE_CONFIG*` overrides are not followed.
public struct OpenCodeMCPAdapter: Sendable {
    /// Serializes Ask Key's writes to OpenCode's files within this process.
    private static let mutationLock = NSLock()

    public let homeDirectory: URL
    public let helperURL: URL
    public let brokerSocketPath: String
    public let signing: CodexHelperSigning
    public var commandTimeout: TimeInterval = 12
    public var terminationGrace: TimeInterval = 0.2
    let opencodeExecutable: URL?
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
        let candidates = opencodeCandidates ?? [
            homeDirectory.appendingPathComponent(".opencode/bin/opencode"),
            homeDirectory.appendingPathComponent(".local/bin/opencode"),
            URL(fileURLWithPath: "/opt/homebrew/bin/opencode"),
            URL(fileURLWithPath: "/usr/local/bin/opencode"),
        ]
        opencodeExecutable = candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
        files = OpenCodeConfigFiles(
            directory: homeDirectory.appendingPathComponent(".config/opencode", isDirectory: true),
            backupDirectory: backupDirectory
        )
    }

    var entry: OpenCodeMCPEntry { OpenCodeMCPEntry(helperPath: helperURL.path) }

    /// Detects OpenCode, runs the preflight, chooses the file and reads the
    /// entry. Writes nothing and does not load OpenCode's configuration.
    public func plan() throws -> OpenCodeMCPPlan {
        try planned().plan
    }

    /// Adds the entry when `plan` found none, then verifies the connection and
    /// undoes the write if verification fails. A matching entry is only
    /// verified. The file must still be exactly as it was planned.
    public func connect(_ plan: OpenCodeMCPPlan) throws -> OpenCodeMCPStatus {
        try Self.mutationLock.withLock {
            let (current, target) = try planned()
            guard current == plan else { throw OpenCodeMCPError.configurationChanged }
            switch current.state {
            case .different: throw OpenCodeMCPError.conflictingEntry
            case .disabled: throw OpenCodeMCPError.disabledEntry
            case .duplicate: throw OpenCodeMCPError.duplicateEntry
            case .matching: return try status(version: current.version)
            case .absent: break
            }
            let replacement = try entry.inserting(into: target.snapshot?.bytes)
            let receipt = try write(replacement, to: target, readback: entry.requireMatching)
            do {
                let status = try status(version: current.version)
                guard status.connected else { throw OpenCodeMCPError.verificationFailed(status.reason) }
                return status
            } catch {
                let original = OpenCodeMCPError(error)
                do { try rollback(receipt, with: target.writer) } catch {
                    throw OpenCodeMCPError.rollbackFailed(
                        original: original, cleanup: OpenCodeMCPError(error), backup: receipt.backup
                    )
                }
                throw original
            }
        }
    }

    /// The current connection, without writing.
    public func verify() throws -> OpenCodeMCPStatus {
        try status(version: detect())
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
            try write(entry.removing(shape, from: snapshot.bytes), to: target, readback: entry.requireAbsent)
            return true
        }
    }
}

extension OpenCodeMCPAdapter {
    func planned() throws -> (plan: OpenCodeMCPPlan, target: OpenCodeConfigFiles.Target) {
        let version = try detect()
        let target = try files.target()
        let plan = OpenCodeMCPPlan(
            version: version,
            file: target.file,
            state: try entry.inspect(target.snapshot?.bytes).state,
            fingerprint: target.snapshot.map(Self.fingerprint)
        )
        return (plan, target)
    }

    @discardableResult
    func write(_ replacement: Data, to target: OpenCodeConfigFiles.Target,
               readback: (Data) throws -> Void) throws -> ClientConfigFileWriter.Receipt {
        do { return try target.writer.write(replacement, expecting: target.snapshot, readback: readback) }
        catch { throw OpenCodeMCPError(error) }
    }

    /// Undoes a write. Verification loads the file in OpenCode, which stamps
    /// `$schema` into a file that lacks it; a file that holds exactly Ask
    /// Key's bytes with that stamp, and Ask Key's mode and group, is still
    /// Ask Key's write and is restored too. Anything else is left alone.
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

    static func fingerprint(_ snapshot: ClientConfigFileWriter.Snapshot) -> Data {
        var hash = SHA256()
        hash.update(data: snapshot.bytes)
        withUnsafeBytes(of: snapshot.mode.bigEndian) { hash.update(bufferPointer: $0) }
        withUnsafeBytes(of: snapshot.group.bigEndian) { hash.update(bufferPointer: $0) }
        return Data(hash.finalize())
    }
}
