import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Founding a library as an operation of its own: from any point at which it stops, it goes on with the same library, or is
/// given up only once CloudKit has said that there is none (credential-sync spec → State machines → Founding). B founds with
/// the App's device services, over a fake backend and the in-memory transport. Synthetic values only.
final class SyncFoundingTests: SyncServicesTestCase {
    /// B has credentials of its own, and is in no library.
    func founder() async throws -> SyncServicesMac {
        let b = try alone(), vault = b.mac.vault
        try vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .accepted)
        try create("SYNTHETIC-ASK", on: b)
        try create("SYNTHETIC-ALLOW", on: b, permission: .allowed, group: "SYNTHETIC-GROUP")
        try create("SYNTHETIC-RECYCLED", on: b)
        try b.mac.recycle("SYNTHETIC-RECYCLED")
        await b.launch()
        return b
    }

    func create(_ name: String, on b: SyncServicesMac, permission: CredentialPermission = .ask, group: String? = nil) throws {
        _ = try b.mac.vault.createTextCredential(
            .init(name: name, value: "synthetic-value", groupName: group, permission: permission), using: .accepted)
    }

    func founding(_ b: SyncServicesMac) -> SyncFounding { SyncFounding(libraryID: Mac.libraryID, founder: b.mac.member, userRecordName: Mac.account) }

    func found(_ b: SyncServicesMac, allowRemote: Bool = true) async throws {
        let founding = founding(b), grant = try await b.mac.grant(founding.operation)
        try await b.sync.found(founding, allowRemote: allowRemote, approvedBy: grant)
    }

    /// Goes on with it, and returns how often it asked for a consent, each time to exactly what B founds.
    @discardableResult
    func resume(_ b: SyncServicesMac) async throws -> Int {
        var consents = 0
        try await b.sync.resumeFounding { founding in
            consents += 1
            XCTAssertEqual(founding, self.founding(b))
            return try await b.mac.grant(founding.operation)
        }
        return consents
    }

    /// The process ends, and with it the management session. The person opens the App again.
    func relaunch(_ b: SyncServicesMac) async throws {
        await b.quit()
        b.mac.vault.endManagementSession()
        try b.mac.vault.beginManagementSession(using: .accepted)
        await b.launch()
    }

    /// Nothing carries the founding on by itself.
    func assertItWaits(_ b: SyncServicesMac, _ name: String, line: UInt = #line) async throws {
        try await until("the state says so: \(name)", line: line) { b.state == .unfinished }
        await settle(b)
        let events = b.log.events, rows = try b.mac.rows()
        b.devices.screenDidUnlockOrWake()
        b.devices.managementWindowDidOpen()
        b.devices.handleRemoteNotification(FakeDeviceServicesBackend.syncPushHint)
        await b.devices.devicesOpened()
        await settle(b)
        XCTAssertEqual(b.state, .unfinished, name, line: line)
        XCTAssertEqual(b.log.events, events, name, line: line)
        XCTAssertEqual(try b.mac.rows(), rows, name, line: line)
    }

    /// B is a member, and everything it has is in CloudKit, in the one library, with one Found.
    func assertItIsFounded(_ b: SyncServicesMac, _ name: String = "", items: Int = 4, line: UInt = #line) async throws {
        try await rest(b, "everything is uploaded: \(name)", made: b.log.count(.made), line: line)
        let binding = try XCTUnwrap(b.mac.vault.syncBinding(), line: line)
        XCTAssertTrue(binding.isMember, name, line: line)
        XCTAssertNil(binding.founder, name, line: line)
        XCTAssertEqual(binding.offersRecoveryKey, true, name, line: line)
        XCTAssertNil(try b.mac.vault.unfinishedSyncFounding(), name, line: line)
        XCTAssertEqual([b.status?.confirmedCount, b.status?.itemCount], [items, items], name, line: line)
        XCTAssertEqual(records("i_").count, items, name, line: line)
        XCTAssertEqual(records("s_"), [SyncRecordName.statement(try b.mac.admission).text], name, line: line)
    }

    /// The Found on the chain, as it was signed.
    func foundBytes(_ b: SyncServicesMac) async throws -> Data? {
        try await b.sync.withCoordinator { await $0.pass?.chain.path.first?.bytes }
    }

    /// The names of the items (`i_`) or the statements (`s_`) in CloudKit.
    func records(_ prefix: String, in library: SyncID = Mac.libraryID) -> [String] {
        server.records(in: library).map(\.name).filter { $0.hasPrefix(prefix) }
    }

    /// Nothing of sync's is left in the library, so B can found or join again.
    func assertItIsGone(_ b: SyncServicesMac, _ name: String = "", line: UInt = #line) async throws {
        try await until("the state says so: \(name)", line: line) { b.state == .noLibrary }
        XCTAssertEqual(try b.mac.rows().filter { $0.hasPrefix("sync_") }, [], name, line: line)
        XCTAssertNil(b.sync.running, name, line: line)
    }

    /// B adds another Mac, which then has the same library.
    func join(_ b: SyncServicesMac) async throws -> Mac {
        await b.quit()
        b.mac.openGate()
        try await b.mac.relaunch()
        try await b.mac.coordinator.refresh()
        let a = try mac("A")
        try await b.mac.add(a)
        try await a.join(addedBy: b.mac)
        for mac in [b.mac, a, b.mac] { try await mac.sync() }
        return a
    }

    // MARK: Without a stop

    /// The credentials, recycled ones included, and the groups go without another Mac in the library, and the first one that
    /// is added finds them all.
    func testAFoundingUploadsEverythingThisMacHas() async throws {
        let b = try await founder(), credentials = try b.mac.credentials
        XCTAssertEqual(b.state, .noLibrary)
        XCTAssertEqual(b.log.events, [])
        try await found(b)
        XCTAssertTrue(try XCTUnwrap(b.mac.vault.syncBinding()).isMember)
        try await assertItIsFounded(b)
        XCTAssertEqual(b.log.count(.made), 1, "one coordinator founds it and syncs on")
        XCTAssertEqual(b.log.count(.createZone), 1)
        XCTAssertEqual(b.log.count(.scan), 0, "the engine reads for a founder")
        let a = try await join(b)
        XCTAssertEqual(try a.credentials, credentials)
        XCTAssertEqual(try b.mac.credentials, credentials)
        XCTAssertEqual(try a.vault.listCredentialGroups(), ["SYNTHETIC-EMPTY", "SYNTHETIC-GROUP"])
    }

    /// Each founding is of a library that nobody has, by this Mac's own card.
    func testANewFounding() async throws {
        let b = try alone()
        await b.launch()
        let first = try b.sync.newFounding(named: "Synthetic Mac"), second = try b.sync.newFounding(named: "Synthetic Mac")
        XCTAssertEqual(first.founder.card, b.mac.card)
        XCTAssertEqual(first.founder.displayName, "Synthetic Mac")
        XCTAssertNotEqual(first.libraryID, second.libraryID)
        XCTAssertNotEqual(first.founder.headID, second.founder.headID)
        await settle(b)
        XCTAssertEqual(try b.mac.rows().filter { $0.hasPrefix("sync_") }, [])
        let grant = try await b.mac.authorization.grant([first.operation], in: first.libraryID, reason: "synthetic")
        try await b.sync.found(first, allowRemote: true, approvedBy: grant)
        XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, first.libraryID.rawValue)
        XCTAssertEqual(records("s_", in: first.libraryID).count, 1)
        await b.quit()
        XCTAssertThrowsError(try b.sync.newFounding(named: "Synthetic Mac")) {
            XCTAssertEqual($0 as? SyncUnavailable, SyncUnavailable(state: .waiting(.unknown)))
        }
    }

    /// The person has consented to it with one account signed in, and then there is another.
    func testAnAccountChangeBeforeAFoundingBegins() async throws {
        let b = try await founder(), founding = try b.sync.newFounding(named: "Synthetic Mac")
        XCTAssertEqual(founding.userRecordName, Mac.account)
        let grant = try await b.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
        b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        await b.devices.accountMayHaveChanged()
        try await until("the other one is verified") { b.sync.accountName == "synthetic-other" }
        XCTAssertEqual(try b.sync.newFounding(named: "Synthetic Mac").userRecordName, "synthetic-other")
        await assertThrows(SyncUnavailable(state: .waiting(.accountChanged))) {
            try await b.sync.found(founding, allowRemote: true, approvedBy: grant)
        }
        XCTAssertNil(try b.mac.vault.syncBinding())
        XCTAssertEqual(b.mac.syncKeychainItems, [:])
        XCTAssertEqual(b.log.events, [])
    }

    // MARK: Stops

    struct Stop {
        let name: String
        let prepare: (InMemorySyncTransport) -> Void
        /// Whether a Found is stored and may be in CloudKit, and whether it is.
        var isStored = true, isSaved = false
    }

    var stops: [Stop] {
        [
            Stop(name: "before the zone", prepare: { $0.failNext(.createZone, with: .other) }, isStored: false),
            Stop(name: "the zone's answer is lost", prepare: { $0.failNext(.createZone, with: .other, after: 1) }, isStored: false),
            Stop(name: "before the Found is sent", prepare: { $0.failNext(.fetchRecords, with: .other) }),
            Stop(name: "the Found is not saved", prepare: { $0.failNext(.send, with: .other) }),
            Stop(name: "the Found's answer is lost", prepare: { $0.failNext(.send, with: .other, after: 1) }, isSaved: true),
        ]
    }

    /// What comes between the stop and the next try.
    enum Pause: String, CaseIterable { case nothing = "at once", gate = "with another coordinator", relaunch = "relaunched" }

    func pause(_ b: SyncServicesMac, _ pause: Pause) async throws {
        switch pause {
        case .nothing: break
        case .gate: await b.devices.accountMayHaveChanged()
        case .relaunch: try await relaunch(b)
        }
    }

    /// Stops B's founding there.
    func stopped(_ stop: Stop, allowRemote: Bool = true) async throws -> SyncServicesMac {
        try await closeServices()
        try await startOver()
        let b = try await founder()
        b.prepare(stop.prepare)
        await assertThrows(SyncTransportError.other) { try await self.found(b, allowRemote: allowRemote) }
        XCTAssertEqual(try b.mac.vault.unfinishedSyncFounding()?.founder, b.mac.member, stop.name)
        XCTAssertEqual(try b.mac.stored != nil, stop.isStored, stop.name)
        XCTAssertEqual(records("s_").count, stop.isSaved ? 1 : 0, stop.name)
        return b
    }

    /// It goes on in the same run, whose consent still stands, and after a relaunch, with a new one unless the Found is in
    /// CloudKit already. The Found that was stored is the one that is sent.
    func testAFoundingGoesOnFromEveryStop() async throws {
        for stop in stops {
            for pause in Pause.allCases {
                let name = "\(stop.name), \(pause.rawValue)", b = try await stopped(stop), stored = try b.mac.stored
                let signed = b.approvals, made = b.log.count(.made)
                try await self.pause(b, pause)
                try await assertItWaits(b, name)
                XCTAssertEqual(b.log.count(.made), made, "nobody has gone on with it: \(name)")
                XCTAssertEqual(try b.mac.stored, stored, name)
                let consents = try await resume(b)
                XCTAssertEqual(consents, stop.isSaved || stop.isStored && pause != .relaunch ? 0 : 1, name)
                try await assertItIsFounded(b, name)
                if let stored {
                    let bytes = try await foundBytes(b)
                    XCTAssertEqual(bytes, stored, "the same signature too: \(name)")
                    XCTAssertEqual(b.approvals, signed, name)
                }
                XCTAssertEqual(b.log.count(.scan), 0, name)
                let again = try await resume(b)
                XCTAssertEqual(again, 0, "there is none to go on with: \(name)")
            }
        }
    }

    /// A wait that CloudKit asked for holds for the next try too, which says so at once. Its end lets the founding go on.
    func testAFoundingHonorsTheWait() async throws {
        let b = try await founder(), wait = SyncTransportError.rateLimited(retryAfter: 60)
        b.prepare { $0.failNext(.fetchRecords, with: wait) }
        await assertThrows(wait) { try await self.found(b) }
        try await assertItWaits(b, "with a wait")
        let events = b.log.events
        await assertThrows(wait) { try await self.resume(b) }
        await assertThrows(wait) { try await b.sync.endFounding() }
        try await assertItWaits(b, "still with a wait")
        XCTAssertEqual(b.log.events, events)
        b.mac.clock.advance(by: 60)
        let consents = try await resume(b)
        XCTAssertEqual(consents, 1, "giving it up has ended the first one")
        try await assertItIsFounded(b)
        XCTAssertEqual(b.log.count(.made), 1)
    }

    /// With the Found on the chain, only the management session is needed.
    func testAFoundingGoesOnAfterItsFoundWasFollowed() async throws {
        let b = try await founder(), founding = founding(b), grant = try await b.mac.grant(founding.operation)
        _ = try b.mac.vault.beginSyncFounding(libraryID: founding.libraryID, as: founding.founder, allowRemote: true,
                                              userRecordName: Mac.account)
        _ = try await b.sync.withCoordinator { try await $0.found(founding.founder, approvedBy: grant) }
        XCTAssertEqual(try b.mac.vault.unfinishedSyncFounding()?.isFounded, true)
        XCTAssertEqual(try b.mac.vault.syncMembers().entries.map(\.admission), [try b.mac.admission], "its library stays")
        try await relaunch(b)
        let isGone = try await b.sync.endFounding()
        XCTAssertFalse(isGone)
        try await assertItWaits(b, "with the Found on the chain")
        b.mac.vault.endManagementSession()
        await assertThrows(VaultError.managementAuthenticationRequired) { try await self.resume(b) }
        try await assertItWaits(b, "without the management session")
        try b.mac.vault.beginManagementSession(using: .accepted)
        let consents = try await resume(b)
        XCTAssertEqual(consents, 0)
        try await assertItIsFounded(b)
    }

    /// The management session ends while the Found is on its way, and the consent with it.
    func testTheManagementSessionEndsDuringAFounding() async throws {
        let b = try await founder()
        var hold: InMemorySyncTransport.Hold?
        b.prepare { _ in hold = b.hold(.send) }
        let found = Task { try await self.found(b) }
        try await until("the Found is sent") { hold != nil }
        await hold?.reached()
        b.mac.vault.endManagementSession()
        await hold?.release()
        do {
            try await found.value
            XCTFail("it needs the management session")
        } catch {}
        try await assertItWaits(b, "without the management session")
        try b.mac.vault.beginManagementSession(using: .accepted)
        let consents = try await resume(b)
        XCTAssertEqual(consents, 0, "the Found is in CloudKit")
        try await assertItIsFounded(b)
    }

    /// Another account while the Found is on its way: the founding waits for its own, which goes on with it.
    func testAnAccountChangeDuringAFounding() async throws {
        let b = try await founder()
        var hold: InMemorySyncTransport.Hold?
        b.prepare { _ in hold = b.hold(.send, ignoringCancel: true) }
        let found = Task { try await self.found(b) }
        try await until("the Found is sent") { hold != nil }
        await hold?.reached()
        let rows = try b.mac.rows()
        b.mac.backend.accountState = .available(userRecordName: "synthetic-other")
        b.mac.backend.signalAccountChange()
        try await until("it has stopped") { b.sync.running == nil }
        await hold?.release()
        do {
            try await found.value
            XCTFail("it is another account")
        } catch {}
        await b.devices.accountMayHaveChanged()
        try await assertItWaits(b, "with another account")
        XCTAssertEqual(try b.mac.rows(), rows)
        await assertThrows(SyncUnavailable(state: .waiting(.accountChanged))) { try await self.resume(b) }
        await assertThrows(SyncUnavailable(state: .waiting(.accountChanged))) { try await b.sync.endFounding() }
        XCTAssertEqual(try b.mac.rows(), rows)

        b.mac.backend.accountState = .available(userRecordName: Mac.account)
        await b.devices.accountMayHaveChanged()
        try await assertItWaits(b, "with its own account")
        let consents = try await resume(b)
        XCTAssertEqual(consents, 0, "the Found is in CloudKit")
        try await assertItIsFounded(b)
    }

    /// The next step waits for a call that was cut off and has not returned.
    func testTheNextStepWaitsForTheCallThatWasCutOff() async throws {
        let b = try await founder()
        var hold: InMemorySyncTransport.Hold?
        b.prepare { _ in hold = b.hold(.send, ignoringCancel: true) }
        let found = Task { try await self.found(b) }
        try await until("the Found is sent") { hold != nil }
        await hold?.reached()
        b.mac.reopenGate()
        b.devices.updateSync()
        let next = Task { try await self.resume(b) }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(b.log.count(.made), 1)
        await hold?.release()
        let consents = try await next.value
        XCTAssertEqual(consents, 0, "the Found is in CloudKit")
        do {
            try await found.value
            XCTFail("its gate has closed")
        } catch {}
        try await assertItIsFounded(b)
        XCTAssertEqual(b.log.count(.made), 2)
    }

    /// The identity is reset right before the commit that would make B a member.
    func testAnEndDuringTheLastStep() async throws {
        let b = try await founder(), keys = b.mac.library.keys
        var saves = 0
        keys.afterDeviceSave = {
            guard $0 == .syncAllowRemote else { return }
            saves += 1
            if saves == 2 { try b.mac.vault.store.writeSyncTables { try $0.endBinding(.reset) } }
        }
        await assertThrows(SyncStorageError.bindingEnded) { try await self.found(b) }
        XCTAssertNil(try b.mac.vault.unfinishedSyncFounding())
        try await until("the state says so") { b.state == .ended(.reset) }
        XCTAssertEqual(records("i_"), [])
    }

    /// Without its account it does not begin, and the credentials are not bound before the Found is on the chain.
    func testAFoundingBeginsAndEndsInOrder() async throws {
        let b = try await founder()
        b.mac.backend.accountState = .noAccount
        await b.devices.accountMayHaveChanged()
        try await until("nobody is signed in") { b.devices.account == .noAccount }
        await assertThrows(SyncUnavailable(state: .waiting(.noAccount))) { try await self.found(b) }
        XCTAssertNil(try b.mac.vault.syncBinding())
        XCTAssertEqual(b.mac.syncKeychainItems, [:])

        let other = try await stopped(stops[3]), binding = try XCTUnwrap(other.mac.vault.syncBinding())
        XCTAssertThrowsError(try other.mac.vault.finishSyncFounding(XCTUnwrap(binding.id))) {
            XCTAssertEqual($0 as? SyncStorageError, .bindingEnded)
        }
        XCTAssertEqual(try other.mac.vault.syncBinding(), binding)
    }

    // MARK: The answer to Use Allow from other Macs

    /// Off is kept from before the first call on, so a founding that goes on after a relaunch says Ask every time.
    func testTheAnswerOutlivesEveryStop() async throws {
        for stop in stops {
            let b = try await stopped(stop, allowRemote: false)
            try await relaunch(b)
            XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), .off, stop.name)
            try await resume(b)
            try await assertItIsFounded(b, stop.name)
            XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), .off, stop.name)
        }
    }

    /// An answer that no longer opens is no Yes.
    func testAnAnswerThatDoesNotOpenIsOff() async throws {
        let b = try await stopped(stops[2])
        b.mac.library.keys.deviceItems[.syncAllowRemote] = Data([0])
        try await resume(b)
        XCTAssertEqual(try b.mac.vault.syncAllowRemote(libraryID: Mac.libraryID), .off)
    }

    // MARK: Two at a time

    /// A founding or a library that stands is never replaced, nor is the answer that was given for it.
    func testAnotherFoundingIsRefused() async throws {
        let b = try await stopped(stops[3])
        for isMember in [false, true] {
            if isMember {
                try await resume(b)
                try await assertItIsFounded(b)
            }
            let binding = try b.mac.vault.syncBinding(), stored = try b.mac.stored, keychain = b.mac.syncKeychainItems[.syncAllowRemote]
            let other = try b.sync.newFounding(named: "Synthetic Mac")
            let grant = try await b.mac.authorization.grant([other.operation], in: other.libraryID, reason: "synthetic")
            await assertThrows(SyncStorageError.rowRefused(table: "sync_state")) {
                try await b.sync.found(other, allowRemote: false, approvedBy: grant)
            }
            XCTAssertEqual(try b.mac.vault.syncBinding(), binding)
            XCTAssertEqual(try b.mac.stored, stored)
            XCTAssertEqual(b.mac.syncKeychainItems[.syncAllowRemote], keychain)
        }
    }

    /// Two calls that go on with the same one share the coordinator, and found it once.
    func testTwoCallsGoOnWithOneFounding() async throws {
        let b = try await stopped(stops[1]), made = b.log.count(.made)
        let calls = [Task { try await self.resume(b) }, Task { try await self.resume(b) }]
        for call in calls { _ = try await call.value }
        try await assertItIsFounded(b)
        XCTAssertEqual(b.log.count(.made), made)
    }

    /// Another library is founded while a call for the one that was given up has not returned. It waits for that call's end.
    func testAFoundingRightAfterAnotherWasGivenUp() async throws {
        let b = try await founder()
        var hold: InMemorySyncTransport.Hold?
        b.prepare { _ in hold = b.hold(.createZone, ignoringCancel: true) }
        let first = Task { try await self.found(b) }
        try await until("the zone is created") { hold != nil }
        await hold?.reached()
        let other = try b.sync.newFounding(named: "Synthetic Mac")
        let grant = try await b.mac.authorization.grant([other.operation], in: other.libraryID, reason: "synthetic")
        let isGone = try await b.sync.endFounding()
        XCTAssertTrue(isGone)
        let second = Task { try await b.sync.found(other, allowRemote: true, approvedBy: grant) }
        for _ in 0..<200 { await Task.yield() }
        XCTAssertEqual(b.log.count(.made), 1)
        await hold?.release()
        try await second.value
        do {
            try await first.value
            XCTFail("it was given up")
        } catch {}
        XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, other.libraryID.rawValue)
        XCTAssertEqual(records("s_").count, 0)
        XCTAssertEqual(records("s_", in: other.libraryID).count, 1)
        try await rest(b, "everything is uploaded", made: 2)
    }

    /// A step of any flow gets the coordinator that syncs. Without one it throws, and the state says why.
    func testAStepSharesTheCoordinator() async throws {
        let b = try await founder()
        await assertThrows(SyncUnavailable(state: .noLibrary)) { try await b.sync.withCoordinator { _ in XCTFail("in no library") } }
        try await found(b)
        try await assertItIsFounded(b)
        let running = try XCTUnwrap(b.sync.running?.coordinator)
        let isShared = try await b.sync.withCoordinator { $0 === running }
        XCTAssertTrue(isShared)
        b.mac.backend.accountState = .noAccount
        await b.devices.accountMayHaveChanged()
        await assertThrows(SyncUnavailable(state: .waiting(.noAccount))) {
            try await b.sync.withCoordinator { _ in XCTFail("nobody is signed in") }
        }
        XCTAssertEqual(b.log.count(.made), 1)
    }

    // MARK: What is created meanwhile

    /// Right before the commit that makes B a member: after the answer was stored anew, which is the last thing before it.
    func testACredentialCreatedJustBeforeTheCommitIsUploaded() async throws {
        let b = try await founder(), keys = b.mac.library.keys
        var saves = 0
        keys.afterDeviceSave = {
            guard $0 == .syncAllowRemote else { return }
            saves += 1
            if saves == 2 { try self.create("SYNTHETIC-BEFORE", on: b) }
        }
        try await found(b)
        XCTAssertEqual(saves, 2)
        try await assertItIsFounded(b, items: 5)
        keys.afterDeviceSave = nil
        let a = try await join(b)
        XCTAssertTrue(try a.credentials.contains { $0.hasPrefix("SYNTHETIC-BEFORE") })
    }

    /// Right after it, before B has fetched: like any change of a member's.
    func testACredentialCreatedJustAfterTheCommitIsUploaded() async throws {
        let b = try await founder()
        var hold: InMemorySyncTransport.Hold?
        b.prepare { _ in hold = b.hold(.fetch, at: .request) }
        try await found(b)
        try create("SYNTHETIC-AFTER", on: b)
        XCTAssertEqual(try b.mac.vault.syncPendingIntents().count, 5)
        XCTAssertEqual(records("i_"), [])
        await hold?.release()
        try await assertItIsFounded(b, items: 5)
        let a = try await join(b)
        XCTAssertTrue(try a.credentials.contains { $0.hasPrefix("SYNTHETIC-AFTER") })
    }

    // MARK: After an earlier library

    /// Every credential gets a new item and is uploaded, as in a first founding. Nothing of the earlier library counts.
    func testAFoundingAfterAnEarlierLibrary() async throws {
        let b = try await founder()
        try await found(b)
        try await assertItIsFounded(b)
        let earlier = records("i_")
        try b.mac.vault.store.writeSyncTables { try $0.endBinding(.left) }
        b.devices.updateSync()
        try await until("it has left") { b.state == .ended(.left) }
        let founding = try b.sync.newFounding(named: "Synthetic Mac")
        let grant = try await b.mac.authorization.grant([founding.operation], in: founding.libraryID, reason: "synthetic")
        try await b.sync.found(founding, allowRemote: true, approvedBy: grant)
        XCTAssertEqual(try b.mac.vault.syncBinding()?.libraryID, founding.libraryID.rawValue)
        XCTAssertEqual(try b.mac.vault.syncBinding()?.isMember, true)
        try await until("it runs") { b.isRunning }
        try await rest(b, "everything is uploaded", made: b.log.count(.made))
        let items = records("i_", in: founding.libraryID)
        XCTAssertEqual(items.count, 4)
        XCTAssertTrue(Set(items).isDisjoint(with: earlier))
        XCTAssertTrue(items.contains(SyncRecordName.item(try b.mac.item("SYNTHETIC-ASK")).text))
    }
}
