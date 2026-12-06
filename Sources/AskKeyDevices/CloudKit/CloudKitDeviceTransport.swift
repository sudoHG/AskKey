import CloudKit
import Foundation
import os

/// What one inbox preparation did.
public struct InboxPreparation: Hashable, Sendable {
    /// Subscriptions saved by this preparation, because CloudKit answered
    /// that they do not exist or because their definition had been replaced.
    public var saved: [CKSubscription.ID] = []
    /// Subscriptions whose fetch answered with another error, or whose save
    /// failed. Nothing was saved on such an answer; a later preparation
    /// fetches them again.
    public var pending: [CKSubscription.ID] = []

    public var isComplete: Bool { pending.isEmpty }

    public init(saved: [CKSubscription.ID] = [], pending: [CKSubscription.ID] = []) {
        self.saved = saved
        self.pending = pending
    }
}

/// `DeviceTransport` over the signed-in account's CloudKit private database,
/// following ADR 0013 → CloudKit layout. One transport belongs to one device:
/// it creates only that device's inbox zone and subscriptions, writes sends
/// into other devices' existing inboxes, and leaves the change token, the
/// processed message IDs and every message decision to `DeviceMessenger`.
///
/// Nothing here retries a send. Expired messages are returned like any
/// other, and the messenger refuses them (`DeviceMessageRefusal.expired`)
/// and deletes them in the same poll.
public actor CloudKitDeviceTransport: DeviceTransport, DeviceInboxRemoval {
    /// After a preparation left something undone, a fetch of the own inbox
    /// prepares again at most this often (longer when CloudKit asks for it).
    public static let preparationRetryInterval: TimeInterval = 60
    /// CloudKit takes at most 400 items in one modify request.
    static let deletionBatchSize = 400

    public nonisolated let deviceID: DeviceID
    public nonisolated let platform: DevicePlatform
    nonisolated let service: any CloudKitInboxService
    nonisolated let clock: any DeviceClock
    nonisolated let log: @Sendable (CloudKitInboxEvent) -> Void

    private var inboxReady = false
    private var nextPreparation: Date?
    private var runningPreparation: Task<InboxPreparation, Error>?
    private var preparingEpoch: UInt64?
    private nonisolated let retired = OSAllocatedUnfairLock(initialState: false)
    /// Saves already submitted may finish even if the calling task is cancelled.
    private var inboxSaves: [UUID: (task: Task<Void, Error>, record: CloudKitRecordSubmission)] = [:]
    /// The account the last `accountState` call found signed in.
    private var observedUserRecordName: String?
    var accountQuery: UInt64 = 0
    /// The account probe that is out, the number of probes started, and the callers waiting.
    var accountProbe: UInt64?
    var accountProbes: UInt64 = 0
    var accountWaiters: [UUID: AccountWaiter] = [:]

    /// A transport on the private database of the container `containerIdentifier`.
    /// Create it only in a build whose signed entitlements contain that
    /// container: creating a container without them terminates the app.
    public init(containerIdentifier: String, deviceID: DeviceID, platform: DevicePlatform,
                clock: any DeviceClock = SystemDeviceClock(),
                log: @escaping @Sendable (CloudKitInboxEvent) -> Void = CloudKitInboxEvent.systemLog) {
        self.init(service: CloudKitContainerService(containerIdentifier: containerIdentifier), deviceID: deviceID,
                  platform: platform, clock: clock, log: log)
    }

    public init(service: any CloudKitInboxService, deviceID: DeviceID, platform: DevicePlatform,
                clock: any DeviceClock = SystemDeviceClock(),
                log: @escaping @Sendable (CloudKitInboxEvent) -> Void = CloudKitInboxEvent.systemLog) {
        self.service = service
        self.deviceID = deviceID
        self.platform = platform
        self.clock = clock
        self.log = log
    }

    private var ownZoneID: CKRecordZone.ID { CloudKitInboxLayout.zoneID(for: deviceID) }

    // MARK: Inbox and subscriptions

    /// Creates this device's inbox zone if CloudKit answers that it does not
    /// exist, and makes sure its two subscriptions are the ones ADR 0013
    /// defines, without saving a matching subscription again: re-saving one
    /// loses about a minute of pushes (#281). It fetches the subscriptions by
    /// ID; only a "does not exist" answer leads to a save. A fetched
    /// subscription whose definition differs was replaced by someone else and
    /// is saved correctly once. Any other answer saves nothing and leaves the
    /// subscription pending for a later preparation. Each save is logged
    /// with its subscription ID and time. Once a preparation completes, later
    /// calls in this process return at once, until `accountState` finds
    /// another account signed in than it found before. Throws `DeviceTransportError` when the zone
    /// check or save, or the subscription fetch as a whole, fails.
    public func prepareInbox(permit: DeviceSendPermit) async throws -> InboxPreparation {
        try requireActive()
        try permit.checked {}
        guard !inboxReady else { return InboxPreparation() }
        return try await prepare(permit)
    }

    public nonisolated func retireInbox() {
        retired.withLock { $0 = true }
    }

    nonisolated var isRetired: Bool { retired.withLock { $0 } }

    /// Deletes this device's inbox zone and both subscriptions, for resetting
    /// an unusable identity (ADR 0013 → Removal and account changes); items
    /// that are already gone count as deleted. Retire this instance before
    /// the first await. Drain only submitted saves, never a suspended read.
    public func removeInbox(permit: DeviceSendPermit) async throws {
        retireInbox()
        inboxReady = false
        runningPreparation?.cancel()
        for save in inboxSaves.values where save.record.wasSubmitted { _ = await save.task.result }
        let ids = MessageRecordType.allCases.map { CloudKitInboxLayout.subscriptionID(for: deviceID, recordType: $0) }
        do {
            let submission = CloudKitRecordSubmission(retirement: retired, permit: permit, removing: deviceID)
            let results = try await service.deleteSubscriptions(ids, submission: submission)
            try checkAuthentication(results, permit: permit)
            for id in ids {
                guard let result = results[id] else { throw CKError(.internalError) }
                if case .failure(let error) = result, !CloudKitErrorMapping.isUnknownItem(error) { throw error }
            }
            try await service.deleteZone(ownZoneID, submission: submission)
            try permit.checkedRemoval(of: deviceID) {}
        } catch let error where CloudKitErrorMapping.isZoneMissing(error) {
            return
        } catch {
            throw CloudKitErrorMapping.transportError(for: error, permit: permit)
        }
    }

    /// Runs one preparation, or joins the one already running, so two
    /// callers never save the same subscription twice.
    private func prepare(_ permit: DeviceSendPermit) async throws -> InboxPreparation {
        try requireActive()
        if let runningPreparation {
            if preparingEpoch != permit.epoch {
                _ = await runningPreparation.result
                try permit.checked {}
                return try await prepare(permit)
            }
            let result = try await runningPreparation.value
            return try permit.checked { result }
        }
        let task = Task { () -> InboxPreparation in
            defer { runningPreparation = nil }
            return try await runPreparation(permit)
        }
        runningPreparation = task
        preparingEpoch = permit.epoch
        return try await task.value
    }

    private func runPreparation(_ permit: DeviceSendPermit) async throws -> InboxPreparation {
        try requireActive()
        try permit.checked {}
        nextPreparation = clock.now().addingTimeInterval(Self.preparationRetryInterval)
        do {
            if try await !service.zoneExists(ownZoneID, submission: submission(permit)) {
                try await saveInboxResource(permit: permit) { try await self.service.saveZone(self.ownZoneID, submission: $0) }
            }
        } catch {
            throw failure(error, permit: permit)
        }
        try requireActive()
        try permit.checked {}
        let expected = CloudKitInboxLayout.subscriptions(for: deviceID, platform: platform)
        let fetched: [CKSubscription.ID: Result<CKSubscription, Error>]
        do {
            fetched = try await service.fetchSubscriptions(expected.map(\.subscriptionID), submission: submission(permit))
            try checkAuthentication(fetched, permit: permit)
        } catch {
            throw failure(error, permit: permit)
        }
        var report = InboxPreparation()
        for subscription in expected {
            try requireActive()
            let id = subscription.subscriptionID
            let replaced: Bool
            switch fetched[id] {
            case .success(let existing):
                guard !CloudKitSubscriptionDefinition.matches(existing, subscription) else { continue }
                replaced = true
            case .failure(let error) where CloudKitErrorMapping.isUnknownItem(error):
                replaced = false
            case .failure(let error):
                let mapped = failure(error, permit: permit)
                if (mapped as? DeviceTransportError) == .notAuthenticated { throw mapped }
                report.pending.append(id)
                continue
            case nil:
                report.pending.append(id)
                continue
            }
            do {
                try await saveInboxResource(permit: permit) { try await self.service.saveSubscription(subscription, submission: $0) }
            } catch {
                let mapped = failure(error, permit: permit)
                if (mapped as? DeviceTransportError) == .notAuthenticated { throw mapped }
                report.pending.append(id)
                continue
            }
            report.saved.append(id)
            let now = clock.now()
            log(replaced ? .subscriptionRepaired(subscriptionID: id, at: now) : .subscriptionSaved(subscriptionID: id, at: now))
        }
        try requireActive()
        try permit.checked { inboxReady = report.isComplete }
        return report
    }

    /// Maps a preparation error and, when CloudKit asks to wait, keeps the
    /// next automatic attempt at least that long after the answer; the
    /// latest of the usual interval and every requested time wins.
    private func failure(_ error: Error, permit: DeviceSendPermit) -> Error {
        let mapped = CloudKitErrorMapping.transportError(for: error, permit: permit)
        if case DeviceTransportError.rateLimited(let retryAfter?) = mapped {
            let requested = clock.now().addingTimeInterval(retryAfter)
            nextPreparation = max(nextPreparation ?? requested, requested)
        }
        return mapped
    }

    /// `accountState` found `userRecordName` signed in. When an earlier call
    /// found another account, the inbox has to be prepared again in this one.
    func accountIsSignedIn(_ userRecordName: String) {
        if let observedUserRecordName, observedUserRecordName != userRecordName {
            inboxReady = false
            nextPreparation = nil
        }
        observedUserRecordName = userRecordName
    }

    /// Finishes a preparation that an earlier attempt left undone, if one is due.
    private func prepareIfDue(_ permit: DeviceSendPermit) async throws {
        guard !inboxReady else { return }
        if let nextPreparation, clock.now() < nextPreparation { return }
        try await attemptPreparation(permit)
    }

    private func attemptPreparation(_ permit: DeviceSendPermit) async throws {
        do { _ = try await prepare(permit) }
        catch DeviceTransportError.notAuthenticated { throw DeviceTransportError.notAuthenticated }
        catch { try permit.checked {} }
    }

    func submission(_ permit: DeviceSendPermit) -> CloudKitRecordSubmission {
        CloudKitRecordSubmission(retirement: retired, permit: permit)
    }

    func checkAuthentication<Key, Value>(_ answers: [Key: Result<Value, Error>], permit: DeviceSendPermit) throws {
        for case .failure(let error) in answers.values where CloudKitErrorMapping.isAuthenticationFailure(error) {
            throw CloudKitErrorMapping.transportError(for: error, permit: permit)
        }
    }

    // MARK: DeviceTransport

    /// Writes the envelope into the recipient's existing inbox zone; this
    /// device never creates another device's zone. A missing zone means the
    /// recipient is unreachable. A record that already exists under the
    /// message ID counts as sent, because the caller resends a message with
    /// the same ID after a save whose outcome it could not see.
    public func send(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws {
        _ = try await sendCreatingRecord(envelope, permit: permit)
    }

    /// `send`; false when the record already existed under the message ID.
    public func sendCreatingRecord(_ envelope: DeviceEnvelope, permit: DeviceSendPermit) async throws -> Bool {
        try requireActive()
        let record: CKRecord
        do {
            record = try CloudKitMessageRecord.record(for: envelope)
        } catch CloudKitMessageRecord.EncodingError.invalidRecipient {
            throw DeviceTransportError.recipientUnreachable
        }
        do {
            try await saveInboxResource(permit: permit) { try await self.service.createRecord(record, submission: $0) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let refusal as DeviceMessageRefusal {
            throw refusal
        } catch let error where CloudKitErrorMapping.cloudKitError(error)?.code == .serverRecordChanged {
            try permit.checked {}
            try requireActive()
            if envelope.kind == 15 && envelope.sender == envelope.recipient { throw CardPublicationError.collision }
            return false
        } catch {
            throw CloudKitErrorMapping.transportError(for: error, permit: permit)
        }
        return true
    }

    /// One batch of the inbox's changes. For this device's own inbox it
    /// first finishes a due preparation, and when the zone is missing it
    /// creates the zone and its subscriptions again, logs it, and returns the
    /// new zone's changes from no token. Records that do not map to an
    /// envelope are reported as malformed, and records CloudKit failed to
    /// return as failed, so the messenger keeps the token behind them.
    public func fetchInboxChanges(of device: DeviceID, since token: InboxChangeToken?, permit: DeviceSendPermit) async throws -> InboxChanges {
        try requireActive()
        let isOwnInbox = device == deviceID
        // A gate that closes before the zone fetch is submitted, even during preparation,
        // is reported as such rather than as a refused permit.
        do {
            try permit.checked {}
            if isOwnInbox { try await prepareIfDue(permit) }
            try requireActive()
            try permit.checked {}
        } catch {
            throw DeviceTrafficClosedBeforeFetch.refining(error, permit: permit)
        }
        let zoneID = CloudKitInboxLayout.zoneID(for: device)
        let fetch = submission(permit)
        let changes: CloudKitZoneChanges
        do {
            changes = try await service.fetchChanges(in: zoneID, since: token?.data, submission: fetch)
        } catch let error where !fetch.wasSubmitted && error is DeviceMessageRefusal {
            throw DeviceTrafficClosedBeforeFetch.refining(error, permit: permit)
        } catch let error where isOwnInbox && CloudKitErrorMapping.isZoneMissing(error) {
            try await recreateOwnZone(permit)
            try requireActive()
            try permit.checked {}
            do {
                changes = try await service.fetchChanges(in: zoneID, since: nil, submission: submission(permit))
            } catch {
                throw CloudKitErrorMapping.transportError(for: error, permit: permit)
            }
        } catch {
            throw CloudKitErrorMapping.transportError(for: error, permit: permit)
        }
        try requireActive()
        var envelopes: [DeviceEnvelope] = []
        var malformed: [String] = []
        for record in changes.records where record.recordID.zoneID.zoneName == zoneID.zoneName {
            if let envelope = CloudKitMessageRecord.envelope(from: record) {
                envelopes.append(envelope)
            } else {
                malformed.append(record.recordID.recordName)
            }
        }
        return InboxChanges(envelopes: envelopes, malformedRecordNames: malformed,
                            failedRecordNames: changes.failedRecordIDs.map(\.recordName),
                            newToken: InboxChangeToken(data: changes.token), moreComing: changes.moreComing)
    }

    /// Deletes records from the inbox in batches. A record or zone that is
    /// already gone counts as deleted; any other failure is thrown after
    /// every batch was tried, so the messenger keeps its token and the next
    /// poll deletes the rest.
    public func deleteMessages(_ recordNames: [String], from device: DeviceID, permit: DeviceSendPermit) async throws {
        try requireActive()
        let zoneID = CloudKitInboxLayout.zoneID(for: device)
        let ids = recordNames.filter { !$0.isEmpty }.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        var firstFailure: Error?
        for start in stride(from: 0, to: ids.count, by: Self.deletionBatchSize) {
            try requireActive()
            let batch = Array(ids[start..<min(start + Self.deletionBatchSize, ids.count)])
            do {
                let submission = CloudKitRecordSubmission(retirement: retired, permit: permit)
                let results = try await service.deleteRecords(batch, submission: submission)
                try checkAuthentication(results, permit: permit)
                try requireActive()
                try permit.checked {}
                for id in batch {
                    switch results[id] {
                    case .success?:
                        continue
                    case .failure(let error)? where CloudKitErrorMapping.isUnknownItem(error)
                        || CloudKitErrorMapping.isZoneMissing(error):
                        continue
                    case .failure(let error)?:
                        firstFailure = firstFailure ?? error
                    case nil:
                        firstFailure = firstFailure ?? CKError(.internalError)
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch DeviceMessageRefusal.bindingMismatch {
                throw DeviceMessageRefusal.bindingMismatch
            } catch let error where CloudKitErrorMapping.isZoneMissing(error) {
                continue
            } catch {
                let mapped = CloudKitErrorMapping.transportError(for: error, permit: permit)
                if (mapped as? DeviceTransportError) == .notAuthenticated { throw mapped }
                firstFailure = firstFailure ?? mapped
            }
        }
        if let firstFailure { throw CloudKitErrorMapping.transportError(for: firstFailure, permit: permit) }
    }

    /// Someone deleted this device's inbox zone: create it again, log it,
    /// and check the subscriptions as a preparation would.
    func recreateOwnZone(_ permit: DeviceSendPermit) async throws {
        try requireActive()
        try permit.checked {}
        inboxReady = false
        do {
            try await saveInboxResource(permit: permit) { try await self.service.saveZone(self.ownZoneID, submission: $0) }
        } catch {
            throw CloudKitErrorMapping.transportError(for: error, permit: permit)
        }
        try requireActive()
        log(.inboxZoneRecreated(at: clock.now()))
        try await attemptPreparation(permit)
    }

    func requireActive() throws {
        if isRetired { throw CancellationError() }
    }

    private func saveInboxResource(permit: DeviceSendPermit, _ save: @escaping @Sendable (CloudKitRecordSubmission) async throws -> Void) async throws {
        try requireActive()
        let id = UUID()
        let record = CloudKitRecordSubmission(retirement: retired, permit: permit)
        let task = Task { try await save(record) }
        inboxSaves[id] = (task, record)
        defer { inboxSaves[id] = nil }
        try await task.value
        try requireActive()
        try permit.checked {}
    }
}
