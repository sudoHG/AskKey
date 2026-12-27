import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// **Remove…** with **Replace…**: one flow for both, which shows the new key in the same sheet and ends with it.
extension SyncSettingsViewModelTests {
    /// D has set the key, and A is about to remove C and to replace the key.
    private func replacing(line: UInt = #line) async throws -> (a: SyncServicesMac, page: SyncTestPage, others: [Mac], target: SyncDigest) {
        let (a, page, others) = try await openLibrary(["C", "D"], keyOf: "D", line: line), target = try await openRemove(page, others[0], line: line)
        answer(page, .replace, line: line)
        return (a, page, others, target)
    }

    private static let working = SyncRemoveValues(mac: "C", stage: .removing, recoveryKey: .setByAnother, choice: .replace, canReplaceKey: true)

    func testARemoveReplacesTheKey() async throws {
        let (a, page, _, target) = try await replacing()
        a.script.duringAuthentication = {
            XCTAssertEqual(page.remove, Self.working)
            page.removing.remove()
        }
        let hold = a.hold(.send)
        page.removing.remove()
        page.removing.remove()
        await hold.reached()
        XCTAssertEqual(page.remove, Self.working)
        await hold.release()
        try await until("the key is shown") { page.newKey != nil }
        XCTAssertNil(page.remove, "the key has its own screens")
        XCTAssertEqual(a.script.authenticationReasons, ["remove a Mac from sync"], "one prompt for both")

        let text = try XCTUnwrap(page.newKey?.key.groupedText)
        page.model.recoveryKeyActions.type("SYNTHETIC-TYPED")
        let followed = try XCTUnwrap(Mirror(reflecting: page.model).children.first { $0.label == "followed" }?.value)
        for printed in [String(reflecting: followed), String(reflecting: page.values), String(reflecting: page.remove), String(reflecting: page.stage)] {
            for secret in [text, text.replacingOccurrences(of: "-", with: ""), "SYNTHETIC-TYPED"] { XCTAssertFalse(printed.contains(secret)) }
        }
        try await save(page)
        try await until("the rows say it") { page.members == ["A", "D"] && page.keyRow?.lines == ["Set by A"] }
        let removed = try await removes(a)
        XCTAssertEqual(removed.map(\.target), [target])
        guard case .replace? = removed.first?.key else { return XCTFail("the Remove brings the new key") }
        XCTAssertEqual(a.prompts, 1)
    }

    /// A prompt that did not get through leads back to the choice, and nothing was done.
    func testAPromptThatReplacesNothing() async throws {
        let (a, page, _, _) = try await replacing(), before = statements
        a.script.authenticationResults = [.cancelled, .failed]
        for failure in [SyncFailure.authenticationCancelled, .authenticationFailed] {
            page.removing.remove()
            try await until("it says why") { page.remove?.failure == failure }
            XCTAssertEqual(page.remove?.stage, .confirming)
            XCTAssertEqual(page.remove?.choice, .replace)
            XCTAssertNil(a.devices.syncRecoveryKeys?.open)
        }
        XCTAssertEqual(statements, before)
        page.removing.remove()
        try await save(page)
        XCTAssertEqual(a.prompts, 3)
    }

    /// Without a connection the consent stands: **Try Again** asks nobody. Any way out ends both.
    func testWithoutAConnectionNothingIsReplaced() async throws {
        for way in ["Try Again", "Close", "Cancel", "the page", "the session"] {
            let (a, page, _, target) = try await replacing(), before = statements
            a.log.onSend { $0.hasStatement ? .init(error: .networkUnavailable, isSaved: false) : nil }
            page.removing.remove()
            try await until("it says why: \(way)") { page.remove?.stage == .recoveryKey(.failed(Self.offline)) }
            a.log.onSend(nil)
            a.mac.clock.advance(by: SyncTransportWait.standard)
            switch way {
            case "Try Again":
                page.removing.recoveryKey.tryAgain()
                page.removing.recoveryKey.tryAgain()
                XCTAssertEqual(page.remove, Self.working)
                try await save(page)
                try await until("C is off the list") { page.members == ["A", "D"] }
                XCTAssertEqual(a.prompts, 1)
                continue
            case "Close":
                page.removing.recoveryKey.close()
                XCTAssertNil(page.remove)
            case "Cancel": page.removing.cancel()
            case "the page": page.model.pageClosed()
            default: page.window.hasManagementSession = false
            }
            try await until("the sheet closes: \(way)") { page.remove == nil && page.stage == nil }
            XCTAssertNil(a.devices.syncRecoveryKeys?.open, way)
            a.devices.screenDidUnlockOrWake()
            try await quiet(a, "A has read: \(way)")
            XCTAssertEqual(statements, before, way)
            let isMember = try await chain(a).state.isMember(target)
            XCTAssertTrue(isMember, way)
            XCTAssertEqual(a.devices.syncRemoval?.states, [:], way)
        }
    }

    /// Before the person has consented the key becomes another one, also while the flow for the new key has begun already. They
    /// decide again, about that one.
    func testAnotherKeyBeforeTheConsent() async throws {
        for hasBegun in [false, true] {
            let (a, page, others, target) = try await replacing(), before = a.status?.recoveryKey?.statement, name = "begun: \(hasBegun)"
            try await others[1].changeKey(.replace, seed: 6)
            if hasBegun {
                // Every step of a flow waits for the services to compare what runs.
                let compared = a.sync.onCompare, (stream, gate) = AsyncStream.makeStream(of: Void.self)
                a.sync.onCompare = {
                    for await _ in stream { break }
                    await compared?()
                }
                page.removing.remove()
                try await until("the flow has begun") { a.devices.syncRecoveryKeys?.open != nil }
                try await a.sync.running?.coordinator.refresh()
                XCTAssertEqual(page.remove, Self.working)
                a.sync.onCompare = compared
                gate.finish()
            } else {
                a.devices.screenDidUnlockOrWake()
                try await until("A knows it") { a.status?.recoveryKey.map { $0.statement != before } ?? false }
                page.removing.remove()
            }
            try await until("it is read again: \(name)") { page.remove?.isAuthenticating == false && page.remove?.isChanged == true }
            XCTAssertEqual(page.remove, SyncRemoveValues(mac: "C", stage: .confirming, recoveryKey: .setByAnother, canReplaceKey: true,
                                                         isChanged: true), name)
            XCTAssertNil(a.devices.syncRecoveryKeys?.open, name)
            XCTAssertEqual(a.prompts, 0, name)
            page.removing.choose(.replace)
            page.removing.remove()
            try await save(page)
            let removed = try await removes(a)
            XCTAssertEqual(removed.map(\.target), [target], name)
            XCTAssertEqual(a.prompts, 1, name)
        }
    }

    /// After it the Remove goes on without the new key, and the sheet offers one only where none is set.
    func testAnotherKeyAfterTheConsent() async throws {
        for (change, isWatched) in [(.replace, true), (.remove, true), (.remove, false)] as [(Mac.KeyChange, Bool)] {
            let (a, page, others, target) = try await replacing(), name = "\(change), watched: \(isWatched)"
            let hold = a.hold(.send, at: .request)
            page.removing.remove()
            await hold.reached()
            try await others[1].changeKey(change, seed: 6)
            let second = a.hold(.send, at: .request)
            await hold.release()
            await second.reached()
            XCTAssertEqual(page.remove?.stage, .removing, name)
            if !isWatched {
                page.removing.close()
                XCTAssertNil(page.remove, name)
            }
            await second.release()
            try await until("it has ended: \(name)") { page.remove == nil && page.members == ["A", "D"] }
            XCTAssertEqual(page.stage, change == .remove && isWatched ? .offer : nil, name)
            XCTAssertNil(page.newKey, "the new key is worth nothing: \(name)")
            try await until("there is nothing left to say: \(name)") { a.devices.syncRemoval?.states == [:] }
            let removed = try await removes(a)
            XCTAssertEqual(removed.map(\.target), [target], name)
            XCTAssertEqual(removed.first?.key, .keep, name)
            XCTAssertEqual(a.prompts, 1, name)
        }
    }

    /// What was to be said about the key is not said on a later visit.
    func testAKeyThatWasLostWithoutThePage() async throws {
        let (a, page, others, target) = try await replacing(), hold = a.hold(.send, at: .request)
        page.removing.remove()
        await hold.reached()
        try await others[1].changeKey(.remove)
        let second = a.hold(.send, at: .request)
        await hold.release()
        await second.reached()
        page.model.pageClosed()
        await second.release()
        try await until("it has ended") { a.devices.syncRemoval?.states == [target: .removedWithoutNewKey(isKeySet: false)] }
        page.model.pageOpened(in: page.window)
        try await until("it is let go") { a.devices.syncRemoval?.states == [:] && page.members == ["A", "D"] }
        XCTAssertNil(page.remove)
        XCTAssertNil(page.stage)
    }
}
