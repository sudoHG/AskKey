import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A Rotate that stops anywhere, and rows that do not open.
extension SyncRotationTests {
    /// B before the fetch that brings C's Leave with a bit of everything: a version that applies, one that meets this Mac's
    /// own unsent edit, one whose name is taken, and one that the final head leaves out.
    private func eventful() async throws -> Mac {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        insert(try await a.item(Mac.id("edit"), [(a, 1)], "SYNTHETIC-EDIT"))
        insert(try await a.item(Mac.id("taken"), [(a, 1)], "SYNTHETIC-TAKEN"))
        try await b.coordinator.refresh()
        try b.edit(Mac.id("edit"), "SYNTHETIC-EDIT", "synthetic-local")
        let named = [
            try c.version(Mac.id("applied"), [(c, 1)], content: Mac.content("SYNTHETIC-APPLIED")),
            try c.version(Mac.id("colliding"), [(c, 2)], content: Mac.content("SYNTHETIC-TAKEN", "synthetic-other")),
            try c.version(Mac.id("edit"), [(a, 1), (c, 3)], content: Mac.content("SYNTHETIC-EDIT", "synthetic-remote"))
        ]
        let unlisted = try c.version(Mac.id("unlisted"), [(c, 4)], content: Mac.content("SYNTHETIC-UNLISTED"))
        for version in named + [unlisted] { insert(try await c.sealed(version)) }
        let final = try await c.signedHead(listing: named.map(\.listing))
        insert(try await c.sealed(final))
        try await c.leave(naming: final)
        return b
    }

    /// Everything that follows a Rotate does so in the fetch that appends it: what the final head left out is held, the
    /// leaver's Credentials to Change are listed, and this Mac's own edit becomes a branch, which waited for the Rotate.
    private var settledState: [String] {
        ["position 4", "applied true", "credential SYNTHETIC-APPLIED = synthetic-value, ask", "credential SYNTHETIC-EDIT = synthetic-local, ask",
         "credential SYNTHETIC-TAKEN = synthetic-value, ask", "hold \(Mac.id("unlisted")) withdrawn false",
         "conflict \(Mac.id("edit")) edit ready true", "collision \(Mac.id("colliding"))", "exposed SYNTHETIC-APPLIED",
         "exposed SYNTHETIC-EDIT", "exposed SYNTHETIC-TAKEN", "exposed SYNTHETIC-TAKEN", "exposed SYNTHETIC-UNLISTED", "built branch"]
    }

    private func assertSettled(_ b: Mac, _ message: String) async throws {
        let state = try await b.state, rotates = try await rotates(on: b)
        XCTAssertEqual(state, settledState, message)
        XCTAssertEqual(rotates.count, 1, message)
        guard case .rotate(_, 2, let departed, .keep)? = rotates.first?.body else { return XCTFail("another Rotate: \(message)") }
        XCTAssertEqual(Set(departed.map(\.itemID)), [Mac.id("applied"), Mac.id("colliding"), Mac.id("edit")], message)
        XCTAssertNil(try b.stored, message)
        XCTAssertEqual(statementCount, 5, message)
    }

    /// The App stops after each commit in turn, before and after the Rotate reached the server. The next run ends where an
    /// undisturbed one does, with one Rotate.
    func testAStopAfterAnyCommitEndsWithOneRotate() async throws { try await stopAfterCommits(from: 0) }
    func testAStopAfterAnyOtherCommitEndsWithOneRotate() async throws { try await stopAfterCommits(from: 1) }

    /// Every other commit, from the `first`: one test may not take too long.
    private func stopAfterCommits(from first: Int) async throws {
        let undisturbed = try await eventful(), counting = SyncCommitObserver()
        try undisturbed.observe(counting)
        try await undisturbed.coordinator.refresh()
        try undisturbed.stopObserving(counting)
        try await assertSettled(undisturbed, "undisturbed")
        XCTAssertGreaterThan(counting.count, 15)
        for allowed in stride(from: first, to: counting.count, by: 2) {
            try await startOver()
            let b = try await eventful(), stop = SyncCommitObserver(allowing: allowed)
            try b.observe(stop)
            try? await b.coordinator.refresh()
            XCTAssertEqual(stop.count, allowed)
            try b.stopObserving(stop)
            try await b.relaunch()
            try await b.coordinator.refresh()
            try await assertSettled(b, "stopped after \(allowed) commits")
        }
    }

    /// The answer to the Rotate is lost, whether or not it arrived. The next fetch finds it or sends the same bytes.
    func testALostAnswerEndsWithOneRotate() async throws {
        for (reached, relaunches) in [(false, false), (true, false), (false, true), (true, true)] {
            try await startOver()
            let b = try await eventful()
            b.transport.failNext(.send, with: .timedOut, after: reached ? 1 : 0)
            await assertThrows(SyncTransportError.timedOut) { try await b.coordinator.refresh() }
            let stored = try XCTUnwrap(b.stored)
            if relaunches { try await b.relaunch() }
            try await b.coordinator.refresh()
            try await assertSettled(b, "reached \(reached), relaunched \(relaunches)")
            let tip = try await b.pass.chain.tip
            XCTAssertEqual(tip.bytes, stored)
        }
    }

    /// Rows that no longer open list nothing and stop nothing. Which version they hold cannot be told, so the Rotate waits
    /// ten minutes for the one that the final head names.
    func testDamagedRowsAreLeftOutOfTheRotate() async throws {
        for damaged in ["item", "hold", "head"] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
            insert(try await a.item(Mac.id("taken"), [(a, 1)], "SYNTHETIC-TAKEN"))
            try await b.coordinator.refresh()
            let versions = try ["applied", "damaged", "held"].enumerated().map { index, name in
                try c.version(Mac.id(name), [(c, UInt64(index + 1))],
                              content: Mac.content(name == "held" ? "SYNTHETIC-TAKEN" : "SYNTHETIC-\(name)", "synthetic-c"))
            }
            let final = try await c.signedHead(listing: versions.map(\.listing))
            for version in versions { insert(try await c.sealed(version)) }
            insert(try await c.sealed(final))
            try await b.coordinator.refresh()
            XCTAssertEqual(try b.vault.syncCollisions().count, 1)
            switch damaged {
            case "item": _ = try b.damage(versions[1].itemID)
            case "hold": try b.write(#"UPDATE "sync_held" SET "sealed" = x'00'"#)
            default: try b.damageHead(final.memberAdmission)
            }
            let leave = try await c.leave(naming: final)
            for seconds in [0, 599] {
                b.clock.advance(by: TimeInterval(seconds))
                try await b.coordinator.refresh()
                try await assertRotates(0, on: b, "\(damaged) after \(seconds)")
            }
            b.clock.advance(by: 1)
            try await b.coordinator.refresh()
            // Without the head nothing says that the collision counted.
            let listed = damaged == "item" ? [versions[0], versions[2]] : Array(versions[..<2])
            try await assertRotate([leave], listing: listed, on: b, damaged)
        }
    }
}
