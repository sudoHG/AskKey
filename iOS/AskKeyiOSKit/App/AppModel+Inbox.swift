import AskKeyDevices
import Foundation
import os

extension AppModel {
    /// The most delivery records kept.
    static let deliveryRecordLimit = 50
    /// How long the app looks for the message a push pointed to.
    static let pushHintLifetime = MessageKind.deliveryCheckLifetime + 5 * 60
    /// The most pushes kept while the app launches.
    static let earlyPushLimit = 20
    /// The most push hints kept.
    static let pushHintLimit = 100

    /// The app became active: settle the history, collect the pushes still
    /// in Notification Center, process the inbox, then write the history,
    /// also when the fetch could not run.
    public func becameActive() async {
        guard stage == .ready, let services else { return }
        settleHistory()
        remember(await environment.notifications.deliveredPushHints(for: services.deviceID))
        await processInbox()
        saveHistory()
    }

    /// A push arrived while the app runs, or the person opened one
    /// (`opened`). It is only a hint: the app fetches its inbox and acts on
    /// what it verifies, never on the notification's text, category or
    /// action. Opening one opens its request's sheet at once: the card when
    /// the app holds that request, otherwise a loading state while the app
    /// fetches the named record first (#337). Returns what the inbox pass
    /// found (`processInbox()`), or `.noData` for a push it kept or ignored.
    @discardableResult
    public func receivedPush(userInfo: [AnyHashable: Any], arrivedAt: Date, notificationIdentifier: String?,
                             opened: Bool = false) async -> BackgroundPushOutcome {
        guard let services else {
            // Opening a notification launched the app, and the identity is
            // not restored yet: keep the push until it is.
            if stage == .starting, earlyPushes.count < Self.earlyPushLimit {
                earlyPushes.append(EarlyPush(userInfo: userInfo, arrivedAt: arrivedAt, identifier: notificationIdentifier,
                                             opened: opened))
            }
            return .noData
        }
        guard let hint = PushHintReader.hint(userInfo: userInfo, arrivedAt: arrivedAt,
                                             notificationIdentifier: notificationIdentifier,
                                             for: services.deviceID) else {
            if opened { openUnreadable(userInfo) }
            return .noData
        }
        remember([hint])
        if opened {
            open(hint.recordName)
            // At once when the account is known, even while a pass runs;
            // otherwise the next pass fetches it right after the account check.
            await fetchOpenedRecord(services)
        }
        return await processInbox()
    }

    /// How long after a background push arrives its handling may run, well within the roughly
    /// 30 seconds iOS allows before the push's completion handler must run.
    static let backgroundPushBudget: TimeInterval = 20

    /// A background push woke the app, possibly from a cold launch. One deadline, `backgroundPushBudget`
    /// after `arrivedAt`, covers all of its handling: restoring the identity (or joining the launch
    /// already running), the inbox pass, and the upgrade sends that pass started or queued. Returns once,
    /// when that work is done or at the deadline, whichever comes first, with the result
    /// `backgroundPushOutcome(pass:settled:createdRecord:)` states; `.failed` also when the identity
    /// could not be restored yet. A push this device ignores, such as a hint for another device, is
    /// `.noData` at once, without waiting for this device's sends. Work still running at the deadline
    /// is durable and retried at the next wake. The app delegate also completes the push from its own
    /// timer (`BackgroundPushCompletion`), in case this actor is still busy at the deadline.
    public func handleBackgroundPush(userInfo: [AnyHashable: Any], arrivedAt: Date) async -> BackgroundPushOutcome {
        let deadline = arrivedAt.addingTimeInterval(Self.backgroundPushBudget)
        let work = Task { () -> BackgroundPushOutcome in
            await start()
            guard let services else { return launchMayRecover ? .failed : .noData }
            guard PushHintReader.hint(userInfo: userInfo, arrivedAt: arrivedAt, notificationIdentifier: nil,
                                      for: services.deviceID) != nil else { return .noData }
            let messenger = services.messenger, createdBefore = await messenger.savedUpgradeSends
            // The notice passes the inbox passes of this wake start are its own; one an earlier or a later
            // pass started is not, even while it is the one running.
            let wake = UUID()
            wakeNoticeTasks[wake] = []
            let pass = await receivedPush(userInfo: userInfo, arrivedAt: arrivedAt, notificationIdentifier: nil)
            let ownNotices = wakeNoticeTasks.removeValue(forKey: wake) ?? []
            let settled = await messenger.settleUpgradeSends(until: deadline)
            let notices = await settle(ownNotices, until: deadline)
            let created = await messenger.savedUpgradeSends != createdBefore || notices.createdRecord
            return Self.backgroundPushOutcome(pass: pass, settled: settled && notices.settled, createdRecord: created)
        }
        let clock = environment.clock
        return await withCheckedContinuation { (continuation: CheckedContinuation<BackgroundPushOutcome, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resume: @Sendable (BackgroundPushOutcome) -> Void = { outcome in
                if resumed.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: outcome) }
            }
            let timer = Task {
                do { try await clock.sleep(until: deadline) } catch { return }
                resume(.failed)
            }
            Task {
                let outcome = await work.value
                timer.cancel()
                resume(outcome)
            }
        }
    }

    /// The one rule for a background push's result (ADR 0015). `.failed` when any fetch in the wake
    /// failed (`pass`, which a failed pass decides) or work was still out at the deadline (`settled` is
    /// false); `.newData` when the wake processed at least one inbox record or CloudKit created a record
    /// (a resend that found its record already saved counts as delivered, not as created); otherwise
    /// `.noData`.
    static func backgroundPushOutcome(pass: BackgroundPushOutcome, settled: Bool, createdRecord: Bool) -> BackgroundPushOutcome {
        if pass == .failed || !settled { return .failed }
        return pass == .newData || createdRecord ? .newData : .noData
    }

    /// Turns the pushes kept during launch into hints for this device.
    func adoptEarlyPushes(for device: DeviceID) {
        let pushes = earlyPushes
        earlyPushes = []
        for push in pushes {
            guard let hint = PushHintReader.hint(userInfo: push.userInfo, arrivedAt: push.arrivedAt,
                                                 notificationIdentifier: push.identifier, for: device) else {
                if push.opened { openUnreadable(push.userInfo) }
                continue
            }
            remember([hint])
            if push.opened { open(hint.recordName) }
        }
    }

    /// Keeps each record's first hint and every delivered notification for
    /// it. A notification for a request already settled here is removed at
    /// once; hints older than their lifetime go with their notifications.
    func remember(_ hints: [PushHint]) {
        let now = environment.clock.now()
        var stale: [String] = []
        for hint in hints {
            let name = hint.recordName
            if settledRequests.contains(name) {
                if let identifier = hint.notificationIdentifier { stale.append(identifier) }
                continue
            }
            guard let known = pushHints[name] else {
                pushHints[name] = hint
                continue
            }
            guard let identifier = hint.notificationIdentifier, identifier != known.notificationIdentifier else { continue }
            if known.notificationIdentifier == nil {
                pushHints[name] = PushHint(recordName: name, arrivedAt: known.arrivedAt, notificationIdentifier: identifier)
            } else {
                extraNotifications[name, default: []].insert(identifier)
            }
        }
        for (name, hint) in pushHints where now.timeIntervalSince(hint.arrivedAt) > Self.pushHintLifetime {
            pushHints[name] = nil
            if let identifier = hint.notificationIdentifier { stale.append(identifier) }
            stale += extraNotifications.removeValue(forKey: name) ?? []
        }
        // A flood of pushes keeps only the newest hints.
        if pushHints.count > Self.pushHintLimit {
            let oldest = pushHints.values.sorted { $0.arrivedAt < $1.arrivedAt }.prefix(pushHints.count - Self.pushHintLimit)
            for hint in oldest {
                pushHints[hint.recordName] = nil
                if let identifier = hint.notificationIdentifier { stale.append(identifier) }
                stale += extraNotifications.removeValue(forKey: hint.recordName) ?? []
            }
        }
        namedFetched.formIntersection(pushHints.keys)
        environment.notifications.removeDeliveredNotifications(identifiers: stale)
    }

    /// Fetches and processes the inbox: first the record a tapped
    /// notification named, by name; then the zone poll with challenges,
    /// confirmations, cancellations, delivery checks (answered at once with
    /// the message key, without a prompt), unpair notices, approval requests
    /// and closed messages; then by name the records pushes named that the
    /// zone poll did not settle; then it sends what is due. Calls made while
    /// a fetch runs wait for it and fetch once more afterwards. Returns
    /// `.failed` when any of its passes failed, even after an earlier pass
    /// processed a record; otherwise `.newData` when a pass processed at
    /// least one record, and `.noData` when nothing was processed.
    @discardableResult
    public func processInbox() async -> BackgroundPushOutcome {
        guard stage == .ready, let current = services else { return .failed }
        if let running = inboxWork {
            pollAgain = true
            return await running.value
        }
        let work = Task { [weak self] () -> BackgroundPushOutcome in
            guard let self, self.services === current else { return .failed }
            var outcome = BackgroundPushOutcome.noData
            repeat {
                self.pollAgain = false
                let pass = await self.pollOnce()
                if outcome != .failed, pass != .noData { outcome = pass }
            } while self.pollAgain && self.services === current && self.stage == .ready
            // Cleared in the same step as the last check, so no call is lost.
            if self.services === current { self.inboxWork = nil }
            return outcome
        }
        inboxWork = work
        return await work.value
    }

    /// One pass: `.failed` when it could not fetch the inbox (also when traffic closed first) or a record
    /// could not be read or processed, `.newData` when it processed a record, otherwise `.noData`.
    private func pollOnce() async -> BackgroundPushOutcome {
        guard stage == .ready, let services else { return .failed }
        var preparing: DeviceSendPermit?
        if !accountChecked || accountNotice != nil || (try? deviceAccess.token()) == nil {
            // Traffic is closed: check the account, and say so when that leaves it closed.
            guard let verified = await checkAccount(services) else {
                if self.services === services { environment.log(.pollSkippedGateClosed) }
                return .failed
            }
            preparing = verified
        }
        let messenger = services.messenger
        guard let permit = try? preparing ?? messenger.upgradeAccess.permit() else {
            environment.log(.pollSkippedGateClosed)
            return .failed
        }
        func accountIsCurrent() -> Bool {
            self.services === services && services.messenger === messenger && accountChecked && accountNotice == nil
                && permit.isValid
        }
        /// Every exit before the zone fetch: a pass that loses traffic on the way says so once.
        func mayFetch() -> Bool {
            guard accountIsCurrent() else {
                if self.services === services, (try? deviceAccess.token()) == nil { environment.log(.pollSkippedGateClosed) }
                return false
            }
            return true
        }
        guard mayFetch() else { return .failed }
        // The tapped record goes before the inbox preparation and the zone
        // poll: one fetch by name shows its card (#337).
        await fetchOpenedRecord(services)
        guard stage == .ready, mayFetch() else { return .failed }
        if let preparing {
            await prepareInbox(services, permit: preparing)
            guard mayFetch() else { return .failed }
        }
        let before = try? await services.registry.list()
        var outcomes: [String: InboxMessageOutcome] = [:]
        // Requests a tapped fetch found before this zone poll started become
        // decidable once it ran, as a request a push named is fetched by
        // name after the zone poll, whether or not the poll succeeded.
        let checking = uncheckedRequests
        // A tapped fetch that failed before this zone poll shows the failed
        // page if this pass finds no card either (#348).
        let failedAttempt = opening?.fetchFailed == true ? opening?.attempt : nil
        var fetchFailed = false
        do {
            // The zone poll goes before the other pushed names: within one
            // fetch a closed message is handled before its request, so it
            // keeps the request hidden.
            guard mayFetch() else { return .failed }
            let report = try await messenger.poll(permit: permit)
            let token = await messenger.inboxToken
            if report.gateClosedBeforeFetch, self.services === services {
                environment.log(.pollSkippedGateClosed)
                return .failed
            }
            guard accountIsCurrent() else { return .failed }
            try permit.checked {
                if let token, var position = environment.localState.inboxPosition {
                    position.token = token.data
                    environment.localState.inboxPosition = position
                }
            }
            outcomes = report.outcomes
            AppLog.refusals(report.refusals)
        } catch DeviceIdentityError.unusable, DeviceIdentityError.secureEnclaveUnavailable {
            guard self.services === services else { return .failed }
            identityBecameUnusable()
            return .failed
        } catch DeviceTransportError.notAuthenticated {
            if invalidateUnauthenticatedAccount(permit, services: services) { await refreshAccount() }
            return .failed
        } catch {
            AppLog.failure("Fetching the inbox", error)
            fetchFailed = true
        }
        // Kept unpair notices go out after every pass, also one whose fetch failed, in their own task with at
        // most one in flight, so a slow save holds back no later pass, request or decision (ADR 0014 →
        // Revocation). A background push waits only for the one its own wake started.
        if self.services === services, services.messenger === messenger { startUnpairNotices(services, permit: permit) }
        return await finishPass(services, permit: permit, isCurrent: accountIsCurrent, checking: checking, polled: outcomes,
                                before: before, failedAttempt: failedAttempt, fetchFailed: fetchFailed)
    }

    /// Starts a pass over the kept unpair notices unless one is running. When it ends it logs what became
    /// of them and clears the banner of a removal whose notice went out, whatever the inbox does meanwhile.
    private func startUnpairNotices(_ services: DeviceServices, permit: DeviceSendPermit) {
        guard noticeWork == nil else { return }
        noticeWorkGeneration &+= 1
        let generation = noticeWorkGeneration, messenger = services.messenger
        let work = Task { [weak self] in
            let report = await messenger.sendOwedUnpairNotices(permit: permit)
            guard let self else { return report }
            if self.noticeWorkGeneration == generation { self.noticeWork = nil }
            if self.services === services { self.noteUnpairNotices(report) }
            return report
        }
        noticeWork = work
        for wake in wakeNoticeTasks.keys { wakeNoticeTasks[wake]?.append(work) }
    }

    /// Waits for these notice passes, or until `deadline`: whether they all ended, and whether one created a
    /// record, as a wake whose only effect was sending a kept notice did (ADR 0015).
    private func settle(_ tasks: [Task<UnpairNoticeReport, Never>], until deadline: Date) async -> (settled: Bool, createdRecord: Bool) {
        guard !tasks.isEmpty else { return (true, false) }
        let clock = environment.clock
        return await withCheckedContinuation { (continuation: CheckedContinuation<(settled: Bool, createdRecord: Bool), Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let resume: @Sendable ((settled: Bool, createdRecord: Bool)) -> Void = { value in
                if resumed.withLock({ done in defer { done = true }; return !done }) { continuation.resume(returning: value) }
            }
            let timer = Task {
                do { try await clock.sleep(until: deadline) } catch { return }
                resume((false, false))
            }
            Task {
                var created = false
                for task in tasks { if await task.value.createdRecord { created = true } }
                timer.cancel()
                resume((true, created))
            }
        }
    }

    /// The rest of a pass after its zone poll: pushed records, the list, the opened request and the approvals.
    private func finishPass(_ services: DeviceServices, permit: DeviceSendPermit, isCurrent accountIsCurrent: () -> Bool,
                            checking: Set<String>, polled: [String: InboxMessageOutcome], before: PairedDeviceList?,
                            failedAttempt: OpeningAttempt?, fetchFailed: Bool) async -> BackgroundPushOutcome {
        var outcomes = polled
        guard accountIsCurrent() else { return .failed }
        uncheckedRequests.subtract(checking)
        guard await fetchPushedRecords(services, permit: permit, skipping: outcomes, into: &outcomes) else { return .failed }
        guard accountIsCurrent() else { return .failed }
        recordDeliveries(outcomes, kinds: services.transport.takeKinds())
        await refreshList(previous: before)
        guard self.services === services else { return .failed }
        settleOpening(after: outcomes, failedAttempt: failedAttempt)
        // Sends and local expiry go on even when the inbox could not be read.
        await serviceApprovals()
        if fetchFailed || outcomes.values.contains(.failed) { return .failed }
        return outcomes.values.contains(.processed) ? .newData : .noData
    }

    /// Logs what became of kept unpair notices, and clears the banner of the
    /// removal whose notice has now gone out.
    private func noteUnpairNotices(_ report: UnpairNoticeReport) {
        for event in report.events { environment.log(.unpairNotice(event)) }
        if let untold = untoldRemoval, report.sent.contains(untold.pairing) { clearUntoldRemoval() }
    }

    /// Pairing the same Mac again supersedes the kept notice, and removing this
    /// iPhone on the Mac would now remove the new pairing, so the banner clears.
    func noteRepairing(in list: PairedDeviceList) {
        guard let untold = untoldRemoval,
              list.devices.contains(where: { $0.deviceID == untold.device && $0.pairingID != untold.pairing }) else { return }
        clearUntoldRemoval()
    }

    private func clearUntoldRemoval() {
        untoldRemoval = nil
        if case .removed(_, false)? = listNotice { listNotice = nil }
    }

    /// Fetches by name, once each, the records pushes named that the zone
    /// poll did not report and that are not requests stored already, waiting
    /// as long as CloudKit asked. Returns false when this iPhone's own key
    /// failed.
    private func fetchPushedRecords(_ services: DeviceServices, permit: DeviceSendPermit, skipping polled: [String: InboxMessageOutcome],
                                    into outcomes: inout [String: InboxMessageOutcome]) async -> Bool {
        let now = environment.clock.now()
        if let notBefore = namedFetchNotBefore, now < notBefore { return true }
        let names = Array(pushHints.keys.filter {
            !namedFetched.contains($0) && polled[$0] == nil && approvals.index(of: $0) == nil
        }.sorted().prefix(100))
        guard !names.isEmpty else { return true }
        namedFetched.formUnion(names)
        do {
            let report = try await services.messenger.fetchNamedMessages(names, permit: permit)
            guard self.services === services else { return false }
            outcomes.merge(report.outcomes) { polled, _ in polled }
            if let wait = report.retryAfter { postponeNamedFetches(by: wait) }
        } catch DeviceIdentityError.unusable, DeviceIdentityError.secureEnclaveUnavailable {
            guard self.services === services else { return false }
            identityBecameUnusable()
            return false
        } catch DeviceTransportError.notAuthenticated {
            if invalidateUnauthenticatedAccount(permit, services: services) { await refreshAccount() }
            return false
        } catch {
            if let transportError = error as? DeviceTransportError, case .rateLimited(let retryAfter?) = transportError {
                postponeNamedFetches(by: retryAfter)
            }
            AppLog.failure("Fetching pushed messages", error)
        }
        return self.services === services
    }

    /// Records each answered delivery check, found through a push when one
    /// pointed to its record and by polling otherwise, and clears the
    /// notifications of messages that are settled. A request still waiting
    /// for a decision keeps its notification until it settles. Only
    /// processed messages need their kinds.
    func recordDeliveries(_ outcomes: [String: InboxMessageOutcome], kinds: [String: Int64]) {
        let now = environment.clock.now()
        var settled: [String] = []
        for name in outcomes.keys.sorted() {
            switch outcomes[name] {
            case .processed?:
                if kinds[name] == Int64(MessageKind.deliveryCheck.rawValue) {
                    let hint = pushHints[name]
                    append(DeliveryRecord(recordName: name, arrivedAt: hint?.arrivedAt ?? now,
                                          source: hint == nil ? .polling : .push))
                    // A tapped delivery check is not a request: its sheet
                    // closes, whichever fetch handled it.
                    if opening?.id == name {
                        if openedRequest?.id == name { openedRequest = nil }
                        opening = nil
                    }
                }
                if isPendingRequest(name) { continue }
            case .refused?:
                break
            default:
                continue
            }
            settled.append(name)
        }
        removeNotifications(of: settled)
    }

    private func append(_ record: DeliveryRecord) {
        AppLog.delivery(record)
        deliveryRecords = Array((deliveryRecords + [record]).suffix(Self.deliveryRecordLimit))
        environment.localState.deliveryRecords = deliveryRecords
    }

    // MARK: Reset

    /// Deletes the keys and the paired-device list after stopping the device
    /// services, deletes this device's inbox and subscriptions when CloudKit
    /// answers in time, and returns to the welcome screen.
    public func resetIdentity() async {
        guard stage == .unusableIdentity, !isResetting else { return }
        deviceAccess.invalidateStorage(discardPairingSessions: true)
        isResetting = true
        resetFailed = false
        defer { isResetting = false }
        pairing = nil
        let services = self.services
        resetInbox = services?.transport ?? pendingSetup?.transport ?? resetInbox
        resetInbox?.retireInbox()
        self.services = nil
        services?.listStore.invalidate()
        inboxWork?.cancel()
        inboxWork = nil
        for work in openingWork.values { work.cancel() }
        openingWork.removeAll()
        let oldDeviceID: DeviceID?
        do {
            oldDeviceID = try keychain.latchReset(fallback: environment.localState.deviceID.flatMap(DeviceID.init(text:)))
            try keychain.deleteEverything()
        } catch {
            AppLog.failure("Deleting the keys", error)
            resetFailed = true
            return
        }
        environment.localState.removeAll()
        restoreAccount(nil)
        do {
            try environment.approvals.removeApprovals()
        } catch {
            AppLog.failure("Deleting the stored requests", error)
        }
        dropAllApprovals()
        deleteHistory()
        do {
            try environment.approvals.removeApprovals()
            let transport = resetInbox ?? oldDeviceID.flatMap(environment.cloud.makeTransport(for:))
            transport?.retireInbox()
            if let transport, let id = oldDeviceID, let probe = environment.cloud.makeTransport(for: id) {
                let check = deviceAccess.beginRecheck()
                let access = deviceAccess, store = environment.keychain
                await transport.removeInboxBestEffort {
                    guard case .available = await probe.accountState(storedUserRecordName: nil, onAuthenticationFailure: access.accountProbeFailure(for: check)) else { return nil }
                    return try? access.removalPermit(for: id, check: check) {
                        try DeviceKeychainAccount.all.allSatisfy { try store.data(for: $0) == nil }
                    }
                }
            }
            resetInbox = nil
            try environment.keychain.deleteData(for: DeviceKeychainAccount.deletion)
        } catch {
            resetFailed = true
            return
        }
        deliveryRecords = []
        pairedMacs = []
        pushHints = [:]
        namedFetched = []
        namedFetchNotBefore = nil
        extraNotifications = [:]
        settledRequests = []
        openedRequest = nil
        opening = nil
        unverifiedRecords = []
        uncheckedRequests = []
        knownList = nil
        seenPairings = nil
        locallyRemoved = []
        listNotice = nil
        accountNotice = nil
        accountChecked = false
        pendingSetup = nil
        welcomeStep = .intro
        stage = .welcome
    }
}
