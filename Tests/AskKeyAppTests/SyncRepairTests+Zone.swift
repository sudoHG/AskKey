import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What a read of the whole zone, which reports no deletion, leaves to repair (credential-sync spec → Expired change tokens).
extension SyncRepairTests {
    private func expire() { server.expireChangeTokens(in: Mac.libraryID) }

    /// The one that comes first asks for what was not named, and only for that, and repairs it. The other finds it.
    func testAnExpiredTokenShowsWhatIsMissing() async throws {
        for first in 0...1 {
            try await startOver()
            let subject = try await subject("A", "B"), mac = subject.macs[first], other = subject.macs[1 - first]
            damage(subject, .deleted)
            expire()
            for mac in [mac, other, mac, other] { try await mac.sync() }
            XCTAssertEqual(subject.logs[first].looks, [subject.name])
            XCTAssertEqual(subject.logs[1 - first].looks, [])
            XCTAssertEqual(subject.sends, first == 0 ? [1, 0] : [0, 1])
            try await assertWhole(subject)
            try await assertSame(subject.macs, Self.shown)
        }
    }

    /// A record that was not named may have come since: the look finds it, or the save does, which so leaves it.
    func testARecordThatOnlyArrivesLaterIsNotReplaced() async throws {
        for comesBeforeTheLook in [true, false] {
            try await startOver()
            let subject = try await subject("A", "B"), macs = subject.macs, a = macs[0], name = subject.name.text
            try macs[1].change(Self.one, to: "synthetic-third")
            try await macs[1].send()
            let newest = try record(subject.name)
            server.withhold(from: "A") { $0 == name }
            expire()
            try await a.coordinator.refresh()
            let hold = a.transport.holdNext(.missingRecords, at: .request), coordinator = a.coordinator!
            let turn = Task { try await coordinator.sendBatch() }
            await hold.reached()
            if comesBeforeTheLook { server.release(to: "A") }
            await hold.release()
            _ = try await turn.value
            server.release(to: "A")
            try await a.send()
            XCTAssertEqual(subject.sends[0], comesBeforeTheLook ? 0 : 1)
            XCTAssertEqual(try record(subject.name), newest)
            try await assertSame(macs, ["\(Self.one) = synthetic-third, ask"])
            XCTAssertEqual(try record(subject.name), newest)
            let status = try await a.status
            XCTAssertEqual(status.repairCount, 0)
        }
    }

    /// A read that ends early, and a relaunch before the look, say nothing. The next read of the whole zone does.
    func testAReadThatEndsEarlyOrARelaunchGivesTheLookUp() async throws {
        for relaunches in [false, true] {
            try await startOver()
            let subject = try await subject("A", "B"), a = subject.macs[0]
            damage(subject, .deleted)
            expire()
            var log = subject.logs[0]
            if relaunches {
                try await a.coordinator.refresh()
                log = try await a.logged()
            } else {
                a.transport.pageSize = 1
                a.transport.failNext(.fetch, with: .other, after: 2)
                await assertThrows(SyncTransportError.other) { try await a.coordinator.refresh() }
            }
            a.transport.pageSize = nil
            for _ in 0..<2 { try await a.sync() }
            XCTAssertEqual(log.looks, [], "relaunches: \(relaunches)")
            XCTAssertEqual(log.items, [], "relaunches: \(relaunches)")
            expire()
            try await a.sync()
            XCTAssertEqual(log.looks, [subject.name])
            XCTAssertEqual(log.items, [[subject.name]])
            try await assertWhole(subject)
            try await assertSame(subject.macs, Self.shown)
        }
    }

    /// A read of the whole zone may leave out what this Mac saved itself. It looks for that too, finds it, and saves only what
    /// is missing.
    func testWhatAReadLeavesOutIsLookedForAndNotRepaired() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0], log = subject.logs[0]
        damage(subject, .deleted)
        expire()
        // In the double, the pages after the first one leave it out.
        a.transport.pageSize = 1
        let statements = server.records(in: Mac.libraryID).filter { $0.name.hasPrefix("s_") }
        try await a.sync()
        XCTAssertGreaterThan(log.looks.count, 1)
        XCTAssertTrue(log.looks.contains(subject.name))
        XCTAssertEqual(log.batches.flatMap(\.saves).map(\.name).filter { $0.recordType != .head }, [subject.name])
        XCTAssertEqual(server.records(in: Mac.libraryID).filter { $0.name.hasPrefix("s_") }, statements)
        try await assertWhole(subject)
    }

    /// A look that fails is made again after the next fetch, and holds nothing else up.
    func testALookThatFailsIsMadeAgainAfterTheNextFetch() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0], log = subject.logs[0]
        damage(subject, .deleted)
        expire()
        try await a.coordinator.refresh()
        a.transport.failNext(.missingRecords, with: .other)
        try await a.send()
        XCTAssertEqual(log.looks, [subject.name])
        try await a.send()
        XCTAssertEqual(log.looks, [subject.name])
        XCTAssertEqual(subject.sends, [0, 0])
        try await a.sync()
        XCTAssertEqual(log.looks, [subject.name, subject.name])
        XCTAssertEqual(subject.sends, [1, 0])
        try await assertSame(subject.macs, Self.shown)
    }

    /// The gate closes while CloudKit looks: nothing is stored of the answer, and the next look says it again.
    func testALookUnderAPermitThatEndedSaysNothing() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0]
        damage(subject, .deleted)
        expire()
        try await a.coordinator.refresh()
        let hold = a.transport.holdNext(.missingRecords, ignoringCancel: true), coordinator = a.coordinator!
        let turn = Task { try await coordinator.sendBatch() }
        await hold.reached()
        a.reopenGate()
        await hold.release()
        _ = try? await turn.value
        XCTAssertEqual(try a.stagedItems, [])
        XCTAssertEqual(subject.sends, [0, 0])
        try await a.sync()
        XCTAssertEqual(subject.sends, [1, 0])
        try await assertWhole(subject)
    }

    /// CloudKit says nothing of one record that is asked for with others. That says nothing about it, and the others are
    /// repaired. The next read of the whole zone asks again.
    func testARecordWithoutAnAnswerHoldsNoOtherUp() async throws {
        let subject = try await subject("A", "B"), a = subject.macs[0], log = subject.logs[0]
        let other = SyncRecordName.item(try a.create("SYNTHETIC-TWO"))
        try await assertSame(subject.macs)
        log.clear()
        for name in [subject.name, other] { server.deleteRecord(named: name.text, in: Mac.libraryID) }
        expire()
        a.transport.unreadableRecords = [other.text: .networkUnavailable]
        for _ in 0..<2 { try await a.sync() }
        XCTAssertEqual(Set(log.looks), [subject.name, other])
        XCTAssertEqual(log.items, [[subject.name]])
        a.transport.unreadableRecords = [:]
        expire()
        try await a.sync()
        XCTAssertEqual(log.items, [[subject.name], [other]])
        try await assertSame(subject.macs)
    }

    /// One call asks for as many as it takes. What could not be asked for goes behind the others.
    func testOneLookAsksForNoMoreThanACallTakes() {
        var state = SyncSendState()
        let names = (0..<250).map { SyncRecordName.item(Mac.id("\($0)")) }
        state.unnamed = names
        XCTAssertEqual(state.nextUnnamed, Array(names.prefix(SyncOutboundBatch.maximumRecordCount)))
        XCTAssertTrue(state.looksForUnnamed)
        state.restUnnamed(Array(names.prefix(2)))
        XCTAssertFalse(state.looksForUnnamed)
        XCTAssertEqual(state.unnamed, Array(names.dropFirst(2)) + names.prefix(2))
    }
}
