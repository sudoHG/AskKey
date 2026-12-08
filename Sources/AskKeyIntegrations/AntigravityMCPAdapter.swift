import CryptoKit
import Foundation

/// Adds, verifies and removes Ask Key's MCP entry for Antigravity: the `agy`
/// CLI, the Antigravity app and the Antigravity IDE, which share
/// `~/.gemini/config/mcp_config.json` (ADR 0016).
///
/// Ask Key edits the file itself, byte for byte outside its own member, and
/// never runs `agy mcp add` or `agy mcp remove`: agy 1.5.25 overwrites a
/// conflicting entry, reorders the file and widens its mode to `0644`.
/// Nothing else under `~/.gemini` is read or written.
public struct AntigravityMCPAdapter: Sendable {
    /// Serializes Ask Key's writes to the file within this process.
    private static let mutationLock = NSLock()

    public let homeDirectory: URL
    public let helperURL: URL
    public let brokerSocketPath: String
    public let signing: CodexHelperSigning
    public var commandTimeout: TimeInterval = 12
    public var terminationGrace: TimeInterval = 0.2
    /// Resolved again on every detection pass, so an install or removal
    /// between two calls on one adapter is seen.
    let agyCandidates: [URL]
    let applicationDirectories: [URL]
    let writer: ClientConfigFileWriter

    /// - Parameters:
    ///   - backupDirectory: Ask Key's private directory for this file's backups.
    ///   - agyCandidates: Where to look for `agy`, in order. Defaults to
    ///     `~/.local/bin` (its installer's location), `/opt/homebrew/bin` and
    ///     `/usr/local/bin`.
    ///   - applicationDirectories: Where to look for the app bundles.
    ///     Defaults to `/Applications` and `~/Applications`.
    public init(
        homeDirectory: URL,
        helperURL: URL,
        backupDirectory: URL,
        brokerSocketPath: String,
        signing: CodexHelperSigning = .executable,
        agyCandidates: [URL]? = nil,
        applicationDirectories: [URL]? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.helperURL = helperURL
        self.brokerSocketPath = brokerSocketPath
        self.signing = signing
        self.agyCandidates = agyCandidates ?? [
            homeDirectory.appendingPathComponent(".local/bin/agy"),
            URL(fileURLWithPath: "/opt/homebrew/bin/agy"),
            URL(fileURLWithPath: "/usr/local/bin/agy"),
        ]
        self.applicationDirectories = applicationDirectories ?? [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
        writer = ClientConfigFileWriter(
            fileURL: homeDirectory.appendingPathComponent(".gemini/config/mcp_config.json"),
            backupDirectory: backupDirectory,
            name: "antigravity-mcp"
        )
    }

    public var configURL: URL { writer.fileURL }

    var entry: AntigravityMCPEntry { AntigravityMCPEntry(helperPath: helperURL.path) }

    /// Detects Antigravity, runs the preflight and reads the entry. Writes nothing.
    public func plan() throws -> AntigravityMCPPlan {
        try planned().plan
    }

    /// Adds the entry when `plan` found none, then verifies the connection and
    /// undoes the write if verification fails. The helper and Broker checks
    /// run before writing, so their failures never touch the file. A
    /// matching entry is only verified. The file must still be exactly as it
    /// was planned. The backup is deleted once the file is verified or
    /// restored, and kept only when recovery is incomplete.
    public func connect(_ plan: AntigravityMCPPlan) throws -> AntigravityMCPStatus {
        try Self.mutationLock.withLock {
            let (current, snapshot, detection) = try planned()
            guard current == plan else { throw AntigravityMCPError.configurationChanged }
            switch current.state {
            case .different: throw AntigravityMCPError.conflictingEntry
            case .disabled: throw AntigravityMCPError.disabledEntry
            case .matching: return try status(detection)
            case .absent: break
            }
            let helper = try helperCheck()
            if let problem = helper.problem { throw AntigravityMCPError.verificationFailed(problem) }
            let replacement = try entry.inserting(into: snapshot?.bytes)
            let receipt = try write(replacement, expecting: snapshot, readback: entry.requireMatching)
            do {
                if let problem = try configurationProblem(agy: detection.agy) {
                    throw AntigravityMCPError.verificationFailed(problem)
                }
            } catch {
                let original = AntigravityMCPError(error)
                do { try writer.rollback(receipt) } catch {
                    throw AntigravityMCPError.rollbackFailed(
                        original: original, cleanup: AntigravityMCPError(error), backup: receipt.backup
                    )
                }
                discardBackup(of: receipt)
                throw original
            }
            discardBackup(of: receipt)
            return AntigravityMCPStatus(connected: true, reason: "ok", installation: detection.installation,
                                        helperVersion: helper.version)
        }
    }

    /// The current connection, without writing.
    public func verify() throws -> AntigravityMCPStatus {
        try status(detect())
    }

    /// Removes the entry only while it is exactly what Ask Key writes; every
    /// other byte of the file is kept. Returns false when there is no entry.
    /// Does not require Antigravity to be installed.
    @discardableResult
    public func remove() throws -> Bool {
        try Self.mutationLock.withLock {
            let snapshot = try read()
            switch try entry.state(of: snapshot?.bytes) {
            case .absent: return false
            case .different: throw AntigravityMCPError.conflictingEntry
            case .disabled: throw AntigravityMCPError.disabledEntry
            case .matching: break
            }
            guard let snapshot else { return false }
            let receipt = try write(entry.removing(from: snapshot.bytes), expecting: snapshot,
                                    readback: entry.requireAbsent)
            discardBackup(of: receipt)
            return true
        }
    }
}

extension AntigravityMCPAdapter {
    func planned() throws -> (plan: AntigravityMCPPlan, snapshot: ClientConfigFileWriter.Snapshot?,
                              detection: Detection) {
        let detection = try detect()
        let snapshot = try read()
        let plan = AntigravityMCPPlan(
            installation: detection.installation,
            state: try entry.state(of: snapshot?.bytes),
            fingerprint: snapshot.map(Self.fingerprint)
        )
        return (plan, snapshot, detection)
    }

    func read() throws -> ClientConfigFileWriter.Snapshot? {
        do { return try writer.read() } catch { throw AntigravityMCPError(error) }
    }

    @discardableResult
    func write(_ replacement: Data, expecting snapshot: ClientConfigFileWriter.Snapshot?,
               readback: (Data) throws -> Void) throws -> ClientConfigFileWriter.Receipt {
        do { return try writer.write(replacement, expecting: snapshot, readback: readback) }
        catch { throw AntigravityMCPError(error) }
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
