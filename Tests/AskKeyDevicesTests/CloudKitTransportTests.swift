@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import CloudKit
import XCTest

final class CloudKitTransportTests: XCTestCase {
    private let clock = ManualDeviceClock()
    private let service = FakeCloudKitService()
    private let log = CloudKitEventLog()
    private let mac = SoftwareDeviceIdentity().deviceID
    private let phone = SoftwareDeviceIdentity().deviceID

    private func transport(_ device: DeviceID, _ platform: DevicePlatform) -> CloudKitDeviceTransport {
        CloudKitDeviceTransport(service: service, deviceID: device, platform: platform, clock: clock, log: log.sink)
    }

    private func envelope(_ kind: MessageKind = .deliveryCheck, to recipient: DeviceID? = nil) -> DeviceEnvelope {
        DeviceEnvelope(recordType: kind.recordType, recordName: MessageID.random().text, sender: mac.text,
                       recipient: (recipient ?? phone).text, kind: Int64(kind.rawValue), sentAt: clock.now(),
                       expiresAt: clock.now().addingTimeInterval(600), body: Data([1, 2, 3]))
    }

    // MARK: Send

    func testSendWritesIntoTheRecipientsExistingInbox() async throws {
        _ = try await transport(phone, .iOS).prepareInbox()
        let sent = envelope()
        try await transport(mac, .macOS).send(sent)
        let records = service.records(inZone: "inbox_" + phone.text)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first.flatMap(CloudKitMessageRecord.envelope(from:)), sent)
        XCTAssertEqual(records.first?.recordType, "AlertMessage")
    }

    func testSendToADeviceWithoutAnInboxIsUnreachableAndCreatesNoZone() async throws {
        await XCTAssertThrowsErrorAsync(try await transport(mac, .macOS).send(envelope())) {
            XCTAssertEqual($0 as? DeviceTransportError, .recipientUnreachable)
        }
        XCTAssertEqual(service.zoneNames, [])
        XCTAssertEqual(service.savedZoneNames, [], "never another device's zone")
        var invalid = envelope()
        invalid.recipient = "nobody"
        await XCTAssertThrowsErrorAsync(try await transport(mac, .macOS).send(invalid)) {
            XCTAssertEqual($0 as? DeviceTransportError, .recipientUnreachable)
        }
    }

    func testAFailedSendIsNotRetried() async throws {
        _ = try await transport(phone, .iOS).prepareInbox()
        service.nextCreateErrors = [CKError(.networkFailure)]
        await XCTAssertThrowsErrorAsync(try await transport(mac, .macOS).send(envelope())) {
            XCTAssertEqual($0 as? DeviceTransportError, .networkUnavailable)
        }
        XCTAssertEqual(service.createdRecords.count, 1)
        XCTAssertEqual(service.records(inZone: "inbox_" + phone.text), [])
    }

    func testAResentMessageThatWasAlreadySavedCountsAsSent() async throws {
        _ = try await transport(phone, .iOS).prepareInbox()
        let sent = envelope(.pairingReveal)
        let sender = transport(mac, .macOS)
        try await sender.send(sent)
        try await sender.send(sent)
        XCTAssertEqual(service.records(inZone: "inbox_" + phone.text).count, 1)
        // Only the first save of a message ID creates its record; a resend is delivered, not created.
        let fresh = envelope(.pairingReveal), permit = try DeviceUpgradeAccess(enabled: true).permit()
        let created = try await sender.sendCreatingRecord(fresh, permit: permit)
        let resent = try await sender.sendCreatingRecord(fresh, permit: permit)
        XCTAssertTrue(created)
        XCTAssertFalse(resent)
    }

    // MARK: Fetch and delete

    func testFetchSortsRecordsIntoEnvelopesMalformedAndFailed() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        let good = envelope()
        let unreadable = envelope()
        try await transport(mac, .macOS).send(good)
        try await transport(mac, .macOS).send(unreadable)
        let malformed = CKRecord(recordType: "QuietMessage",
                                 recordID: CKRecord.ID(recordName: MessageID.random().text,
                                                       zoneID: CloudKitInboxLayout.zoneID(for: phone)))
        malformed["sender"] = mac.text as NSString
        service.insert(malformed)
        service.unreadableRecordNames = [unreadable.recordName]
        let changes = try await inbox.fetchInboxChanges(of: phone, since: nil)
        XCTAssertEqual(changes.envelopes, [good])
        XCTAssertEqual(changes.malformedRecordNames, [malformed.recordID.recordName])
        XCTAssertEqual(changes.failedRecordNames, [unreadable.recordName])
        XCTAssertFalse(changes.moreComing)
    }

    func testAnExpiredTokenIsReportedSoTheCallerFetchesFromNoToken() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        let first = try await inbox.fetchInboxChanges(of: phone, since: nil)
        service.expireTokens(ofZone: "inbox_" + phone.text)
        await XCTAssertThrowsErrorAsync(try await inbox.fetchInboxChanges(of: phone, since: first.newToken)) {
            XCTAssertEqual($0 as? DeviceTransportError, .changeTokenExpired)
        }
    }

    func testAMissingOwnZoneIsCreatedAgainWithItsSubscriptions() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        let token = try await inbox.fetchInboxChanges(of: phone, since: nil).newToken
        service.removeZone(named: "inbox_" + phone.text)
        service.removeSubscription("inbox_\(phone.text)_alert")
        service.removeSubscription("inbox_\(phone.text)_quiet")
        clock.advance(by: 5)
        let changes = try await inbox.fetchInboxChanges(of: phone, since: token)
        XCTAssertEqual(changes.envelopes, [])
        XCTAssertTrue(service.zoneNames.contains("inbox_" + phone.text))
        XCTAssertEqual(Array(log.events.suffix(3)), [
            .inboxZoneRecreated(at: clock.now()),
            .subscriptionSaved(subscriptionID: "inbox_\(phone.text)_alert", at: clock.now()),
            .subscriptionSaved(subscriptionID: "inbox_\(phone.text)_quiet", at: clock.now()),
        ])
        try await transport(mac, .macOS).send(envelope())
        let next = try await inbox.fetchInboxChanges(of: phone, since: changes.newToken)
        XCTAssertEqual(next.envelopes.count, 1, "the new zone's token works")
    }

    func testFetchingAnotherDevicesMissingInboxCreatesNoZone() async throws {
        let inbox = transport(phone, .iOS)
        await XCTAssertThrowsErrorAsync(try await inbox.fetchInboxChanges(of: mac, since: nil)) {
            XCTAssertEqual($0 as? DeviceTransportError, .recipientUnreachable)
        }
        XCTAssertFalse(service.zoneNames.contains("inbox_" + mac.text))
        XCTAssertFalse(service.savedZoneNames.contains("inbox_" + mac.text))
        XCTAssertEqual(log.events.filter { if case .inboxZoneRecreated = $0 { return true } else { return false } }, [])
    }

    func testAMissingOwnZoneKeepsSubscriptionsThatStillMatch() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        service.removeZone(named: "inbox_" + phone.text)
        _ = try await inbox.fetchInboxChanges(of: phone, since: nil)
        XCTAssertEqual(service.savedSubscriptionIDs.count, 2, "only the first creation saved them")
        XCTAssertEqual(log.events.last, .inboxZoneRecreated(at: clock.now()))
    }

    func testDeletionTreatsGoneRecordsAsDeletedAndReportsOtherFailures() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        let kept = envelope()
        let deleted = envelope()
        try await transport(mac, .macOS).send(kept)
        try await transport(mac, .macOS).send(deleted)
        try await inbox.deleteMessages([deleted.recordName, MessageID.random().text], from: phone)
        XCTAssertEqual(service.records(inZone: "inbox_" + phone.text).map(\.recordID.recordName), [kept.recordName])

        service.recordDeleteErrors = [kept.recordName: CKError(.serviceUnavailable)]
        await XCTAssertThrowsErrorAsync(try await inbox.deleteMessages([kept.recordName], from: phone)) {
            XCTAssertEqual($0 as? DeviceTransportError, .serviceUnavailable)
        }
        service.removeZone(named: "inbox_" + phone.text)
        service.recordDeleteErrors = [:]
        try await inbox.deleteMessages([kept.recordName], from: phone)
    }

    func testDeletionSendsAtMost400RecordsPerRequest() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        try await inbox.deleteMessages((0..<401).map { _ in MessageID.random().text }, from: phone)
        XCTAssertEqual(service.deleteBatchSizes, [400, 1])
    }

    func testDeletionChecksTheFetchGenerationAtEachCloudKitSubmission() async throws {
        let access = DeviceUpgradeAccess(enabled: true)
        let permit = DeviceSendPermit(access: access, epoch: access.generation)
        let service = FakeCloudKitService(afterDeleteBatch: { access.setAvailable(false) })
        let inbox = CloudKitDeviceTransport(service: service, deviceID: phone, platform: .iOS)
        _ = try await inbox.prepareInbox()
        let names = (0..<401).map { _ in MessageID.random().text }
        await XCTAssertThrowsErrorAsync(try await inbox.deleteMessages(names, from: phone, permit: permit)) {
            XCTAssertEqual($0 as? DeviceMessageRefusal, .bindingMismatch)
        }
        XCTAssertEqual(service.deleteBatchSizes, [400])
    }

    func testRepeatedDisableInvalidatesOutstandingFetchesEvenWhileUnavailable() async throws {
        let access = DeviceUpgradeAccess(enabled: true)
        access.setAvailable(false)
        let generation = access.generation
        let permit = DeviceSendPermit(access: access, epoch: generation)
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        let names = [MessageID.random().text]
        await XCTAssertThrowsErrorAsync(try await inbox.deleteMessages(names, from: phone, permit: permit))
        access.setAvailable(false)
        XCTAssertNotEqual(access.generation, generation)
        access.setAvailable(true)
        await XCTAssertThrowsErrorAsync(try await inbox.deleteMessages(names, from: phone, permit: permit))
        XCTAssertTrue(service.deleteBatchSizes.isEmpty)
    }

    func testRemovingTheInboxDeletesTheZoneAndBothSubscriptions() async throws {
        let inbox = transport(phone, .iOS)
        _ = try await inbox.prepareInbox()
        try await inbox.removeInbox()
        XCTAssertEqual(service.zoneNames, [])
        XCTAssertNil(service.storedSubscription("inbox_\(phone.text)_alert"))
        XCTAssertNil(service.storedSubscription("inbox_\(phone.text)_quiet"))
        try await inbox.removeInbox()
    }

    func testLateMissingZoneAnswersCannotRecreateARemovedInbox() async throws {
        let gate = Gate()
        let service = FakeCloudKitService(beforeMessageFetch: { await gate.wait() })
        let inbox = CloudKitDeviceTransport(service: service, deviceID: phone, platform: .iOS)
        _ = try await inbox.prepareInbox()
        let poll = Task { try await inbox.fetchInboxChanges(of: phone, since: nil) }
        let named = Task { try await inbox.fetchMessages(named: [MessageID.random().text], from: phone) }
        try await gate.waitForArrivals(2)
        await inbox.removeInboxBestEffort(timeout: .seconds(2))
        XCTAssertTrue(service.zoneNames.isEmpty, "deletion finishes while both reads are suspended")
        gate.open()
        await XCTAssertThrowsErrorAsync(try await poll.value)
        await XCTAssertThrowsErrorAsync(try await named.value)
        await XCTAssertThrowsErrorAsync(try await inbox.prepareInbox())
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: nil), .temporarilyUnavailable)
        XCTAssertTrue(service.zoneNames.isEmpty)
        XCTAssertEqual(service.savedZoneNames.count, 1)
        XCTAssertEqual(service.savedSubscriptionIDs.count, 2)
    }

    func testLatePreparationCannotSaveSubscriptionsAfterRemoval() async throws {
        let gate = Gate()
        service.duringSubscriptionFetch = { await gate.wait() }
        let inbox = transport(mac, .macOS)
        let preparation = Task { try await inbox.prepareInbox() }
        try await gate.waitForArrivals(1)
        await inbox.removeInboxBestEffort(timeout: .seconds(2))
        XCTAssertTrue(service.zoneNames.isEmpty, "deletion finishes while preparation is suspended")
        gate.open()
        await XCTAssertThrowsErrorAsync(try await preparation.value)
        XCTAssertTrue(service.savedSubscriptionIDs.isEmpty)
        XCTAssertTrue(service.zoneNames.isEmpty)
    }

    func testRemovalWaitsForAnAlreadySubmittedZoneSave() async throws {
        let gate = Gate()
        let service = FakeCloudKitService(beforeZoneSave: { await gate.wait() })
        let inbox = CloudKitDeviceTransport(service: service, deviceID: mac, platform: .macOS)
        let preparation = Task { try await inbox.prepareInbox() }
        try await gate.waitForArrivals(1)
        let removal = Task { try await inbox.removeInbox() }
        // Wait until removal has entered the actor while the save is still outstanding.
        for _ in 0..<400 where !inbox.isRetired {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(inbox.isRetired)
        gate.open()
        try await removal.value
        await XCTAssertThrowsErrorAsync(try await preparation.value)
        XCTAssertEqual(service.savedZoneNames.count, 1)
        XCTAssertTrue(service.zoneNames.isEmpty)
        XCTAssertTrue(service.savedSubscriptionIDs.isEmpty)
    }

    func testRetirementRejectsAnUnsubmittedPublicationAndDrainsASubmittedOne() async throws {
        for alreadySubmitted in [false, true] {
            let gate = Gate()
            defer { gate.open() }
            let service = FakeCloudKitService(beforeRecordSubmission: { if !alreadySubmitted { await gate.wait() } },
                                              afterRecordSubmission: { if alreadySubmitted { await gate.wait() } })
            let inbox = CloudKitDeviceTransport(service: service, deviceID: mac, platform: .macOS)
            _ = try await inbox.prepareInbox()
            let publication = envelope(.cardPublication, to: mac)
            let save = Task { try await inbox.send(publication) }
            try await gate.waitForArrivals(1)
            let removal = Task { try await inbox.removeInbox() }
            for _ in 0..<400 where !inbox.isRetired { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(inbox.isRetired)
            if alreadySubmitted {
                XCTAssertFalse(service.zoneNames.isEmpty)
                gate.open()
                await XCTAssertThrowsErrorAsync(try await save.value)
            } else {
                for _ in 0..<400 where !service.zoneNames.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
                XCTAssertTrue(service.zoneNames.isEmpty)
                gate.open()
                await XCTAssertThrowsErrorAsync(try await save.value) { XCTAssertTrue($0 is CancellationError) }
            }
            try await removal.value
            XCTAssertEqual(service.createdRecords.count, alreadySubmitted ? 1 : 0)
            XCTAssertTrue(service.zoneNames.isEmpty)
        }
    }

    // MARK: Errors

    func testPreparationSendAndBatchedDeletionInvalidateAuthenticationAtTheirOwnEpoch() async throws {
        let access = DeviceUpgradeAccess(enabled: true)
        let signalled = expectation(description: "one recheck per failed current epoch")
        signalled.expectedFulfillmentCount = 3
        access.onAuthenticationFailure { _ in
            XCTAssertNil(try? access.token())
            signalled.fulfill()
        }
        let inbox = transport(phone, .iOS)
        let permit = try access.permit()
        service.subscriptionAnswers = ["inbox_\(phone.text)_quiet": CKError(.notAuthenticated)]
        await XCTAssertThrowsErrorAsync(try await inbox.fetchInboxChanges(of: phone, since: nil, permit: permit))
        XCTAssertFalse(permit.isValid)
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        let sender = try access.permit()
        _ = CloudKitErrorMapping.transportError(for: CKError(.notAuthenticated), permit: permit)
        XCTAssertTrue(sender.isValid, "a late answer cannot suspend the recovered account")
        service.nextCreateErrors = [CKError(.accountTemporarilyUnavailable)]
        await XCTAssertThrowsErrorAsync(try await inbox.send(envelope(), permit: sender))
        XCTAssertFalse(sender.isValid)
        access.finishRecheck(access.beginRecheck(), account: "synthetic-account") { true }
        let deletion = try access.permit()
        service.recordDeleteErrors = ["0": CKError(.quotaExceeded), "1": CKError(.notAuthenticated)]
        await XCTAssertThrowsErrorAsync(try await inbox.deleteMessages((0...400).map(String.init), from: phone, permit: deletion)) {
            XCTAssertEqual($0 as? DeviceTransportError, .notAuthenticated)
        }
        XCTAssertEqual(service.deleteBatchSizes, [400])
        await fulfillment(of: [signalled], timeout: 1)
    }

    func testCloudKitErrorsMapToTransportErrors() throws {
        let cases: [(Error, DeviceTransportError)] = [
            (CKError(.networkUnavailable), .networkUnavailable),
            (CKError(.networkFailure), .networkUnavailable),
            (CKError(.networkFailure, userInfo: [NSUnderlyingErrorKey: URLError(.timedOut)]), .networkUnavailable),
            (CKError(.networkFailure, userInfo: [NSUnderlyingErrorKey: URLError(.networkConnectionLost)]), .connectionLost),
            (CKError(.networkFailure, userInfo: [NSUnderlyingErrorKey: NSError(
                domain: "CKInternalErrorDomain", code: 1000,
                userInfo: [NSUnderlyingErrorKey: NSError(domain: NSURLErrorDomain, code: NSURLErrorNetworkConnectionLost)])]),
             .connectionLost),
            (CKError(.serverResponseLost), .connectionLost),
            (URLError(.notConnectedToInternet), .networkUnavailable),
            (URLError(.networkConnectionLost), .connectionLost),
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 12.5]), .rateLimited(retryAfter: 12.5)),
            (CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 3.0]), .rateLimited(retryAfter: 3)),
            (CKError(.requestRateLimited), .rateLimited(retryAfter: nil)),
            (CKError(.quotaExceeded), .quotaExceeded),
            (CKError(.notAuthenticated), .notAuthenticated),
            (CKError(.accountTemporarilyUnavailable), .notAuthenticated),
            (CKError(.zoneNotFound), .recipientUnreachable),
            (CKError(.userDeletedZone), .recipientUnreachable),
            (CKError(.changeTokenExpired), .changeTokenExpired),
            (CKError(.serviceUnavailable), .serviceUnavailable),
            (CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 30.0]), .rateLimited(retryAfter: 30)),
            (CKError(.internalError), .serviceUnavailable),
            (CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["a": CKError(.quotaExceeded)]]), .quotaExceeded),
            (CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["a": CKError(.serverResponseLost)]]), .connectionLost),
            (DeviceTransportError.notAuthenticated, .notAuthenticated),
            (CocoaError(.fileNoSuchFile), .serviceUnavailable),
        ]
        for (error, expected) in cases {
            let permit = try DeviceUpgradeAccess(enabled: true).permit()
            XCTAssertEqual(CloudKitErrorMapping.transportError(for: error, permit: permit) as? DeviceTransportError, expected, "\(error)")
            XCTAssertEqual(permit.isValid, expected != .notAuthenticated)
        }
    }

    // MARK: Account

    func testOnlyTheCurrentAccountProbeCanSuspendTrafficAtAuthenticationFailure() async throws {
        let access = DeviceUpgradeAccess(enabled: true), inbox = transport(phone, .iOS)
        let old = access.accountProbeFailure(for: access.beginRecheck())
        let current = access.beginRecheck()
        let permit = try access.permit()
        service.statusError = CKError(.notAuthenticated)
        _ = await inbox.accountState(storedUserRecordName: nil, onAuthenticationFailure: old)
        XCTAssertTrue(permit.isValid)
        _ = await inbox.accountState(storedUserRecordName: nil, onAuthenticationFailure: access.accountProbeFailure(for: current))
        XCTAssertFalse(permit.isValid)
        XCTAssertTrue(access.isCurrentCheck(current), "the platform can still apply this probe's account answer")
    }

    func testAStalledAccountProbeEndsAtItsDeadlineAndItsLateAnswerIsDropped() async throws {
        let access = DeviceUpgradeAccess(enabled: true), inbox = transport(phone, .iOS)
        let stale = access.beginRecheck()
        let held = Gate(), lateFailure = Gate()
        lateFailure.open()
        service.duringAccountStatus = { await held.wait() }
        service.statusError = CKError(.notAuthenticated)
        let failure = access.accountProbeFailure(for: stale)
        let probe = Task { await inbox.accountState(storedUserRecordName: nil) { failure(); Task { await lateFailure.wait() } } }
        try await held.waitForArrivals(1)
        clock.advance(by: CloudKitDeviceTransport.accountProbeDeadline)
        await XCTAssertEqualAsync(await probe.value, .temporarilyUnavailable)
        // The platform checks again and reopens traffic before the stalled call answers.
        let newer = access.beginRecheck()
        access.finishRecheck(newer, account: "_first") { true }
        let permit = try access.permit()
        held.open()
        try await waitForNoAccountProbe(inbox)
        XCTAssertEqual(lateFailure.arrived, 0, "a caller that gave up gets no late answer")
        XCTAssertTrue(permit.isValid)
        service.duringAccountStatus = nil
        service.statusError = nil
        service.userRecordNameValue = "_first"
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: "_first"), .available(userRecordName: "_first"))
    }

    /// During a stall one probe stays out per transport. A caller that asked after it started waits on the
    /// transport for a fresh probe, is removed at its own deadline and leaves nothing behind, and a status
    /// that arrives after every caller gave up asks for no user record.
    func testAStalledProbeLeavesNoWaitersAndAnExpiredOneStopsAtTheStatus() async throws {
        let inbox = transport(phone, .iOS), held = Gate()
        service.duringAccountStatus = { await held.wait() }
        let first = Task { await inbox.accountState(storedUserRecordName: nil) }
        try await held.waitForArrivals(1)
        clock.advance(by: 10)
        let second = Task { await inbox.accountState(storedUserRecordName: nil) }
        try await waitForAccountWaiters(inbox, count: 2)
        clock.advance(by: 20)
        await XCTAssertEqualAsync(await first.value, .temporarilyUnavailable)
        await XCTAssertEqualAsync(await inbox.accountWaiters.count, 1)
        clock.advance(by: 10)
        await XCTAssertEqualAsync(await second.value, .temporarilyUnavailable)
        await XCTAssertEqualAsync(await inbox.accountWaiters.count, 0)
        XCTAssertEqual(held.arrived, 1, "no second probe while the first is out")
        XCTAssertEqual(service.accountCalls.status, 1)
        service.userRecordNameValue = "_late"
        held.open()
        try await waitForNoAccountProbe(inbox)
        XCTAssertEqual(service.accountCalls.userRecord, 0, "nobody waited for the user record any more")
        XCTAssertEqual(service.accountCalls.status, 1, "no caller left that needs a fresh probe")
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: nil), .available(userRecordName: "_late"))
        XCTAssertEqual(service.accountCalls.status, 2)
        XCTAssertEqual(service.accountCalls.userRecord, 1)
    }

    /// Review round 3: an account change while a probe is out. The check that follows it must not take
    /// that probe's answer for the old account; a fresh probe answers it with the new one.
    func testAnAccountChangeDuringAProbeIsAnsweredByAFreshProbe() async throws {
        let inbox = transport(phone, .iOS), held = Gate()
        service.userRecordNameValue = "_A"
        service.duringUserRecordName = { await held.wait() }
        let before = Task { await inbox.accountState(storedUserRecordName: "_A") }
        try await held.waitForArrivals(1)
        // The account changes; the platform closes traffic and checks again.
        service.userRecordNameValue = "_B"
        let after = Task { await inbox.accountState(storedUserRecordName: "_A") }
        try await waitForAccountWaiters(inbox, count: 2)
        held.open()
        await XCTAssertEqualAsync(await after.value, .accountChanged(userRecordName: "_B"))
        await XCTAssertEqualAsync(await before.value, .temporarilyUnavailable, "an older check's answer is dropped")
        XCTAssertEqual(service.accountCalls.status, 2)
        XCTAssertEqual(service.accountCalls.userRecord, 2)
    }

    /// Review round 4: a deadline timer that is due but has not run yet. A status that comes after the
    /// deadline asks for no user record, and a user record that comes after it is not delivered.
    func testAnOverdueAccountTimerDropsALateAnswer() async throws {
        let clock = OverdueTimerClock()
        let inbox = CloudKitDeviceTransport(service: service, deviceID: phone, platform: .iOS, clock: clock, log: log.sink)
        let status = Gate(), record = Gate()
        service.userRecordNameValue = "_late"
        service.duringAccountStatus = { await status.wait() }
        let afterStatus = Task { await inbox.accountState(storedUserRecordName: nil) }
        try await status.waitForArrivals(1)
        clock.advance(by: CloudKitDeviceTransport.accountProbeDeadline)
        status.open()
        await XCTAssertEqualAsync(await afterStatus.value, .temporarilyUnavailable)
        XCTAssertEqual(service.accountCalls.userRecord, 0, "no user record after the last deadline")
        service.duringAccountStatus = nil
        service.duringUserRecordName = { await record.wait() }
        let afterRecord = Task { await inbox.accountState(storedUserRecordName: nil) }
        try await record.waitForArrivals(1)
        clock.advance(by: CloudKitDeviceTransport.accountProbeDeadline)
        record.open()
        await XCTAssertEqualAsync(await afterRecord.value, .temporarilyUnavailable, "the late answer is not delivered")
        XCTAssertEqual(service.accountCalls.userRecord, 1)
        await XCTAssertEqualAsync(await inbox.accountWaiters.count, 0)
    }

    private func waitForAccountWaiters(_ inbox: CloudKitDeviceTransport, count: Int) async throws {
        for _ in 0..<400 {
            if await inbox.accountWaiters.count == count { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("the callers did not wait")
    }

    private func waitForNoAccountProbe(_ inbox: CloudKitDeviceTransport) async throws {
        for _ in 0..<400 {
            if await inbox.accountProbe == nil { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("the account probe did not finish")
    }

    func testAccountStates() async {
        let inbox = transport(phone, .iOS)
        service.userRecordNameValue = "_first"
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: nil), .available(userRecordName: "_first"))
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: "_first"), .available(userRecordName: "_first"))
        service.userRecordNameValue = "_second"
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: "_first"),
                                  .accountChanged(userRecordName: "_second"), "changed while the App was not running")
        let states: [(CKAccountStatus, CloudKitAccountState)] = [
            (.noAccount, .noAccount), (.restricted, .restricted), (.temporarilyUnavailable, .temporarilyUnavailable),
            (.couldNotDetermine, .temporarilyUnavailable),
        ]
        for (status, expected) in states {
            service.status = status
            await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: "_first"), expected, "\(status)")
        }
        service.statusError = CKError(.notAuthenticated)
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: nil), .noAccount)
        service.statusError = CKError(.networkUnavailable)
        await XCTAssertEqualAsync(await inbox.accountState(storedUserRecordName: nil), .temporarilyUnavailable)
    }

    func testAccountChangesFollowTheSystemNotification() async {
        let center = NotificationCenter()
        var changes = CloudKitDeviceTransport.accountChanges(notificationCenter: center).makeAsyncIterator()
        center.post(name: .CKAccountChanged, object: nil)
        center.post(name: .CKAccountChanged, object: nil)
        var count = 0
        for _ in 0..<2 {
            if await changes.next() != nil { count += 1 }
        }
        XCTAssertEqual(count, 2)
    }

    // MARK: Containers

    func testTheModuleCreatesAContainerOnlyFromTheCallersIdentifier() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/AskKeyDevices")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        var creations: [String] = []
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8).components(separatedBy: .newlines)
                .map { $0.components(separatedBy: "//")[0].trimmingCharacters(in: .whitespaces) }
            XCTAssertFalse(code.contains { $0.contains("CKContainer.default") }, file.lastPathComponent)
            creations += code.filter { $0.contains("CKContainer(") }
        }
        XCTAssertEqual(Set(creations), ["container = CKContainer(identifier: containerIdentifier)",
                                        "database = CKContainer(identifier: containerIdentifier).privateCloudDatabase"])
    }
}

/// A clock whose deadline timers are overdue: time moves when the test moves it, but a sleep until a
/// deadline ends only when cancelled, as when the timer's task has not run yet.
private final class OverdueTimerClock: DeviceClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_800_000_000)

    func now() -> Date { lock.withLock { current } }
    func sleep(for interval: TimeInterval) async throws { advance(by: interval) }
    func sleep(until deadline: Date) async throws { try await Task.sleep(nanoseconds: 3_600_000_000_000) }
    func advance(by interval: TimeInterval) { lock.withLock { current = current.addingTimeInterval(interval) } }
}
