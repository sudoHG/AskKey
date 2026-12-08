import Foundation

/// Antigravity's discovery reminder hook (ADR 0016, Option B): the top-level
/// member `askkey-discovery` of `~/.gemini/config/hooks.json`, whose other
/// top-level members are the user's own named hooks.
///
/// The file is read and edited as strict JSON with `JSONCDocument`, so every
/// byte outside Ask Key's member stays as written, and it is read and written
/// only through `ClientConfigFileWriter`. The member is Ask Key's only when it
/// is exactly the reviewed definition; `"enabled": true` is the default and is
/// accepted. `"enabled": false`, another handler or another event makes it a
/// customized hook, and another named hook that runs Ask Key's selector makes
/// a second one. Both are reported and left alone. A named hook whose event
/// holds something other than an array is a file agy cannot load, so the
/// file is invalid; other unknown fields are kept as they are.
extension CommandDiscoveryHookConfiguration {
    static let antigravityHookName = "askkey-discovery"
    static let antigravityEvents: Set<String> = [
        "SessionStart", "PreToolUse", "PostToolUse", "PreInvocation", "PostInvocation", "Stop",
    ]

    func antigravityDefinition(_ root: [String: Any]) throws -> Definition {
        let member = try antigravityMember()
        return Definition(root: root, groups: [:], commands: [member.command],
                          canonical: try serialize(root, error: .invalidExpectedHooks))
    }

    /// The file as it is now, through the writer's checks.
    func antigravitySnapshot() throws -> Snapshot? {
        try antigravityWriterCall { try antigravityWriter.read() }
            .map { Snapshot(bytes: $0.bytes, mode: $0.mode) }
    }

    func antigravityPlan(snapshot: Snapshot?, definition: Definition) throws -> CommandDiscoveryHookPlan {
        let member = try antigravityMember()
        if try antigravityHasMember(snapshot?.bytes, definition: definition) {
            return CommandDiscoveryHookPlan(
                before: snapshot?.bytes, after: snapshot?.bytes, changed: false,
                summary: "Ask Key's Antigravity discovery reminder is already installed.", format: format,
                beforeMode: snapshot?.mode, afterMode: snapshot?.mode ?? 0o600
            )
        }
        let after: Data
        if let snapshot {
            do {
                after = try JSONCDocument(snapshot.bytes, syntax: .json)
                    .setting(member.value, at: [Self.antigravityHookName])
            } catch JSONCDocument.Failure.editFailed { throw Error.writeFailed }
            catch { throw Error.invalidHooksFile }
        } else {
            let document = JSONCValue.object([(Self.antigravityHookName, member.value)])
            after = Data((document.rendered(multiline: true, indent: "", unit: "  ", newline: "\n") + "\n").utf8)
        }
        guard after.count <= Self.maximumHooksBytes else { throw Error.fileTooLarge }
        return CommandDiscoveryHookPlan(
            before: snapshot?.bytes, after: after, changed: true,
            summary: "Add Ask Key's Antigravity discovery reminder.", format: format,
            beforeMode: snapshot?.mode, afterMode: snapshot?.mode ?? 0o600
        )
    }

    /// Writes `plan` only while the file is still exactly as planned, and
    /// reads the result back. The pre-change file stays in the backup
    /// directory, as for the other command hooks.
    func applyAntigravity(plan: CommandDiscoveryHookPlan, definition: Definition) throws {
        let writer = antigravityWriter
        let current = try antigravityWriterCall { try writer.read() }
        if let after = plan.after, current?.bytes == after, current?.mode == plan.afterMode { return }
        guard plan.changed, current?.bytes == plan.before, current?.mode == plan.beforeMode,
              let replacement = plan.after,
              try antigravityPlan(snapshot: current.map { Snapshot(bytes: $0.bytes, mode: $0.mode) },
                                  definition: definition) == plan
        else { throw Error.concurrentModification }
        try antigravityWriterCall {
            try writer.write(replacement, expecting: current) { bytes in
                guard try antigravityHasMember(bytes, definition: definition) else { throw Error.writeFailed }
            }
        }
    }

    /// Whether `bytes` hold Ask Key's member. Throws for a file that does not
    /// parse or that agy cannot load, a customized member or a second hook
    /// running Ask Key's selector.
    func antigravityHasMember(_ bytes: Data?, definition: Definition) throws -> Bool {
        guard let bytes else { return false }
        let member = try antigravityMember()
        let root: [(key: String, value: JSONCValue)]
        do {
            guard case .object(let members) = try JSONCDocument(bytes, syntax: .json).root.value else {
                throw Error.invalidHooksFile
            }
            root = members
        } catch { throw Error.invalidHooksFile }
        for case (_, .object(let fields)) in root {
            for (event, value) in fields where Self.antigravityEvents.contains(event) {
                guard case .array = value else { throw Error.invalidHooksFile }
            }
        }
        var own: JSONCValue?
        for (name, value) in root {
            if JSONCValue.sameScalars(name, Self.antigravityHookName) { own = value; continue }
            // As for Codex: the exact command, or one naming the helper and the selector.
            if Self.commands(in: value).contains(where: {
                definition.commands.contains($0) || ($0.contains("askkey") && $0.contains(format.invocationMarker))
            }) { throw Error.multipleExpectedHooks }
        }
        guard let own else { return false }
        guard case .object(let fields) = own else { throw Error.customHookMismatch }
        let effective = fields.filter { !(JSONCValue.sameScalars($0.key, "enabled") && $0.value == .bool(true)) }
        guard JSONCValue.object(effective) == member.value else { throw Error.customHookMismatch }
        return true
    }

    /// Runs one call to the writer and maps its failures. When the file is
    /// not back at the planned snapshot, the error names the files the
    /// writer kept for recovery.
    func antigravityWriterCall<T>(_ body: () throws -> T) throws -> T {
        do { return try body() }
        catch let error as Error { throw error }
        catch let failure as ClientConfigFileWriter.Failure {
            switch failure {
            case .unsafeFile, .unsafeDirectory: throw Error.unsafeHooksFile
            case .unsafeBackupDirectory: throw Error.unsafeBackupDirectory
            case .fileTooLarge: throw Error.fileTooLarge
            case .concurrentModification: throw Error.concurrentModification
            case .backupFailed: throw Error.backupFailed
            case .writeFailed, .readbackFailed: throw Error.writeFailed
            case .interveningWriter, .restoreFailed, .failedKeepingBackup:
                throw antigravityRollbackIncomplete(failure)
            }
        }
        catch { throw Error.writeFailed }
    }
}

private extension CommandDiscoveryHookConfiguration {
    var antigravityWriter: ClientConfigFileWriter {
        ClientConfigFileWriter(fileURL: hooksURL, backupDirectory: backupDirectory,
                               name: "antigravity-hooks", maximumBytes: Self.maximumHooksBytes)
    }

    /// Ask Key's member as the reviewed definition states it: one command
    /// handler for `SessionStart` and nothing else.
    func antigravityMember() throws -> (value: JSONCValue, command: String) {
        guard let document = try? JSONCDocument(expectedHooks, syntax: .json),
              case .object(let root) = document.root.value, root.count == 1,
              let member = document.value(at: [Self.antigravityHookName]),
              case .object(let events) = member, events.count == 1,
              case .array(let handlers) = member["SessionStart"], handlers.count == 1,
              handlers[0]["type"] == .string("command"),
              case .string(let command) = handlers[0]["command"], !command.isEmpty
        else { throw Error.invalidExpectedHooks }
        return (member, command)
    }

    static func commands(in value: JSONCValue) -> [String] {
        switch value {
        case .object(let members):
            return members.flatMap { member -> [String] in
                if JSONCValue.sameScalars(member.key, "command"), case .string(let command) = member.value {
                    return [command]
                }
                return commands(in: member.value)
            }
        case .array(let values): return values.flatMap(commands(in:))
        default: return []
        }
    }

    /// The backup only when the writer kept one, and the version another
    /// program saved while Ask Key swapped the file.
    func antigravityRollbackIncomplete(_ failure: ClientConfigFileWriter.Failure) -> Error {
        var cause = failure
        var backup: URL?
        if case .failedKeepingBackup(let underlying, let kept) = failure { (cause, backup) = (underlying, kept) }
        var preserved: URL?
        if case .interveningWriter(let kept) = cause { preserved = kept }
        return .rollbackIncomplete(file: hooksURL, backup: backup, preserved: preserved)
    }
}
