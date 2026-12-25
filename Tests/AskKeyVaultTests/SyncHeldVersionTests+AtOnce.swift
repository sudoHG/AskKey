import AskKeyDevices
import XCTest
@testable import AskKeyVault

/// Several checked changes whose choices depend on each other, or on a conflict of the credential (#505). Synthetic values only.
extension SyncHeldVersionTests {
    /// A conflict and a waiting Hide leave only Discard. When the conflict goes, Keep is possible, and nobody has seen that.
    func testAChoiceThatCameSinceIsNotMade() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), item = Macs.id("widened"), vault = library.vault
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-WIDENED", value: "synthetic-a"))
        let removed = try macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(
            "SYNTHETIC-WIDENED", value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, first, removed), [.applied, .applied])
        let id = try credentialID(library, item)
        try await macs.remove("B", by: "A")
        try withdraw(library, macs)
        try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let concurrent = try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-WIDENED", value: "synthetic-c"))
        let other = try macs.item("B", Macs.id("other"), ["B": 2], content: Macs.credential("SYNTHETIC-OTHER"))
        XCTAssertEqual(try receive(library, macs, concurrent, other), [.conflict, .held])
        let shown = try vault.syncHolds().elements
        XCTAssertEqual(shown.first { $0.itemID == item }?.choices, [.discard])

        try decide(library, shown, .keep)
        let left = try onlyHold(library)
        XCTAssertEqual(left, shown.first { $0.itemID == item }, "what offers no Keep stays as it was")

        try await macs.remove("C", by: "A")
        try withdraw(library, macs)
        let now = try XCTUnwrap(vault.syncHolds().first { $0.digest == left.digest })
        XCTAssertEqual(now.choices, [.keep, .discard])
        let before = try storedRows(library)
        for choice in [SyncHoldChoice.keep, .discard] {
            XCTAssertThrowsError(try decide(library, left, choice)) { XCTAssertEqual($0 as? SyncResolutionError, .changed) }
        }
        XCTAssertEqual(try storedRows(library), before)
    }

    /// The first Keep waits for the conflict too, and the next one replaces it instead of making a branch.
    func testAConflictDoesNotStopTheLaterKeeps() async throws {
        for isWithdrawn in [false, true] {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), item = Macs.id("conflicted")
            func version(_ counter: UInt64) throws -> SyncInboundItem {
                try macs.item("B", item, ["A": 1, "B": counter],
                              content: Macs.credential("SYNTHETIC-CONFLICTED", value: "synthetic-\(counter)"))
            }
            let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-CONFLICTED", value: "synthetic-a"))
            let concurrent = try macs.item("C", item, ["C": 1], content: Macs.credential("SYNTHETIC-CONFLICTED", value: "synthetic-c"))
            let older = try version(1), newer = try version(2)
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            if isWithdrawn { XCTAssertEqual(try receive(library, macs, newer), [.applied]) }
            XCTAssertEqual(try receive(library, macs, concurrent), [.conflict])
            try await macs.remove("B", by: "A")
            try withdraw(library, macs)
            XCTAssertEqual(try receive(library, macs, older), [.held])
            if !isWithdrawn { XCTAssertEqual(try receive(library, macs, newer), [.held]) }
            let shown = try library.vault.syncHolds().elements
            XCTAssertEqual(shown.map(\.digest), (isWithdrawn ? [newer, older] : [older, newer]).map(\.version.digest))
            XCTAssertEqual(shown.map(\.choices), [[.keep, .discard], [.keep, .discard]])

            try decide(library, shown, .keep)
            XCTAssertEqual(try library.vault.syncHolds(), [], "withdrawn: \(isWithdrawn)")
            XCTAssertEqual(try value(library, try credentialID(library, item)), "synthetic-2")
            let built = try build(library, macs)
            XCTAssertEqual(built.map(\.kind), [.branch], "one branch for this Mac's side")
            XCTAssertEqual(try object(built.first?.content).components.first?.value, .text("synthetic-2"))
        }
    }

    /// The one that is not checked puts the newest version last. Without it the digests alone would put that first.
    func testWhatIsNotCheckedKeepsItsPlaceInTheOrder() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("partial")
        try await macs.remove("B", by: "A")
        func version(_ counters: [String: UInt64], _ value: String) throws -> SyncInboundItem {
            try macs.item("B", item, counters, content: Macs.credential("SYNTHETIC-PARTIAL", value: value))
        }
        let found = try (0..<400).lazy.map { attempt in
            (older: try version(["B": 2], "synthetic-older-\(attempt)"), newest: try version(["B": 3], "synthetic-newest-\(attempt)"),
             concurrent: try version(["A": 1, "B": 1], "synthetic-concurrent-\(attempt)"))
        }.first { $0.newest.version.digest < $0.concurrent.version.digest && $0.concurrent.version.digest < $0.older.version.digest }
        let (older, newest, concurrent) = try XCTUnwrap(found)
        XCTAssertEqual(try receive(library, macs, older, newest, concurrent), [.held, .held, .held])
        let shown = try library.vault.syncHolds().elements
        XCTAssertEqual(shown.map(\.digest), [concurrent, older, newest].map(\.version.digest))

        try decide(library, shown.filter { $0.digest != older.version.digest }, .keep)
        XCTAssertEqual(try onlyHold(library).digest, older.version.digest)
        XCTAssertEqual(try value(library, try credentialID(library, item)),
                       try object(newest.version.content).components.first.flatMap { if case .text(let text) = $0.value { text } else { nil } })
    }

    func testDiscardOfSeveralOnOneCredentialPublishesOnceOverAllOfThem() async throws {
        let (library, macs) = try await makeMember(), item = Macs.id("discarded")
        let first = try macs.item("A", item, ["A": 1], content: Macs.credential("SYNTHETIC-DISCARDED", value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, first), [.applied])
        try await macs.remove("B", by: "A")
        let held = try [["A": 1, "B": 1], ["B": 2], ["A": 1, "B": 3]].map {
            try macs.item("B", item, $0, content: Macs.credential("SYNTHETIC-DISCARDED", value: "synthetic-b"))
        }
        XCTAssertEqual(try receive(library, macs, held[0], held[1], held[2]), [.held, .held, .held])
        try decide(library, try library.vault.syncHolds().elements, .discard)
        XCTAssertEqual(try library.vault.syncHolds(), [])
        XCTAssertEqual(try value(library, try credentialID(library, item)), "synthetic-a")
        let built = try build(library, macs)
        XCTAssertEqual(built.map(\.itemID), [item])
        XCTAssertEqual(try object(built.first?.content).components.first?.value, .text("synthetic-a"))
        try assertFresh(try XCTUnwrap(built.first), over: held.map(\.version.vector), macs)
    }
}
