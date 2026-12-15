import CryptoKit
import Foundation
import AskKeyBroker

extension Vault {
    /// Agent-visible metadata only. This deliberately bypasses the App management
    /// session while still requiring the App-held vault key. Component metadata
    /// is projected inside the App; private notes, values and filenames never
    /// cross the Broker directory boundary.
    public func brokerCredentialCatalog(
        now: Date = Date(),
        cancellation: BrokerCancellation? = nil
    ) throws -> [BrokerCatalogItem] {
        try beginAgentOperation()
        defer { agentAccessGate.endAgentOperation() }
        return try brokerCredentialCatalogHoldingOperation(now: now, cancellation: cancellation)
    }

    /// The catalog read for a caller that already holds an agent operation. It
    /// never enters the gate again, so a background change waiting for that
    /// operation cannot hold it.
    func brokerCredentialCatalogHoldingOperation(
        now: Date,
        cancellation: BrokerCancellation? = nil
    ) throws -> [BrokerCatalogItem] {
        let key = try requireKey()
        try cancellation?.check()
        let catalogStore = try store
        let records: [CredentialRecord]
        if let cancellation {
            records = try catalogStore.fetchAllCredentials(cancellation: cancellation)
        } else {
            records = try catalogStore.fetchAllCredentials()
        }
        try cancellation?.check()
        return try records.compactMap { record in
            try cancellation?.check()
            guard let permission = CredentialPermission(rawValue: record.permission) else {
                throw VaultError.databaseError("Credential has an unknown permission.")
            }
            guard permission != .hidden else { return nil }
            let name = try VaultCrypto.decrypt(record.encryptedDisplayName, using: key)
            let instructions = try VaultCrypto.decrypt(record.encryptedUsageInstructions, using: key)
            let group = try record.encryptedGroupName.map { try VaultCrypto.decrypt($0, using: key) }
            let environmentVariable = try record.encryptedEnvironmentVariable.map {
                try VaultCrypto.decrypt($0, using: key)
            }
            guard [name, instructions, environmentVariable, group]
                .compactMap({ $0 })
                .allSatisfy({ $0.utf8.count <= BrokerLimits.maximumFieldBytes }) else {
                throw VaultError.databaseError("Credential catalog field exceeds the Broker limit.")
            }
            guard let storedPayloadKind = CredentialPayloadKind(rawValue: record.payloadKind) else {
                throw VaultError.databaseError("Credential has an unknown payload kind.")
            }
            let payloadKind: BrokerCatalogPayloadKind = storedPayloadKind == .file ? .file : .text
            let expiresAt = try record.expiresAt.map { try parseExpiry($0) }
            let expired = expiresAt.map { $0 <= now } ?? false
            if expired {
                approvalRequests.cancelPendingForExpiry(credentialID: record.id)
                try fileDeliveryManager.get().revoke(credentialID: record.id)
            }
            return BrokerCatalogItem(
                credentialID: record.id,
                name: name,
                payloadKind: payloadKind,
                usageInstructions: instructions,
                environmentVariable: environmentVariable,
                expired: expired,
                components: try CredentialComponentMetadata.read(from: record, using: key).components.map {
                    BrokerCatalogComponent(name: $0.name, payloadKind: $0.payloadKind == .file ? .file : .text, delivery: $0.delivery)
                },
                group: group
            )
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Prepares an explicit text-only runtime delivery. Approval-tier values are
    /// never decrypted until every operation in the requested set is approved.
    public func brokerTextCredentials(
        for request: BrokerTextRunRequest,
        cancellation: BrokerCancellation
    ) throws -> BrokerTextCredentialResolution {
        try beginAgentOperation()
        var ownsAgentOperation = true
        defer { if ownsAgentOperation { agentAccessGate.endAgentOperation() } }
        let deliveryPolicy = try savedAgentAccessPolicyState().policy
        try cancellation.check()
        guard request.declarationsAreValid else { throw BrokerTextRuntimeError.invalidRequest }
        // The runtime resolves before asking and spawns what it resolved;
        // a direct caller gets the same lookup here.
        let executable = try request.resolvedExecutable ?? BrokerRunExecutableResolver.resolve(request)
        let key = try requireKey()
        let callerName = request.sanitizedCallerName
        let callerPurpose = request.sanitizedCallerPurpose
        let executableBasename = Self.runtimeExecutableBasename(executable)
        var records: [CredentialRecord] = []
        var boundMetadata: [String: CredentialComponentMetadata] = [:]
        var asking: [(record: CredentialRecord, trustedName: String, expiresAt: Date?)] = []
        var consumptions: [BrokerApprovalConsumption] = []
        var pending: [BrokerApprovalTicket] = []

        for name in request.credentialNames {
            try cancellation.check()
            let displayName = try CredentialName.displayName(from: name)
            let index = CredentialIndex.hash(
                normalizedName: CredentialName.normalized(displayName),
                vaultKey: key
            )
            guard let record = try store.fetchCredential(nameIndex: index),
                  let permission = CredentialPermission(rawValue: record.permission),
                  permission != .hidden,
                  CredentialPayloadKind(rawValue: record.payloadKind) != nil else {
                recordHiddenCredentialGuess(callerHint: callerName, declaredPurpose: callerPurpose)
                throw VaultError.credentialUnavailable
            }
            let trustedName = try VaultCrypto.decrypt(record.encryptedDisplayName, using: key)
            let expiresAt = try record.expiresAt.map { try parseExpiry($0) }
            guard expiresAt.map({ $0 > Date() }) ?? true else {
                recordCredentialAccess(.init(
                    timestamp: currentDate,
                    credentialID: record.id,
                    operation: .runtimeRead,
                    result: .failed,
                    callerHint: callerName,
                    declaredPurpose: callerPurpose,
                    executableBasename: executableBasename
                ))
                approvalRequests.cancelPendingForExpiry(credentialID: record.id)
                try fileDeliveryManager.get().revoke(credentialID: record.id)
                throw VaultError.credentialUnavailable
            }
            records.append(record)
            boundMetadata[record.id] = try? CredentialComponentMetadata.read(from: record, using: key)
            if permission == .ask { asking.append((record, trustedName, expiresAt)) }
        }
        // A denied mapping anywhere in the request refuses all of it before
        // any approval is submitted or any timed allowance is used (ADR 0017).
        try DeliveryEnvironmentPolicy.checkDelivery(boundMetadata.values.flatMap {
            $0.components.compactMap(\.delivery.environmentVariable)
        })
        for (record, trustedName, expiresAt) in asking {
            try cancellation.check()
            let metadata = boundMetadata[record.id]
            let binding = try RuntimeReadApprovalBinding(request: request, executable: executable,
                                                         credentialID: record.id, metadata: metadata)
            let approvalRequest = BrokerApprovalOperationRequest(
                operationID: SHA256.hash(data: Data("\(request.operationID):\(record.id)".utf8))
                    .map { String(format: "%02x", $0) }.joined(),
                credentialID: record.id,
                targetID: record.id,
                operation: .read,
                payloadDigest: try binding.payloadDigest(),
                credentialName: trustedName,
                callerName: callerName,
                callerPurpose: callerPurpose,
                display: runtimeApprovalDisplay(for: request, executable: executable, record: record, metadata: metadata),
                readProjectionDigest: binding.metadataDigest
            )
            let ticket = try approvalRequests.submit(
                approvalRequest,
                trustedCredentialDeadline: expiresAt.map(BrokerCredentialDeadline.expiresAt) ?? .none,
                trustedCredentialName: trustedName,
                groupAllowanceSnapshot: try? groupAllowanceSnapshot(for: record, key: key)
            )
            switch ticket.state {
            case .approved:
                consumptions.append(.init(
                    requestID: ticket.requestID,
                    capability: ticket.capability,
                    operationRequest: approvalRequest
                ))
            case .pending:
                pending.append(ticket)
            default:
                throw VaultError.credentialUnavailable
            }
        }
        if !pending.isEmpty { return .approvalRequired(pending) }
        let runtimeAuthorization = try approvalRequests.consumeForRuntime(consumptions)
        var fileDeliveries: [FileDelivery] = []
        let credentials: [BrokerTextCredential]
        do {
            credentials = try records.flatMap { record -> [BrokerTextCredential] in
                let components = try credentialComponents(from: record, key: key)
                guard CredentialComponentMetadata(components: components) == boundMetadata[record.id] else {
                    throw CredentialRecordAuthenticationError.invalidAuthentication
                }
                return try components.compactMap { component in
                    try cancellation.check()
                    switch component.delivery {
                    case .none:
                        return nil
                    case .environmentVariable(let variable):
                        guard case .text(let value) = component.value else {
                            throw VaultError.credentialUnavailable
                        }
                        return BrokerTextCredential(environmentVariable: variable, value: value)
                    case .temporaryFile(let variable):
                        let bytes: Data
                        switch component.value {
                        case .text(let text): bytes = Data(text.utf8)
                        case .file(_, let value): bytes = value
                        }
                        let expiry = try record.expiresAt.map { try parseExpiry($0) }
                        let delivery = try fileDeliveryManager.get().materialize(
                            credentialID: record.id, bytes: bytes, expiresAt: expiry,
                            authorization: runtimeAuthorization
                        )
                        fileDeliveries.append(delivery)
                        return BrokerTextCredential(environmentVariable: variable, value: delivery.url.path)
                    }
                }
            }
        } catch {
            fileDeliveries.forEach { $0.finish() }
            throw error
        }
        let gate = agentAccessGate
        let credentialDeadline = try records.compactMap { record in
            try record.expiresAt.map { try parseExpiry($0) }
        }.min()
        let spawnDeadline = ([credentialDeadline, runtimeAuthorization?.expiresAt].compactMap { $0 }
            + fileDeliveries.map(\.expiresAt)).min()
        let completedFileDeliveries = fileDeliveries
        let lease = BrokerTextDeliveryLease(
            beginSpawnAuthorization: {
                try gate.beginSpawnAuthorization(validating: {
                    try self.revalidateAgentAccessPolicy()
                    guard try self.savedAgentAccessPolicyState().policy.deliveryRules == deliveryPolicy.deliveryRules else {
                        throw BrokerProviderError.requestRejected
                    }
                })
            },
            validate: {
                try cancellation.check()
                guard records.allSatisfy({ record in
                    guard let value = record.expiresAt else { return true }
                    return ((try? self.parseExpiry(value))?.timeIntervalSinceNow ?? -1) > 0
                }) else {
                    throw BrokerProviderError.requestRejected
                }
            },
            endSpawnAuthorization: { gate.endSpawnAuthorization() },
            spawnDeadline: spawnDeadline,
            runtimeAuthorization: runtimeAuthorization,
            finish: { gate.endAgentOperation() },
            cleanup: { completedFileDeliveries.forEach { $0.finish() } }
        )
        for record in records {
            recordCredentialAccess(.init(
                timestamp: currentDate,
                credentialID: record.id,
                operation: .runtimeRead,
                result: .allowed,
                callerHint: callerName,
                declaredPurpose: callerPurpose,
                executableBasename: executableBasename,
                deviceName: runtimeAuthorization?.approvingDeviceNames[record.id]
            ))
        }
        ownsAgentOperation = false
        return .resolved(
            credentials: credentials,
            resolvedRequestCount: records.count,
            deliveryLease: lease
        )
    }

    private func runtimeApprovalDisplay(
        for request: BrokerTextRunRequest,
        executable: BrokerRunExecutable,
        record: CredentialRecord,
        metadata: CredentialComponentMetadata?
    ) -> BrokerApprovalOperationRequest.Display {
        var environmentVariables: [String]?
        var temporaryFileVariables: [String]?
        var components: [BrokerCatalogComponent]?
        // Unavailable metadata must not prevent submitting an approval that can
        // be denied. Catalog and post-approval delivery still fail closed.
        if let metadata {
            if record.payloadKind == CredentialPayloadKind.bundle.rawValue {
                components = metadata.components.filter { $0.delivery.environmentVariable != nil }.map {
                    let delivery: CredentialComponentDelivery
                    switch $0.delivery {
                    case .environmentVariable(let variable): delivery = .environmentVariable(Self.escapedDisplayText(variable))
                    case .temporaryFile(let variable): delivery = .temporaryFile(Self.escapedDisplayText(variable))
                    case .none: delivery = .none
                    }
                    return BrokerCatalogComponent(name: Self.escapedDisplayText($0.name),
                        payloadKind: $0.payloadKind == .file ? .file : .text, delivery: delivery)
                }
            }
            environmentVariables = metadata.components.compactMap {
                if case .environmentVariable(let variable) = $0.delivery { return Self.escapedDisplayText(variable) }
                return nil
            }
            temporaryFileVariables = metadata.components.compactMap {
                if case .temporaryFile(let variable) = $0.delivery { return Self.escapedDisplayText(variable) }
                return nil
            }
        }
        let directory = request.workingDirectory.map { path in
            Self.escapedDisplayText(Self.homeAbbreviated(path) ?? path)
        }
        // The resolved absolute path replaces `command[0]` as typed, so the
        // card names the file that will run.
        return .init(
            commandLine: ([Self.displayedExecutablePath(executable.path)]
                + request.command.dropFirst().map(Self.shellQuotedDisplayArgument)).joined(separator: " "),
            workingDirectory: directory,
            executableBasename: Self.runtimeExecutableBasename(executable),
            environmentVariables: environmentVariables,
            temporaryFileVariables: temporaryFileVariables,
            components: components
        )
    }

    private static func runtimeExecutableBasename(_ executable: BrokerRunExecutable) -> String {
        let escaped = escapedDisplayText(executable.name)
        guard escaped.count > 64 else { return escaped }
        return String(escaped.prefix(32)) + "…" + String(escaped.suffix(31))
    }

    /// The path after the current user's home as `~…`, as the working
    /// directory is shown; nil outside home. Absolute paths always start
    /// with `/`, so a leading `~` can only come from here.
    private static func homeAbbreviated(_ path: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        guard path.hasPrefix(home + "/") else { return nil }
        return "~" + path.dropFirst(home.count)
    }

    /// Shell-quoted like an argument, with `~/` left unquoted so it still
    /// reads as the home directory.
    private static func displayedExecutablePath(_ path: String) -> String {
        guard let abbreviated = homeAbbreviated(path), abbreviated.count > 2 else {
            return shellQuotedDisplayArgument(path)
        }
        return "~/" + shellQuotedDisplayArgument(String(abbreviated.dropFirst(2)))
    }

    private static func shellQuotedDisplayArgument(_ value: String) -> String {
        if value.unicodeScalars.contains(where: displayControlCharacter) {
            return "$'" + escapedDisplayText(value).replacingOccurrences(of: "'", with: "\\'") + "'"
        }
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./:@%+=,-")
        if !value.isEmpty, value.unicodeScalars.allSatisfy({ safe.contains($0) }) { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func displayControlCharacter(_ scalar: Unicode.Scalar) -> Bool {
        CharacterSet.controlCharacters.contains(scalar) || CharacterSet.newlines.contains(scalar)
    }

    private static func escapedDisplayText(_ value: String) -> String {
        value.unicodeScalars.map { scalar -> String in
            switch scalar.value {
            case 0x5c: return "\\\\"
            case 0x0a: return "\\n"
            case 0x0d: return "\\r"
            case 0x09: return "\\t"
            default:
                if displayControlCharacter(scalar) {
                    // Byte escapes preserve UTF-8 in both macOS Bash and zsh;
                    // the system Bash does not support Unicode ANSI-C escapes.
                    return String(scalar).utf8.map { String(format: "\\x%02x", $0) }.joined()
                }
                return String(scalar)
            }
        }.joined()
    }
}
