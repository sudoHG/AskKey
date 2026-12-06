import AskKeyBroker
import AskKeyDevices
import AskKeyVault
import Foundation

/// The approval messages an iPhone sends the Mac, how a verified decision is
/// applied, and how every approver learns how a request ended (ADR 0014 →
/// Verifying and applying a decision, Closed messages).
extension DeviceCoordinator {
    /// How often a decision is tried against the Vault and the Broker before
    /// its failure counts as "not applied".
    static let applyAttempts = 3

    /// The handler `AskKeyDevices` calls with every verified kind 10–13
    /// message, after it checked the envelope, the payload, the pairing ID and
    /// the approval-key signature (checks 1, 3 and 6). The Mac accepts only
    /// a decision or a receipt.
    func handleApprovalMessage(_ message: VerifiedApprovalMessage) async -> ApprovalMessageHandling {
        switch message.message {
        case .decision(let decision):
            return await handleRemoteDecision(message, decision)
        case .receipt(let receipt):
            return handleReceipt(message, receipt)
        case .request, .closed:
            return .refused(.unexpectedKind)
        }
    }

    // MARK: Decisions

    /// Checks 2, 4 and 5 against the outstanding entry, then consumes it and
    /// applies the decision through the Vault. A decision that fails a check
    /// is refused without effect and leaves the entry as it was.
    func handleRemoteDecision(_ message: VerifiedApprovalMessage,
                              _ decision: ApprovalDecision) async -> ApprovalMessageHandling {
        guard let (requestID, index) = outstandingEntry(where: {
            $0.approverID == message.senderID && $0.responseID == message.messageID
        }), var track = remoteRequests[requestID] else { return .refused(.bindingMismatch) }
        let entry = track.entries[index]
        guard !entry.decided, entry.pairingID == message.pairingID,
              Self.digestsMatch(decision.requestDigest, entry.requestDigest), entry.offers.contains(decision.code),
              decision.code != .timedAllowance || decision.durationCeiling == entry.timedDuration,
              let code = BrokerRemoteDecisionCode(rawValue: decision.code.rawValue) else {
            return .refused(.bindingMismatch)
        }
        // All six checks passed: the entry is consumed whatever the Broker does.
        track.entries[index].decided = true
        track.applying += 1
        remoteRequests[requestID] = track
        let result = await applyRemoteDecision(code, ceiling: decision.durationCeiling, entry: entry,
                                               pending: track.pending, deviceName: message.sender.displayName)
        finishRemoteDecision(result, code: decision.code, entry: entry, requestID: requestID,
                             deviceName: message.sender.displayName)
        return .processed
    }

    enum RemoteApplyResult {
        case outcome(BrokerRemoteDecisionOutcome)
        case failed
    }

    /// Runs the Vault entry off the main actor. A brief failure, one the
    /// Broker did not report as final, is tried again.
    private func applyRemoteDecision(_ code: BrokerRemoteDecisionCode, ceiling: UInt64, entry: OutstandingRemoteRequest,
                                     pending: BrokerPendingApproval, deviceName: String) async -> RemoteApplyResult {
        let vault = self.vault
        let sleep = environment.sleep
        let attempts = Self.applyAttempts
        let retryDelay = 0.2
        return await Task.detached(priority: .userInitiated) {
            for attempt in 1...attempts {
                do {
                    return .outcome(try vault.decideRemoteAgentApproval(
                        requestID: pending.requestID, capability: pending.capability, operationRequest: pending.request,
                        approver: entry.approverID, pairingID: entry.pairingID, generation: entry.generation,
                        permit: entry.permit, deviceName: deviceName, code: code, durationCeiling: TimeInterval(ceiling)))
                } catch is BrokerApprovalError {
                    return .failed
                } catch {
                    if attempt < attempts { try? await sleep(retryDelay) }
                }
            }
            return .failed
        }.value
    }

    /// Sends the deciding approver its outcome and closes the request for
    /// the others once it left pending.
    func finishRemoteDecision(_ result: RemoteApplyResult, code: ApprovalDecisionCode,
                                      entry: OutstandingRemoteRequest, requestID: String, deviceName: String) {
        guard var track = remoteRequests[requestID],
              track.entries.contains(where: { $0.responseID == entry.responseID && $0.decided }) else {
            // The account changed or the services stopped meanwhile; nothing is sent.
            return
        }
        track.applying -= 1
        track.entries.removeAll { $0.responseID == entry.responseID }
        remoteRequests[requestID] = track
        switch result {
        case .outcome(.applied(_, let grantedSeconds)):
            track.appliedBy = entry.pairingID
            remoteRequests[requestID] = track
            enqueueClosed(.applied, appliedCode: code, appliedDuration: code == .timedAllowance ? grantedSeconds : 0,
                          for: entry)
            lastRemoteDecision = RemoteAppliedDecision(requestID: requestID, deviceName: deviceName, approved: code != .deny)
            requestLeftPending(requestID, state: code == .deny ? .denied : .approved)
        case .outcome(.notPending(let state, let decidedBy)):
            enqueueClosed(RemoteClosedOutcome.outcome(for: state, decidedByApprover: decidedBy != nil), for: entry)
            requestLeftPending(requestID, state: state)
        case .outcome(.approverInactive):
            // The flag is gone or the set no longer holds this generation: the
            // approver's other requests end too.
            enqueueClosed(.cancelled, for: entry)
            closeRemoteRequests(of: entry.approverID, pairingID: entry.pairingID, generation: entry.generation)
        case .outcome(.notApplicable), .failed:
            let state = brokerState(of: track)
            guard state == .pending else {
                enqueueClosed(RemoteClosedOutcome.outcome(for: state, decidedByApprover: track.appliedBy != nil), for: entry)
                requestLeftPending(requestID, state: state)
                break
            }
            // Never turned into another decision: outcome 6, then a
            // replacement with the current offers and the original deadline.
            enqueueClosed(.notApplied, for: entry)
            sendReplacement(requestID, for: entry)
        }
        // A request that left pending while this decision was applied
        // closes now for the approvers that still have it open.
        if remoteRequests[requestID]?.ended != nil { requestLeftPending(requestID) }
        publishRemoteStatus()
        startRemoteLoopIfNeeded()
    }

    /// Seals the replacement in the same step that removed its predecessor,
    /// so it takes the predecessor's place in the limit, to the approver's
    /// entry as held at sealing while the device is still an active approver.
    private func sendReplacement(_ requestID: String, for predecessor: OutstandingRemoteRequest) {
        guard var track = remoteRequests[requestID], track.ended == nil, track.phase == .sent,
              listedDevices.contains(where: {
                  $0.deviceID == predecessor.approverID && $0.pairingID == predecessor.pairingID && $0.activeApprover
              }),
              let generation = vault.approvalRequests.activeApproverGeneration(pairingID: predecessor.pairingID.rawValue),
              let content = sendableContent(for: track),
              let responseID = seal(content, into: &track, for: predecessor.recipient, generation: generation) else { return }
        remoteRequests[requestID] = track
        Task { [weak self] in await self?.transmitRemoteRequest(requestID, responseID: responseID) }
    }

    /// The request's state now; an entry the Broker no longer holds ended by
    /// expiry if its deadline passed, otherwise by cancellation.
    func brokerState(of track: RemoteRequestTrack) -> BrokerRequestState {
        if let state = try? vault.approvalRequests.status(requestID: track.requestID, capability: track.pending.capability) {
            return state
        }
        return track.deadline.map { now >= $0 } == true ? .expired : .cancelled
    }

    // MARK: Receipts

    /// A receipt marks its request delivered; it needs an outstanding entry
    /// for its sender whose receipt ID and request digest it matches.
    func handleReceipt(_ message: VerifiedApprovalMessage, _ receipt: ApprovalReceipt) -> ApprovalMessageHandling {
        guard let (requestID, index) = outstandingEntry(where: {
            $0.approverID == message.senderID && $0.receiptID == message.messageID
        }), var track = remoteRequests[requestID] else { return .refused(.bindingMismatch) }
        guard track.entries[index].pairingID == message.pairingID,
              Self.digestsMatch(receipt.requestDigest, track.entries[index].requestDigest) else {
            return .refused(.bindingMismatch)
        }
        if track.entries[index].deliveredAt == nil {
            track.entries[index].deliveredAt = now
            remoteRequests[requestID] = track
            publishRemoteStatus()
        }
        return .processed
    }

    // MARK: Closing

    /// The request left pending: every approver that still has it open gets
    /// the outcome that ended it, once no decision for it is being applied.
    func requestLeftPending(_ requestID: String, state known: BrokerRequestState? = nil) {
        guard var track = remoteRequests[requestID] else { return }
        let state = known ?? track.ended ?? brokerState(of: track)
        guard state != .pending else { return }
        track.ended = state
        guard track.applying == 0 else {
            remoteRequests[requestID] = track
            return
        }
        for entry in track.entries {
            enqueueClosed(RemoteClosedOutcome.outcome(for: state, decidedByApprover: track.appliedBy != nil), for: entry)
        }
        remoteRequests[requestID] = nil
        publishRemoteStatus()
        updateRemoteActivity()
    }

    /// Ends one approver's outstanding requests with outcome 5 after it was
    /// removed, paired again or found inactive; for an inactive
    /// generation, only the requests sealed under it. Entries whose decision
    /// is being applied keep their own outcome.
    func closeRemoteRequests(of device: DeviceID, pairingID: PairingID, generation: UInt64? = nil) {
        func closes(_ entry: OutstandingRemoteRequest) -> Bool {
            entry.belongs(to: device, pairingID: pairingID) && !entry.decided
                && generation.map { $0 == entry.generation } != false
        }
        for (requestID, var track) in remoteRequests {
            let closing = track.entries.filter(closes)
            guard !closing.isEmpty else { continue }
            for entry in closing { enqueueClosed(.cancelled, for: entry) }
            track.entries.removeAll(where: closes)
            remoteRequests[requestID] = track
        }
        publishRemoteStatus()
        updateRemoteActivity()
    }

    /// Seals a closing message to the entry held at sealing and sends it,
    /// retried with the same bytes until its transport expiry. Nothing is
    /// sent while the account is unavailable.
    func enqueueClosed(_ outcome: ApprovalClosedOutcome, appliedCode: ApprovalDecisionCode? = nil,
                       appliedDuration: UInt64 = 0, for entry: OutstandingRemoteRequest) {
        guard let services, account == .available else { return }
        let sealed: SealedDeviceMessage
        do {
            sealed = try services.messenger.sealer.sealApprovalClosed(
                outcome, appliedCode: appliedCode, appliedDuration: min(appliedDuration, 7_200),
                requestDigest: entry.requestDigest, to: entry.recipient)
        } catch {
            environment.log(.closedMessageNotSealed)
            return
        }
        let permit = outcome == .cancelled && vault.deviceAccess.isRevoked(entry.pairingID)
            ? try? entry.permit.removalNotice(for: entry.pairingID) : entry.permit
        guard let permit, permit.isValid else { return }
        closedMessages[sealed.messageID] = PendingClosedMessage(permit: permit, envelope: sealed.envelope, retryAt: nil)
        Task { [weak self] in await self?.transmitClosedMessage(sealed.messageID) }
    }

    func transmitClosedMessage(_ messageID: MessageID) async {
        guard let services, var message = closedMessages[messageID] else { return }
        message.retryAt = nil
        closedMessages[messageID] = message
        let lifecycle = self.lifecycle
        var retryAt: Date?
        do {
            try await services.inbox.send(message.envelope, permit: message.permit)
        } catch DeviceTransportError.rateLimited(let retryAfter) {
            retryAt = now.addingTimeInterval(max(retryAfter ?? 0, Self.remoteRetryInterval))
        } catch {
            retryAt = now.addingTimeInterval(Self.remoteRetryInterval)
        }
        guard lifecycle == self.lifecycle, closedMessages[messageID] != nil else { return }
        if let retryAt, retryAt < message.envelope.expiresAt {
            closedMessages[messageID]?.retryAt = retryAt
            startRemoteLoopIfNeeded()
        } else {
            closedMessages[messageID] = nil
        }
    }

    // MARK: Revocation

    /// The removal hook `AskKeyDevices` calls before any removal of `entry`
    /// commits: a removal here, an unpair notice, an undone pairing or
    /// pairing again. The device leaves the Broker's set first; then its
    /// requests close (ADR 0014 → Revocation). A removed pairing ID never
    /// joins the set again, so an addition that runs after this, before the
    /// write commits, cannot bring it back.
    func deviceWillBeRemoved(_ entry: PairedDevice) {
        vault.deviceAccess.revoke(entry.pairingID)
        closeRemoteRequests(of: entry.deviceID, pairingID: entry.pairingID)
    }

    // MARK: Helpers

    func outstandingEntry(where matches: (OutstandingRemoteRequest) -> Bool) -> (String, Int)? {
        for (requestID, track) in remoteRequests {
            if let index = track.entries.firstIndex(where: matches) { return (requestID, index) }
        }
        return nil
    }

    static func digestsMatch(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
}
