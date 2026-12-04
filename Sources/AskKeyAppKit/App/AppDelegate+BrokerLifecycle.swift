import AppKit
import AskKeyBroker
import AskKeyVault

extension AppDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if ManagementAuthenticationSubprocess.startIfRequested() { return }
        defer {
            AppRuntimeState.libraryActivation.install { [weak self] in self?.openManagementWindow() }
        }
        NotificationCenter.default.addObserver(
            forName: .askKeyAgentAccessPolicyDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.vault.refreshAgentAccessPauseState() }
        }
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        launchSource = AppLaunchSource(event: launchEvent, arguments: CommandLine.arguments)
        launchSource.log(event: launchEvent)
        ensureManagementWindow()
        _ = managementDockPolicy.handle(
            .launch(isActive: launchSource == .active)
        )
        let presentation = AppLaunchPresentation.plan(for: launchSource)
        presentation.apply(
            setActivationPolicy: { [weak self] _ in
                self?.scheduleManagementDockPolicyApplication()
            },
            activateApplication: { NSApp.activate(ignoringOtherApps: true) },
            hideMainWindow: { [weak self] in self?.hideManagementWindow() },
            isStillInBackground: { [weak self] in self.map { $0.launchSource != .active } ?? false }
        )
        if launchSource == .active {
            managementWindow?.makeKeyAndOrderFront(nil)
        }
        if let didStart = AppRuntimeState.configuration.didStart {
            setupWindowBehavior()
            setupStatusItemMenu()
            setupApprovalQueue()
            AppRuntimeState.configuration.prepareServices?()
            startBroker()
            setupDeviceServices()
            didStart()
            return
        }
        recycleBinCleanupTimer = Timer.scheduledTimer(withTimeInterval: 60 * 60, repeats: true) { _ in
            guard !Vault.shared.isLocked else { return }
            do {
                try Vault.shared.purgeExpiredRecycledCredentials()
            } catch {
                NSLog("AskKey: scheduled recycle-bin cleanup failed: \(error.localizedDescription)")
            }
        }
        setupApprovalQueue()
        vault.retryBrokerStart = { [weak self] in self?.retryBrokerStart() }
        startBroker()
        if brokerServer != nil {
            do { try Vault.shared.purgeExpiredRecycledCredentials() }
            catch { vault.errorMessage = "Ask Key could not clean up expired recycled credentials." }
        }
        if AppRuntimeState.configuration.startClient?() == true { return }
        setupHotkey()
        setupWindowBehavior()
        setupStatusItemMenu()
        setupSoftwareUpdates()
        setupDeviceServices()
        postLaunchProblemReminderIfNeeded()
        NotificationCenter.default.addObserver(
            forName: .hotkeyShortcutChanged, object: nil, queue: .main
        ) { [weak self] note in
            guard let id = note.object as? String else { return }
            Task { @MainActor [weak self] in
                self?.hotkeyManager.register(GlobalHotkeyManager.Shortcut.fromID(id))
            }
        }
    }

    /// A launch kept in the menu bar (#307) would show these problems only in
    /// the menu bar popover, so it posts one notification instead.
    private func postLaunchProblemReminderIfNeeded() {
        guard let problem = LaunchProblemReminder.problem(
            launch: launchSource,
            brokerRunning: brokerServer != nil,
            keychainConflict: vault.agentAccessKeychainConflict != nil
                || vault.agentAccessPolicySaveFailure?.keychainConflict != nil,
            needsResume: vault.agentAccessPolicyNeedsRecovery
        ) else { return }
        problem.post()
    }

    // The public socket is the versioned, allow-listed Broker. Its providers expose
    // only Agent-safe projections; App-only Vault operations never enter the wire
    // protocol.
    private func startBroker() {
        guard brokerServer == nil else { return }
        do { try Vault.shared.setAgentAccessPolicyOwnership(false) }
        catch { presentBrokerRuntimeFailure(error); return }
        let topology = OfficialInstallTopology.decide(
            bundleURL: Bundle.main.bundleURL,
            isDevelopmentBuild: VaultConfiguration.isDevelopmentBuild
        )
        guard OfficialInstallTopology.allowsOfficialRuntime(topology) else {
            vault.errorMessage = OfficialInstallCopy.message(for: topology)
            NSLog("AskKey: official runtime disabled because the installation topology is invalid")
            brokerServer?.stop()
            brokerServer = nil
            return
        }
        // Erase recovery can delete the library folder, which holds the
        // socket and the staging folder, so it runs before either exists.
        do {
            try Vault.shared.recoverInterruptedLocalErase()
        } catch {
            if error as? LocalVaultEraseError == .unverifiedJournal {
                vault.presentUnverifiedLocalErase()
            } else {
                vault.errorMessage = "Ask Key could not prepare Agent access. Open the app to review the vault state."
            }
            NSLog("AskKey: broker disabled until the local erase journal is resolved")
            return
        }
        if AppRuntimeState.configuration.didStart == nil {
            CredentialExpiryReminderController.shared.onAuthorizationFailure = { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.vault.errorMessage = message
                }
            }
            CredentialExpiryReminderController.shared.start()
        }
        let fileWrites: BrokerFileWriteCoordinator
        let socketURL: URL
        do {
            socketURL = try BrokerConfiguration.resolvedSocketURL()
            fileWrites = try BrokerFileWriteCoordinator(
                stagingDirectory: socketURL
                    .deletingLastPathComponent()
                    .appendingPathComponent("file-write-staging", isDirectory: true),
                approvals: Vault.shared.approvalRequests,
                authenticateReveal: { Self.authenticateFileReveal() },
                commitFrozenFile: { [weak self] file in
                    try Vault.shared.commitAgentFileWrite(file)
                    Task { @MainActor [weak self] in self?.vault.refreshCredentialSummary() }
                },
                submitFrozenApproval: { credentialID, expectedDigest, request in
                    do {
                        return try Vault.shared.submitFileWriteApprovalIfCurrent(
                            credentialID: credentialID,
                            expectedPreviousDigest: expectedDigest,
                            request: request
                        )
                    } catch VaultError.agentAccessPaused {
                        throw BrokerProviderError.agentAccessPaused
                    } catch VaultError.credentialUnavailable {
                        throw BrokerProviderError.requestRejected
                    }
                },
                normalizeCreateTarget: {
                    try Vault.shared.normalizeAgentCreateCredentialName($0)
                },
                resolvePreviousDigest: { credentialID in
                    do {
                        return try Vault.shared.brokerFileContentDigest(
                            credentialID: credentialID
                        )
                    } catch VaultError.agentAccessPaused {
                        throw BrokerProviderError.agentAccessPaused
                    } catch VaultError.credentialUnavailable {
                        throw BrokerProviderError.requestRejected
                    }
                },
                completedFileCommit: { requestID, capability, expectedDigest in
                    try Vault.shared.completedAgentFileWrite(requestID: requestID,
                        capability: capability, expectedDigest: expectedDigest)
                }
            )
            fileWriteCoordinator = fileWrites
        } catch {
            presentBrokerRuntimeFailure(error)
            return
        }
        // Calls that run, deliver or write are counted so an update relaunch waits for them.
        let activity = agentActivity
        let textRuntime = BrokerTextRuntime(resolveCredentials: { request, cancellation in
            do {
                return try Vault.shared.brokerTextCredentials(for: request, cancellation: cancellation)
            } catch VaultError.agentAccessPaused {
                throw BrokerProviderError.agentAccessPaused
            } catch VaultError.credentialUnavailable {
                throw BrokerProviderError.requestRejected
            }
        })
        let handler = BrokerRequestHandler(
            catalog: {
                do {
                    let catalog = try Vault.shared.brokerCredentialCatalog(cancellation: $0)
                    Vault.shared.recordCredentialAccess(.init(
                        timestamp: Date(), credentialID: nil, operation: .catalog,
                        result: .allowed, callerHint: nil, declaredPurpose: nil
                    ))
                    return catalog
                } catch VaultError.agentAccessPaused {
                    Vault.shared.recordCredentialAccess(.init(
                        timestamp: Date(), credentialID: nil, operation: .catalog,
                        result: .denied, callerHint: nil, declaredPurpose: nil
                    ))
                    throw BrokerProviderError.agentAccessPaused
                }
            },
            catalogGroups: { try Vault.shared.brokerCredentialGroups(cancellation: $0) },
            requestStatus: { requestID, capability in
                if let completed = try Vault.shared.committedAgentFileWriteStatus(
                    requestID: requestID, capability: capability) {
                    return completed
                }
                do {
                    return try Vault.shared.approvalRequests.status(
                        requestID: requestID,
                        capability: capability
                    )
                } catch BrokerApprovalError.requestNotFound {
                    return Vault.shared.brokerRequests.status(
                        requestID: requestID,
                        capability: capability
                    )
                }
            },
            cancelRequest: { requestID, capability in
                do {
                    return try Vault.shared.approvalRequests.cancel(
                        requestID: requestID,
                        capability: capability
                    )
                } catch BrokerApprovalError.requestNotFound {
                    return Vault.shared.brokerRequests.cancel(
                        requestID: requestID,
                        capability: capability
                    )
                }
            },
            textRun: { request, descriptors, cancellation in
                activity.beginCall(); defer { activity.endCall() }
                return try textRuntime.run(
                    request,
                    standardInputFD: descriptors.standardInput,
                    standardOutputFD: descriptors.standardOutput,
                    standardErrorFD: descriptors.standardError,
                    controlFD: descriptors.control,
                    cancellation: cancellation
                )
            },
            fileWrite: { request in try activity.fileWrite(request) { try fileWrites.handle(request) } },
            submitTextWrite: { request, cancellation in
                activity.beginCall(); defer { activity.endCall() }
                try cancellation.check()
                return try mapAgentTextWriteProviderError {
                    try Vault.shared.requestAgentTextWrite(request, fileResolver: { reference in
                        try fileWrites.resolveComponent(reference, operationID: request.operationID)
                    })
                }
            },
            commitTextWrite: { [weak self] request, requestID, capability in
                activity.beginCall(); defer { activity.endCall() }
                let result: AgentTextWriteResult
                do {
                    result = try mapAgentTextWriteProviderError(onMaterialTooLarge: { [weak self] in
                        Task { @MainActor [weak self] in self?.presentAgentWriteMaterialTooLarge() }
                    }) {
                        try Vault.shared.commitAgentTextWrite(
                            request,
                            requestID: requestID,
                            capability: capability
                        )
                    }
                } catch VaultError.agentWriteNameUnavailable {
                    Task { @MainActor [weak self] in
                        self?.presentAgentWriteNameUnavailable()
                    }
                    throw VaultError.agentWriteNameUnavailable
                }
                Task { @MainActor [weak self] in self?.vault.refreshCredentialSummary() }
                return result
            },
            cancelTextWrite: { operationID, requestID, capability in
                activity.beginCall(); defer { activity.endCall() }
                return try mapAgentTextWriteProviderError {
                    try Vault.shared.cancelAgentTextWrite(
                        operationID: operationID,
                        requestID: requestID,
                        capability: capability
                    )
                }
            }
        )
        let server = BrokerSocketServer(
            socketPath: BrokerConfiguration.socketURL.path,
            handler: handler
        )
        server.setOwnershipLossHandler {
            try? Vault.shared.validateAgentAccessPolicyOwnership()
        }
        do {
            try server.start()
            try Vault.shared.setAgentAccessPolicyOwnership(true, validateOwnership: { [weak server] in
                server?.ownsSocketPath == true
            }, onRevocation: { [weak self, weak server] error in
                server?.stop()
                Task { @MainActor [weak self, weak server] in
                    guard let self, let server, self.brokerServer === server else { return }
                    self.brokerServer = nil
                    self.fileWriteCoordinator = nil
                    self.vault.presentBrokerOwnershipRevocation(error)
                    self.vault.refreshAgentAccessPauseState()
                }
            })
            do {
                // Recovers an interrupted erase first; an unverified erase
                // journal keeps Agent access stopped until the owner chooses.
                try Vault.shared.prepareAgentRuntime()
            } catch {
                server.stop()
                try? Vault.shared.setAgentAccessPolicyOwnership(false)
                if error as? LocalVaultEraseError == .unverifiedJournal {
                    vault.presentUnverifiedLocalErase()
                } else if error is VaultBootstrapError {
                    vault.errorMessage = UserFacingCopy.message(for: error)
                } else {
                    vault.errorMessage = "Ask Key could not prepare Agent access. Open the app to review the vault state."
                }
                NSLog("AskKey: broker disabled because the vault store is unavailable: \(error.localizedDescription)")
                return
            }
            brokerServer = server
            vault.clearBrokerRuntimeFailure()
            vault.refreshAgentAccessPauseState()
        } catch {
            server.stop()
            try? Vault.shared.setAgentAccessPolicyOwnership(false)
            presentBrokerRuntimeFailure(error)
        }
    }

    private func presentBrokerRuntimeFailure(_ error: Error) {
        vault.presentBrokerRuntimeFailure(error)
        vault.retryBrokerStart = { [weak self] in
            self?.retryBrokerStart()
        }
        NSLog("AskKey: broker runtime is unavailable")
    }

    private func retryBrokerStart() {
        if let server = brokerServer, !server.ownsSocketPath {
            try? Vault.shared.validateAgentAccessPolicyOwnership()
            server.stop()
            brokerServer = nil
            fileWriteCoordinator = nil
        }
        var recovery = BrokerRuntimeRecovery(
            isRunning: { [weak self] in self?.brokerServer != nil },
            start: { [weak self] in
                guard let self else { return }
                self.startBroker()
                if self.brokerServer == nil, self.vault.brokerRecoveryAvailable {
                    throw BrokerFileWriteError.stagingFailed
                }
            }
        )
        _ = recovery.retry()
    }

    nonisolated private static func authenticateFileReveal() -> Bool {
        return ManagementAuthenticationRunner.shared.authenticateBlocking(
            presentation: ManagementAuthenticationPresentation.current(
                reason: "View the frozen file submitted for approval"
            )
        )
    }
}

func mapAgentTextWriteProviderError<T>(onMaterialTooLarge: () -> Void = {}, _ body: () throws -> T) throws -> T {
    do {
        return try body()
    } catch BrokerApprovalError.capacityReached {
        throw BrokerProviderError.resourceExhausted
    } catch VaultError.agentWriteMaterialTooLarge {
        onMaterialTooLarge()
        throw BrokerProviderError.resourceExhausted
    } catch BrokerApprovalError.requestNotFound {
        throw BrokerProviderError.requestNotFound
    } catch BrokerApprovalError.invalidRequest,
            BrokerApprovalError.payloadMismatch,
            BrokerApprovalError.invalidDecision,
            BrokerApprovalError.alreadyConsumed {
        throw BrokerProviderError.invalidRequest
    } catch BrokerApprovalError.agentAccessPaused, VaultError.agentAccessPaused {
        throw BrokerProviderError.agentAccessPaused
    } catch VaultError.credentialUnavailable, VaultError.credentialNotFound {
        throw BrokerProviderError.requestNotFound
    } catch {
        throw error
    }
}
