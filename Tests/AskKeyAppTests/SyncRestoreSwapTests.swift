import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A restore as the person does it, from the recovery key to the new library (credential-sync spec → Recovery key, rotation and
/// restore). What the swap itself writes is in `SyncRestoreCommitTests`, and what a stop leaves in
/// `SyncRestoreSwapTests+Stops.swift`. Synthetic values only.
final class SyncRestoreSwapTests: SyncRestoreSwapTestCase {
    /// A's library, with one credential.
    func library() async throws -> Mac {
        let a = try await restorable("A")[0]
        try a.create("SYNTHETIC-ONE")
        try await a.sync()
        return a
    }

    static let one = "SYNTHETIC-ONE = synthetic-value, ask"

    // MARK: The whole of it

    /// The last Mac has left, and what it wrote last is known by its final head alone. The key and iCloud bring everything back,
    /// read authentication is on again, and the old library can go once the new one has it all.
    func testARestoreOnceEveryMacIsLost() async throws {
        let a = try await library()
        try a.create("SYNTHETIC-TWO", permission: .allowed)
        try await a.sync()
        a.clock.advance(by: 60)
        try a.change("SYNTHETIC-ONE", to: "synthetic-last")
        try await a.sync()
        var listed: [SyncHead.Version] = []
        for name in ["SYNTHETIC-ONE", "SYNTHETIC-TWO"] {
            let version = try await onServer(a.item(name), for: a)
            listed.append(try XCTUnwrap(version).listing)
        }
        let final = try await a.signedHead(100, listing: listed)
        insert(try await a.sealed(final))
        try await a.leave(naming: final)

        let app = try await openApp(), vault = app.mac.vault, there = server.records(in: Mac.libraryID)
        try vault.updateReadApprovalAuthentication(false, using: .allow)
        let flow = try begin(), preview = try await previewed(flow)
        XCTAssertEqual([preview.credentialsHere, preview.credentials, preview.missing, preview.members.count], [1, 2, 0, 0])
        XCTAssertEqual(app.script.authenticationReasons, [], "looking takes no authentication")
        await flow.restore()
        assertIsRestored(flow)
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing], "one for the swap and the new library")
        XCTAssertEqual(app.approvals, 1)
        XCTAssertTrue(try vault.agentAccessPolicyState().policy.readApprovalAuthentication)
        let restored = ["SYNTHETIC-ONE = synthetic-last, ask", "SYNTHETIC-TWO = synthetic-value, ask"]
        let library = try await assertItIsFounded(with: restored)
        XCTAssertEqual(try vault.syncBinding()?.offersRecoveryKey, true)
        XCTAssertEqual(server.records(in: Mac.libraryID), there, "nothing is written to the old one")

        try declineRecoveryKey()
        try await until("the old library is offered") { app.status?.restoredLibrary?.libraryID == Mac.libraryID }
        try await app.sync.deleteRestoredLibrary(Mac.libraryID, authenticate: app.devices.environment.authenticate)
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing, Self.deleting])
        XCTAssertEqual(server.libraries, [library])
        try await until("nothing is offered any more") { app.status?.restoredLibrary == nil }
        XCTAssertEqual(try app.mac.credentials, restored)
        XCTAssertEqual(try vault.syncBinding()?.isMember, true)
    }

    /// What one credential is, with every byte of its value.
    private struct Content: Equatable {
        let value: CredentialComponentValue?
        var group: String?
        var permission = CredentialPermission.ask, isRecycled = false
    }

    private func contents(_ mac: Mac) throws -> [String: Content] {
        let store = try mac.vault.store, rows = try store.db.read { try CredentialRecord.fetchAll($0) }
        return try rows.reduce(into: [:]) { contents, row in
            let credential = try row.snapshotCredential(key: store.requireCredentialAuthenticationKey(), validating: false)
            contents[credential.name] = Content(value: credential.components.first?.value, group: credential.groupName,
                                                permission: credential.permission, isRecycled: row.deletedAt != nil)
        }
    }

    /// Everything that a library can hold goes to R, and from R's new library, with a key of that one, to another Mac. So the
    /// new library has the content too, and not only as many records.
    func testAnotherMacRestoresFromTheNewLibrary() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1]
        let block = Data((0..<1_024).map { UInt8(truncatingIfNeeded: $0 * 7) })
        var bytes = Data()
        for _ in 0..<5_100 { bytes.append(block) }
        try a.create("SYNTHETIC-ONE", permission: .allowed, group: "SYNTHETIC-TEAM")
        try a.create("SYNTHETIC-HIDDEN", permission: .hidden)
        for name in ["SYNTHETIC-BIN", "SYNTHETIC-TWO-SIDES"] { try a.create(name) }
        try a.recycle("SYNTHETIC-BIN")
        try a.vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .allow)
        _ = try a.vault.createFileCredential(.init(
            name: "SYNTHETIC-FILE", snapshot: .init(originalFilename: "synthetic.bin", bytes: bytes), environmentVariable: "FILE_PATH",
            permission: .ask), using: .allow)
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        for mac in macs { try mac.change("SYNTHETIC-TWO-SIDES", to: "synthetic-\(mac.name)") }
        for _ in 0..<2 { for mac in macs { try await mac.sync() } }
        XCTAssertEqual(try b.vault.syncConflicts().count, 1)

        let app = try await openApp(), flow = try begin(), preview = try await previewed(flow)
        XCTAssertEqual([preview.credentials, preview.openConflicts, preview.missing, preview.needsUpdate], [6, 1, 0, 0])
        await flow.restore()
        assertIsRestored(flow)
        let expected: [String: Content] = [
            "SYNTHETIC-ONE": .init(value: .text("synthetic-value"), group: "SYNTHETIC-TEAM"),
            "SYNTHETIC-HIDDEN": .init(value: .text("synthetic-value"), permission: .hidden),
            "SYNTHETIC-BIN": .init(value: .text("synthetic-value"), isRecycled: true),
            "SYNTHETIC-FILE": .init(value: .file(filename: "synthetic.bin", bytes: bytes)),
            "SYNTHETIC-TWO-SIDES": .init(value: .text("synthetic-A")),
            "SYNTHETIC-TWO-SIDES (from B)": .init(value: .text("synthetic-B")),
        ]
        let restored = try contents(app.mac)
        XCTAssertTrue(restored == expected, "\(restored.keys.sorted())")
        XCTAssertEqual(try app.mac.vault.listCredentialGroups(), ["SYNTHETIC-EMPTY", "SYNTHETIC-TEAM"])

        var key = ""
        let person = SyncRecoveryPerson(at: app.mac, services: app) { key = $0 }
        try await person.carryOut(person.creation)
        try await until("the new library has everything") { app.status?.restoredLibrary != nil }
        let third = services(on: try mac("S"))
        try third.mac.storeIdentity()
        await third.launch()
        let next = try third.devices.beginSyncRestore { "\($0) \($1)" }
        next.key = key
        await next.find()
        guard case .library(let found) = next.phase else { return XCTFail("\(next.phase), \(String(describing: next.failure))") }
        XCTAssertNotEqual(found.libraryID, Mac.libraryID)
        XCTAssertEqual([found.credentials, found.openConflicts, found.missing, found.needsUpdate], [6, 0, 0, 0])
        next.showPreview()
        await next.restore()
        XCTAssertEqual(next.phase, .restored, "\(String(describing: next.failure))")
        let again = try contents(third.mac)
        XCTAssertTrue(again == expected, "\(again.keys.sorted())")
        XCTAssertEqual(try third.mac.vault.listCredentialGroups(), ["SYNTHETIC-EMPTY", "SYNTHETIC-TEAM"])
    }

    /// A fork is decided before there is a preview, and nobody has to authenticate for it.
    func testAForkIsChosenFirst() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        try a.create("SYNTHETIC-ONE")
        for mac in macs { try await mac.sync() }
        let (_, ofB) = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        let app = try await openApp(), flow = try begin()
        await find(in: flow)
        guard case .fork(let fork) = flow.phase else { return XCTFail("\(flow.phase)") }
        await flow.choose(try XCTUnwrap(fork.branches.first { $0.child == ofB.digest }))
        guard case .library(let preview) = flow.phase else { return XCTFail("\(flow.phase)") }
        XCTAssertEqual(Set(preview.members), ["A", "B", "D"])
        flow.showPreview()
        await flow.restore()
        assertIsRestored(flow)
        XCTAssertEqual(app.script.authenticationReasons, [Self.replacing])
        try await assertItIsFounded(with: [Self.one])
    }

    /// Why a key brings nothing, and the person can type another one.
    func testAKeyThatBringsNothing() async throws {
        let a = try await library()
        try await openApp()
        let flow = try begin()
        flow.key = "ABCD"
        await flow.find()
        XCTAssertEqual(flow.failure, .malformedKey)
        flow.key = BackupRecoveryKey.generate().groupedText
        await flow.find()
        XCTAssertEqual(flow.failure, .doesNotOpen)
        a.clock.advance(by: 60)
        let end = try await replace(on: a)
        await find(in: flow)
        XCTAssertEqual(flow.failure, .keyEnded(end.createdAt))
        XCTAssertEqual(flow.phase, .key)
        XCTAssertEqual(flow.key, written.groupedText)
        var newer = try record(end.recordName)
        newer.formatVersion = 2
        insert(newer)
        await flow.find()
        XCTAssertEqual(flow.failure, .needsNewerVersion)
        try assertNothingIsReplaced()
    }

    func testAnEmptyLibraryIsNotRestored() async throws {
        let a = try await library()
        try a.delete("SYNTHETIC-ONE")
        try await a.sync()
        let app = try await openApp(), flow = try begin(), preview = try await previewed(flow)
        XCTAssertEqual(preview.credentials, 0)
        await flow.restore()
        XCTAssertEqual(flow.phase, .preview(preview, hasChanged: false))
        XCTAssertEqual(flow.failure, .nothingToRestore)
        XCTAssertEqual(app.script.authenticationReasons, [])
        try assertNothingIsReplaced()
    }

    // MARK: Something has changed

    /// The other Macs still use the library. Whatever they write before the swap means a new preview and another
    /// authentication, also while the library is read for the second time, and however little it moves the counts.
    func testAChangeOnAnotherMac() async throws {
        for (isDuring, isCounted) in [(false, false), (false, true), (true, false), (true, true)] {
            let name = "during the second reading: \(isDuring), counted: \(isCounted)"
            try await startOver()
            let a = try await library(), app = try await openApp(), flow = try begin(), preview = try await previewed(flow)
            func write() async throws {
                if isCounted { try a.create("SYNTHETIC-TWO") } else { try a.change("SYNTHETIC-ONE", to: "synthetic-next") }
                try await a.sync()
            }
            if isDuring {
                // It is staged only after this.
                let hold = app.hold(.scanZone, at: .request), restoring = Task { await flow.restore() }
                await hold.reached()
                XCTAssertEqual(flow.phase, .checking(preview), name)
                try await write()
                await hold.release()
                await restoring.value
            } else {
                try await write()
                await flow.restore()
            }
            guard case .preview(let next, hasChanged: true) = flow.phase else { return XCTFail("\(flow.phase): \(name)") }
            XCTAssertNil(flow.failure, name)
            XCTAssertEqual(next.credentials, isCounted ? 2 : 1, name)
            XCTAssertNotEqual(next.digests.remote, preview.digests.remote, name)
            XCTAssertEqual(next.digests.local, preview.digests.local, name)
            try assertNothingIsReplaced(name)
            let there = server.records(in: Mac.libraryID)
            await flow.restore()
            assertIsRestored(flow, name)
            XCTAssertEqual(app.script.authenticationReasons, [Self.replacing, Self.replacing], name)
            let one = isCounted ? Self.one : "SYNTHETIC-ONE = synthetic-next, ask"
            try await assertItIsFounded(with: [one] + (isCounted ? ["SYNTHETIC-TWO = synthetic-value, ask"] : []), name)
            XCTAssertEqual(server.records(in: Mac.libraryID), there, name)
            // A goes on in the library that it has.
            try await a.sync()
            XCTAssertEqual(try a.credentials.count, isCounted ? 2 : 1, name)
        }
    }

    /// A Mac that only syncs writes a head now and then, and that alone is no reason to ask again.
    func testAHeadThatSaysNothingNew() async throws {
        let a = try await library()
        try await openApp()
        let flow = try begin(), preview = try await previewed(flow), listed = try await onServer(a.item("SYNTHETIC-ONE"), for: a)
        a.clock.advance(by: 3_600)
        insert(try await a.head(100, listing: [try XCTUnwrap(listed).listing]))
        await flow.restore()
        assertIsRestored(flow, "\(preview)")
        try await assertItIsFounded(with: [Self.one])
    }

    /// Two Macs change the list at once before the swap: the person decides first, and then sees what that means.
    func testAForkThatAppearsBeforeTheSwap() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C"), d = try mac("D")
        try a.create("SYNTHETIC-ONE")
        for mac in macs { try await mac.sync() }
        let app = try await openApp(), flow = try begin()
        _ = try await previewed(flow)
        let (ofA, _) = try await fork(a, { try await a.add(c) }, { try await b.add(d) })
        await flow.restore()
        guard case .fork(let fork) = flow.phase else { return XCTFail("\(flow.phase)") }
        try assertNothingIsReplaced()
        await flow.choose(try XCTUnwrap(fork.branches.first { $0.child == ofA.digest }))
        guard case .preview(let next, hasChanged: true) = flow.phase else { return XCTFail("\(flow.phase)") }
        XCTAssertEqual(Set(next.members), ["A", "B", "C"])
        // That side is gone again, and the other one was never chosen.
        server.deleteRecord(named: ofA.recordName.text, in: Mac.libraryID)
        await flow.restore()
        guard case .preview(let other, hasChanged: true) = flow.phase else { return XCTFail("\(flow.phase)") }
        XCTAssertEqual(Set(other.members), ["A", "B", "D"])
        try assertNothingIsReplaced()
        await flow.restore()
        assertIsRestored(flow)
        XCTAssertEqual(app.script.authenticationReasons.count, 3)
        try await assertItIsFounded(with: [Self.one])
    }

    /// The person or an agent changes something on this Mac while the system asks, so what goes is not what they saw.
    func testAChangeOnThisMac() async throws {
        for isCounted in [false, true] {
            try await startOver()
            _ = try await library()
            let app = try await openApp(), flow = try begin(), preview = try await previewed(flow)
            app.script.duringAuthentication = {
                do {
                    if isCounted {
                        try self.create("SYNTHETIC-NEW", "synthetic-new", on: app.mac)
                    } else {
                        try app.mac.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
                    }
                } catch { XCTFail("\(error)") }
            }
            await flow.restore()
            app.script.duringAuthentication = nil
            guard case .preview(let next, hasChanged: true) = flow.phase else { return XCTFail("\(flow.phase)") }
            XCTAssertEqual(next.credentialsHere, isCounted ? 2 : 1)
            XCTAssertNotEqual(next.digests.local, preview.digests.local)
            XCTAssertEqual(next.digests.remote, preview.digests.remote)
            XCTAssertNil(try app.mac.vault.syncBinding())
            await flow.restore()
            assertIsRestored(flow)
            try await assertItIsFounded(with: [Self.one])
        }
    }

    /// The same after the second reading, when only the transaction can still tell: what the last scan staged is looked at again.
    func testAChangeOnThisMacDuringTheSwap() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin(), preview = try await previewed(flow), keys = app.mac.library.keys
        keys.afterDeviceSave = {
            guard $0 == .syncAllowRemote else { return }
            keys.afterDeviceSave = nil
            try app.mac.vault.createCredentialGroup("SYNTHETIC-GROUP", using: .allow)
        }
        await flow.restore()
        guard case .preview(let next, hasChanged: true) = flow.phase else { return XCTFail("\(flow.phase), \(String(describing: flow.failure))") }
        XCTAssertNotEqual(next.digests.local, preview.digests.local)
        XCTAssertEqual(app.log.count(.scan), 2)
        try assertNothingIsReplaced()
        await flow.restore()
        assertIsRestored(flow)
        try await assertItIsFounded(with: [Self.one])
    }

    // MARK: The person says no

    func testAnAuthenticationThatDoesNotSucceed() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin(), preview = try await previewed(flow), scans = app.log.count(.scan)
        app.script.authenticationResults = [.cancelled, .failed]
        for failure in [nil, SyncRestoreFlow.Failure.notAuthenticated] {
            await flow.restore()
            XCTAssertEqual(flow.phase, .preview(preview, hasChanged: false))
            XCTAssertEqual(flow.failure, failure)
        }
        XCTAssertEqual(app.log.count(.scan), scans, "nothing is read for it")
        try assertNothingIsReplaced()
        await flow.restore()
        assertIsRestored(flow)
    }

    /// This side ends the key without opening any item that would notice the cancellation.
    func testCancellingAChoiceIgnoresItsAnswer() async throws {
        let macs = try await restorable("A", "B"), a = macs[0], b = macs[1], c = try mac("C")
        let (_, removed) = try await fork(a, { try await a.add(c) }, { try await self.removeKey(on: b) })
        try await openApp()
        let flow = try begin()
        await find(in: flow)
        guard case .fork(let fork) = flow.phase else { return XCTFail("\(flow.phase)") }
        let side = try XCTUnwrap(fork.branches.first { $0.child == removed.digest })
        withObservationTracking { _ = flow.phase } onChange: {
            Task { @MainActor in flow.cancel() }
        }
        await flow.choose(side)
        XCTAssertEqual(flow.phase, .fork(fork))
        XCTAssertNil(flow.failure)
    }

    /// Reading can be cancelled, and goes back to where it came from. The founding cannot: what was here is gone.
    func testCancelling() async throws {
        _ = try await library()
        let app = try await openApp(), flow = try begin()
        XCTAssertFalse(flow.isCancellable)
        app.prepare { _ in _ = app.hold(.scanZone) }
        let finding = Task { await self.find(in: flow) }
        try await until("it reads") { app.log.events.last == .scan }
        XCTAssertEqual(flow.phase, .reading)
        XCTAssertTrue(flow.isCancellable)
        flow.cancel()
        await finding.value
        XCTAssertEqual(flow.phase, .key)
        XCTAssertNil(flow.failure)
        XCTAssertEqual(flow.key, written.groupedText)

        // CloudKit answers all the same, and nobody wants to know any more that this key opens nothing.
        let late = app.hold(.scanZone, ignoringCancel: true)
        flow.key = BackupRecoveryKey.generate().groupedText
        let trying = Task { await flow.find() }
        await late.reached()
        flow.cancel()
        await late.release()
        await trying.value
        XCTAssertEqual(flow.phase, .key)
        XCTAssertNil(flow.failure)

        let preview = try await previewed(flow), hold = app.hold(.scanZone), restoring = Task { await flow.restore() }
        await hold.reached()
        XCTAssertTrue(flow.isCancellable)
        flow.cancel()
        await restoring.value
        XCTAssertEqual(flow.phase, .preview(preview, hasChanged: false))
        XCTAssertNil(flow.failure)
        try assertNothingIsReplaced()

        var last: InMemorySyncTransport.Hold?
        app.prepare { _ in last = app.hold(.createZone) }
        let again = Task { await flow.restore() }
        try await until("it founds") { last != nil }
        await last?.reached()
        XCTAssertEqual(flow.phase, .founding)
        XCTAssertFalse(flow.isCancellable)
        flow.cancel()
        await last?.release()
        await again.value
        assertIsRestored(flow)
        XCTAssertEqual(app.script.authenticationReasons.count, 2, "a try that was cancelled counts for no other one")
        try await assertItIsFounded(with: [Self.one])
    }
}
