import AskKeyBroker
import AskKeyDevices
import AskKeyVault
import Foundation

/// Sending eligible read requests to approvers and the schedules around them
/// (ADR 0014 → When a request goes to an approver, Sending and the return
/// path). Everything here runs on the main actor with the coordinator, so
/// the outstanding table changes without suspending between a check and its
/// effect.
extension DeviceCoordinator {
    /// An unlocked Mac sends a request still pending after this long.
    static let remoteSendDelay: TimeInterval = 20
    static let maximumOutstandingPerApprover = 16
    static let remoteRetryInterval: TimeInterval = 2
    static let remoteLoopInterval: TimeInterval = 1
    static let fastFetchInterval: TimeInterval = 1
    static let slowFetchInterval: TimeInterval = 3
    /// Known records are fetched every second while a request was sealed
    /// less than this long ago.
    static let fastFetchWindow: TimeInterval = 60
    static let namedFetchBatch = 100

    // MARK: Messenger

    func makeMessenger(identity: PairingAuthorizingIdentity, registry: PairedDeviceRegistry, inbox: any DeviceInbox,
                       clock: any DeviceClock, account: String? = nil) -> DeviceMessenger {
        DeviceMessenger(
            identity: identity, platform: .macOS, registry: registry, transport: inbox, clock: clock, upgradeAccess: vault.deviceAccess,
            approvalHandler: { [weak self] message, permit in
                guard let self, permit.isValid else { return .failed }
                return await self.handleApprovalMessage(message)
            },
            removalHook: { [weak self] entry in
                await self?.deviceWillBeRemoved(entry)
            },
            journalPublication: { @MainActor [weak self] name, pending, permit in
                guard let self, let account, self.services?.messengerAccount == account,
                      self.services?.registry === registry else { throw DeviceStorageError.servicesStopped }
                try permit.checked {
                    var state = try self.environment.inboxState.load()
                    var names = state.pendingPublications ?? []
                    if pending { names.insert(name) } else { names.remove(name) }
                    state.pendingPublications = names.isEmpty ? nil : names
                    try self.environment.inboxState.save(state)
                }
            }
        )
    }

    /// ADR 0014 → Mac App: a Mac registers for pushes once it has an
    /// identity, so one that never pairs registers none.
    func registerForRemoteNotificationsOnce() {
        guard !registeredForRemoteNotifications else { return }
        registeredForRemoteNotifications = true
        environment.registerForRemoteNotifications()
    }

    /// A local erase or an identity reset deletes the identity, so pushes
    /// stop until the next identity registers again.
    func unregisterForRemoteNotifications() {
        registeredForRemoteNotifications = false
        environment.unregisterForRemoteNotifications()
    }

    // MARK: Approvers

    /// An account change, sign-out or restriction: empties the set first,
    /// then forgets every outstanding request without sending, because
    /// nothing is sent while the account is unavailable. The flags stay.
    func suspendRemoteApproval() {
        vault.approvalRequests.removeAllActiveApprovers()
        approversLoaded = false
        forgetOutstandingRemoteRequests()
    }

    /// The requests still pending stay on the Mac, also once the account is
    /// back. Outstanding entries and closing messages lose their authority together.
    func forgetOutstandingRemoteRequests() {
        let seen = remoteRequests.mapValues { RemoteRequestTrack(pending: $0.pending, phase: .stayingOnMac) }
        dropRemoteState()
        remoteRequests = seen
    }

    /// The services stopped or were replaced. Requests still pending stay on
    /// the Mac, also once services open again, for example at the next
    /// first pairing.
    func stopRemoteApproval() {
        approversLoaded = false
        forgetOutstandingRemoteRequests()
    }

    private func dropRemoteState() {
        remoteLoopTask?.cancel()
        remoteLoopTask = nil
        remoteLoopGeneration += 1
        // A fetch still out for the dropped state no longer blocks new ones.
        remoteStateGeneration += 1
        knownRecordFetchGeneration = nil
        remoteRequests = [:]
        closedMessages = [:]
        nextKnownRecordFetch = nil
        knownRecordBackoffUntil = nil
        publishRemoteStatus()
        updateRemoteActivity()
    }

    /// Approvers on the list that are in the Broker's set, with their generations.
    func activeApprovers(in list: [PairedDevice]) -> [(device: PairedDevice, generation: UInt64)] {
        list.filter(\.activeApprover).compactMap { device in
            vault.approvalRequests.activeApproverGeneration(pairingID: device.pairingID.rawValue).map { (device, $0) }
        }
    }

    var hasActiveApprover: Bool { !activeApprovers(in: listedDevices).isEmpty }

    /// Device services ready, the list's account available, the set loaded
    /// and agent access not paused (ADR 0014 → eligibility).
    var remoteSendingAllowed: Bool {
        guard canActivateApprovers, approversLoaded else { return false }
        return (try? vault.agentAccessPolicyState().isPaused) == false
    }

    // MARK: Requests

    /// The Broker's pending requests changed, or the coordinator checks them
    /// on its schedule: new read requests are tracked, due ones are sent, and
    /// requests that left pending are closed.
    package func approvalRequestsChanged() {
        reconcileRemoteRequests()
        startRemoteLoopIfNeeded()
    }

    /// Runs also without device services, so a request pending before the
    /// first pairing is marked as staying on the Mac and never goes to the
    /// iPhone that pairing adds (ADR 0014 → When a request goes to an approver).
    func reconcileRemoteRequests() {
        let pending = vault.approvalRequests.pendingRequests()
        let pendingIDs = Set(pending.map(\.requestID))
        for requestID in remoteRequests.keys where !pendingIDs.contains(requestID) {
            // Waits while a decision for it is being applied.
            requestLeftPending(requestID)
        }
        let now = self.now
        let eligible = hasActiveApprover && remoteSendingAllowed
        for request in pending where remoteRequests[request.requestID] == nil {
            // Not eligible when the Broker created it: it stays on the Mac.
            // An eligible one is checked again when it is sealed.
            guard eligible, request.request.operation == .read, request.request.display != nil else {
                remoteRequests[request.requestID] = RemoteRequestTrack(pending: request, phase: .stayingOnMac)
                continue
            }
            if environment.isScreenUnlocked() {
                remoteRequests[request.requestID] = RemoteRequestTrack(
                    pending: request, phase: .waiting(sendAt: now.addingTimeInterval(Self.remoteSendDelay)))
            } else {
                remoteRequests[request.requestID] = RemoteRequestTrack(pending: request, phase: .sending)
                startDelivery(request.requestID)
            }
        }
        for (requestID, track) in remoteRequests {
            if case .waiting(let sendAt) = track.phase, now >= sendAt { beginWaitingDelivery(requestID) }
        }
        updateRemoteActivity()
    }

    /// The screen locked: every request still waiting goes out now.
    package func screenDidLock() {
        for (requestID, track) in remoteRequests {
            if case .waiting = track.phase { beginWaitingDelivery(requestID) }
        }
        startRemoteLoopIfNeeded()
    }

    /// A screen unlock or a wake checks an account that is not available
    /// again (#376) and fetches the known records at once.
    package func screenDidUnlockOrWake() {
        recheckAccountIfUnavailable()
        sync?.macWoke()
        syncJoin?.macWoke()
        guard !remoteRequests.isEmpty else { return }
        nextKnownRecordFetch = nil
        Task { [weak self] in await self?.remoteApprovalTick() }
    }

    private func beginWaitingDelivery(_ requestID: String) {
        guard var track = remoteRequests[requestID], case .waiting = track.phase else { return }
        track.phase = .sending
        remoteRequests[requestID] = track
        startDelivery(requestID)
    }

    private func startDelivery(_ requestID: String) {
        Task { [weak self] in await self?.deliverRemoteRequest(requestID) }
    }

    /// Seals the request once for every active approver (or only `approver`,
    /// for a replacement) and sends it. The list is read first; from the
    /// re-read of the request's status to the recorded entries nothing
    /// suspends, so a request decided on the Mac before then never leaves it.
    func deliverRemoteRequest(_ requestID: String) async {
        guard let services, remoteRequests[requestID] != nil else { return }
        let lifecycle = self.lifecycle
        let list = try? await services.registry.list()
        // The track may have ended or stayed on the Mac meanwhile.
        guard lifecycle == self.lifecycle, self.services === services, var track = remoteRequests[requestID],
              track.ended == nil, track.phase == .sending else { return }
        guard let list, let content = sendableContent(for: track) else {
            track.phase = .stayingOnMac
            remoteRequests[requestID] = track
            updateRemoteActivity()
            return
        }
        var sealed: [MessageID] = []
        for (device, generation) in activeApprovers(in: list.devices)
        where outstandingCount(for: device.deviceID) < Self.maximumOutstandingPerApprover {
            if let responseID = seal(content, into: &track, for: device, generation: generation) {
                sealed.append(responseID)
            }
        }
        track.phase = sealed.isEmpty ? .stayingOnMac : .sent
        remoteRequests[requestID] = track
        publishRemoteStatus()
        updateRemoteActivity()
        startRemoteLoopIfNeeded()
        await withTaskGroup(of: Void.self) { group in
            for responseID in sealed {
                group.addTask { await self.transmitRemoteRequest(requestID, responseID: responseID) }
            }
        }
    }

    /// What may be sealed for a track now: sending is allowed, the request
    /// is a pending read before its deadline, and the current policy gives
    /// its offers. Reads the Broker's status without suspending.
    func sendableContent(for track: RemoteRequestTrack) -> RemoteApprovalRequestContent? {
        guard remoteSendingAllowed, let deadline = track.deadline, deadline > now,
              (try? vault.approvalRequests.status(requestID: track.requestID, capability: track.pending.capability)) == .pending,
              let policy = try? vault.agentAccessPolicyState().policy else { return nil }
        return RemoteApprovalRequestContent(pending: track.pending, policy: policy)
    }

    /// Seals the request once for one approver and records its entry before
    /// anything is sent. Returns the response ID, or nil when nothing was sealed.
    func seal(_ content: RemoteApprovalRequestContent, into track: inout RemoteRequestTrack, for device: PairedDevice,
              generation: UInt64) -> MessageID? {
        guard let services, let deadline = track.deadline,
              !track.entries.contains(where: { $0.approverID == device.deviceID && !$0.decided }) else { return nil }
        do {
            let request = try services.messenger.sealer.sealApprovalRequest(
                content.display, bindingDigest: content.bindingDigest, deadline: deadline, launchTime: launchTime,
                offers: content.offers, timedDuration: content.timedDuration, to: device)
            track.entries.append(OutstandingRemoteRequest(
                recipient: device, permit: try vault.deviceAccess.permit(for: device.pairingID), generation: generation, responseID: request.request.responseID,
                receiptID: ApprovalReceipt.receiptID(for: request.request.responseID),
                requestDigest: request.requestDigest, offers: request.request.offers,
                timedDuration: request.request.timedDuration, envelope: request.sealed.envelope, sealedAt: now))
            return request.request.responseID
        } catch {
            environment.log(.remoteRequestNotSealed)
            return nil
        }
    }

    func outstandingCount(for device: DeviceID) -> Int {
        remoteRequests.values.reduce(0) { $0 + $1.entries.filter { $0.approverID == device }.count }
    }

    /// Sends a sealed request's exact bytes; a failure is retried every two
    /// seconds, or after CloudKit's retry-after, until the deadline. A first
    /// upload whose connection dropped is sent once more at once (#369).
    func transmitRemoteRequest(_ requestID: String, responseID: MessageID, firstUpload: Bool = true) async {
        guard let services, var track = remoteRequests[requestID],
              let index = track.entries.firstIndex(where: { $0.responseID == responseID }) else { return }
        let envelope = track.entries[index].envelope
        track.entries[index].delivery = .sending
        remoteRequests[requestID] = track
        let lifecycle = self.lifecycle
        var delivery = OutstandingRemoteRequest.Delivery.sent
        do {
            try await services.inbox.send(envelope, permit: track.entries[index].permit)
        } catch DeviceTransportError.connectionLost
                    where firstUpload && mayResendAtOnce(requestID, responseID: responseID, lifecycle: lifecycle) {
            // The entry stays `.sending`, so no turn of the schedule sends it too.
            await transmitRemoteRequest(requestID, responseID: responseID, firstUpload: false)
            return
        } catch DeviceTransportError.rateLimited(let retryAfter) {
            delivery = .retry(at: now.addingTimeInterval(max(retryAfter ?? 0, Self.remoteRetryInterval)))
        } catch {
            delivery = .retry(at: now.addingTimeInterval(Self.remoteRetryInterval))
        }
        guard track.entries[index].permit.isValid, lifecycle == self.lifecycle, var current = remoteRequests[requestID],
              let position = current.entries.firstIndex(where: { $0.responseID == responseID }) else { return }
        current.entries[position].delivery = delivery
        if delivery == .sent, current.entries[position].sentAt == nil { current.entries[position].sentAt = now }
        remoteRequests[requestID] = current
        publishRemoteStatus()
    }

    /// What a turn of the schedule checks before a resend: the same
    /// services, the entry still outstanding before the deadline, and the
    /// request still pending in the Broker, which may have decided or
    /// cancelled it while the upload was out, before its notification.
    private func mayResendAtOnce(_ requestID: String, responseID: MessageID, lifecycle: Int) -> Bool {
        guard lifecycle == self.lifecycle, let track = remoteRequests[requestID], track.ended == nil,
              track.deadline.map({ now < $0 }) == true, brokerState(of: track) == .pending else { return false }
        return track.entries.contains { $0.responseID == responseID && !$0.decided }
    }

    // MARK: Schedule

    /// Whether the schedule has work: a request waiting, being sealed or
    /// outstanding, or a closing message not yet saved.
    var remoteNeedsLoop: Bool {
        !closedMessages.isEmpty || remoteRequests.values.contains { track in
            switch track.phase {
            case .waiting, .sending: return true
            case .sent: return !track.entries.isEmpty
            case .stayingOnMac: return false
            }
        }
    }

    func startRemoteLoopIfNeeded() {
        updateRemoteActivity()
        guard environment.automaticPolling, remoteLoopTask == nil, remoteNeedsLoop else { return }
        let sleep = environment.sleep
        remoteLoopGeneration += 1
        let generation = remoteLoopGeneration
        remoteLoopTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await sleep(Self.remoteLoopInterval)
                guard let self, !Task.isCancelled, self.remoteNeedsLoop else { break }
                // A slow fetch must not hold back sends, retries or closing.
                await self.remoteApprovalTick(waitingForFetch: false)
            }
            // Only the current loop clears its handle.
            if self?.remoteLoopGeneration == generation { self?.remoteLoopTask = nil }
        }
    }

    /// One turn of the schedule: checks the Broker's requests, resends what
    /// failed, retries closing messages and fetches the known records when
    /// due. A send is marked before its task starts, so overlapping turns
    /// never send the same bytes twice at once.
    func remoteApprovalTick(waitingForFetch: Bool = true) async {
        guard deviceStorageIsCurrent(), canActivateApprovers else { return }
        reconcileRemoteRequests()
        let now = self.now
        for (requestID, track) in remoteRequests {
            for (index, entry) in track.entries.enumerated() where !entry.decided {
                guard case .retry(let at) = entry.delivery, at <= now, track.deadline.map({ now < $0 }) == true else { continue }
                remoteRequests[requestID]?.entries[index].delivery = .sending
                Task { [weak self] in
                    await self?.transmitRemoteRequest(requestID, responseID: entry.responseID, firstUpload: false)
                }
            }
        }
        for (messageID, message) in closedMessages {
            guard let at = message.retryAt, at <= now else { continue }
            guard now < message.envelope.expiresAt else {
                closedMessages[messageID] = nil
                continue
            }
            closedMessages[messageID]?.retryAt = nil
            Task { [weak self] in await self?.transmitClosedMessage(messageID) }
        }
        if waitingForFetch {
            await fetchKnownRecordsIfDue()
        } else {
            Task { [weak self] in await self?.fetchKnownRecordsIfDue() }
        }
        updateRemoteActivity()
    }

    /// While a request needs it, from eligibility until it is decided,
    /// closed or expires, the process activity is held.
    func updateRemoteActivity() {
        let approverExists = hasActiveApprover
        let needed = remoteRequests.values.contains { track in
            switch track.phase {
            case .waiting, .sending: return approverExists
            case .sent: return !track.entries.isEmpty
            case .stayingOnMac: return false
            }
        }
        if needed, remoteActivity == nil {
            remoteActivity = environment.processActivity.begin()
        } else if !needed, let activity = remoteActivity {
            remoteActivity = nil
            environment.processActivity.end(activity)
        }
    }

    // MARK: Known records

    /// Fetches the decision record of every outstanding request and the
    /// receipt record of every request without a receipt, at most 100 names
    /// per call: every second while a request was sealed less than a minute
    /// ago, otherwise every 3 seconds, and never before CloudKit's
    /// retry-after (ADR 0014 → Polling the known records).
    func fetchKnownRecordsIfDue() async {
        guard deviceStorageIsCurrent(), canActivateApprovers, knownRecordFetchGeneration != remoteStateGeneration,
              let services, account == .available else { return }
        let start = now
        if let next = nextKnownRecordFetch, start < next { return }
        if let backoff = knownRecordBackoffUntil, start < backoff { return }
        let entries = remoteRequests.values.flatMap(\.entries).filter { !$0.decided }
        let names = entries.flatMap { entry in
            [entry.responseID.text] + (entry.deliveredAt == nil ? [entry.receiptID.text] : [])
        }
        guard !names.isEmpty else {
            nextKnownRecordFetch = nil
            return
        }
        let fast = entries.contains { start.timeIntervalSince($0.sealedAt) < Self.fastFetchWindow }
        let interval = fast ? Self.fastFetchInterval : Self.slowFetchInterval
        var retryAfter: TimeInterval?
        let generation = remoteStateGeneration
        knownRecordFetchGeneration = generation
        defer { if knownRecordFetchGeneration == generation { knownRecordFetchGeneration = nil } }
        let lifecycle = self.lifecycle
        let messenger = services.messenger
        guard let permit = try? vault.deviceAccess.permit() else { return }
        var index = 0
        while index < names.count, permit.isValid {
            let batch = Array(names[index..<min(index + Self.namedFetchBatch, names.count)])
            index += batch.count
            do {
                let report = try await messenger.fetchNamedMessages(batch, permit: permit)
                guard lifecycle == self.lifecycle, generation == remoteStateGeneration else { return }
                for case .refused(let refusal) in report.outcomes.values { environment.log(.messageRefused(refusal)) }
                if let wait = report.retryAfter {
                    retryAfter = wait
                    break
                }
            } catch DeviceTransportError.notAuthenticated {
                guard lifecycle == self.lifecycle, permit.invalidateFailingAccount() else { return }
                accountInvalidated()
                await refreshAccount()
                return
            } catch DeviceTransportError.rateLimited(let wait) {
                retryAfter = wait ?? Self.slowFetchInterval
                break
            } catch DeviceIdentityError.unusable {
                guard lifecycle == self.lifecycle else { return }
                identityBecameUnusable()
                return
            } catch {
                guard lifecycle == self.lifecycle else { return }
                environment.log(.knownRecordFetchFailed)
                break
            }
        }
        guard lifecycle == self.lifecycle, generation == remoteStateGeneration else { return }
        nextKnownRecordFetch = start.addingTimeInterval(interval)
        if let retryAfter { knownRecordBackoffUntil = now.addingTimeInterval(retryAfter) }
    }

    // MARK: Publishing

    func publishRemoteStatus() {
        let names = Dictionary(listedDevices.map { ($0.deviceID, $0.displayName) }, uniquingKeysWith: { first, _ in first })
        var statuses: [String: RemoteApprovalStatus] = [:]
        for (requestID, track) in remoteRequests where !track.entries.isEmpty {
            statuses[requestID] = RemoteApprovalStatus(approvers: track.entries.map { entry in
                RemoteApprovalStatus.Approver(deviceID: entry.approverID,
                                              displayName: names[entry.approverID] ?? entry.recipient.displayName,
                                              sentAt: entry.sentAt, deliveredAt: entry.deliveredAt)
            })
        }
        if statuses != remoteApprovals { remoteApprovals = statuses }
    }
}
