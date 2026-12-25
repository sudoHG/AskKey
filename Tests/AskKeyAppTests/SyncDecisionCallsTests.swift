import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The sync decisions with the Vault that they are made in (#511): what it lists, shows and does is what the sheets ask for. The
/// system authentication is given for the reasons only that the App's own process accepts.
@MainActor
final class SyncDecisionCallsTests: SyncCoordinatorTestCase {
    private typealias Mac = SyncTestMac

    func testEachDecisionReachesTheVault() async throws {
        let language = AppLanguage.current
        AppLanguage.current = "en"
        defer { AppLanguage.current = language }
        let macs = try await library("A", "B", "C"), (a, b, c) = (macs[0], macs[1], macs[2])
        for (index, name) in ["EDIT", "HELD", "GONE"].enumerated() {
            insert(try await a.item(Mac.id(name), [(a, UInt64(index + 1))], "SYNTHETIC-\(name)"))
        }
        for mac in macs { try await mac.coordinator.refresh() }
        try b.create("SYNTHETIC-TAKEN", "synthetic-own")
        try b.change("SYNTHETIC-EDIT", to: "synthetic-own")
        insert(try await a.item(Mac.id("EDIT"), [(a, 5)], "SYNTHETIC-EDIT", "synthetic-other"))
        insert(try await a.item(Mac.id("TAKEN"), [(a, 6)], "SYNTHETIC-TAKEN", "synthetic-other"))
        insert(try await a.sealed(try a.version(Mac.id("GONE"), [(a, 7)],
                                                content: Mac.content("SYNTHETIC-GONE", deletedAt: a.clock.now()))))
        try await a.remove(c.admission)
        insert(try await c.item(Mac.id("HELD"), [(a, 2), (c, 1)], "SYNTHETIC-HELD", "synthetic-removed"))
        try await b.sync()

        let model = SyncConflictViewModel(calls: .vault(b.vault), hasSession: { true }, authenticate: { _ in .authenticated(.accepted) })
        func rows(_ titles: [String]) async throws -> [SyncDecisionRow] {
            model.refresh()
            try await until("\(titles)") { model.decisions.rows().map(\.title) == titles }
            XCTAssertEqual(model.decisions.rows().map(\.isEnabled), titles.map { _ in true })
            return model.decisions.rows()
        }
        func show(_ row: SyncDecisionRow) async throws {
            model.open(row)
            try await until("the sides") { model.sheet?.work == nil }
            XCTAssertNil(model.sheet?.feedback)
        }

        var open = try await rows(["Changes from removed Mac “C”", "Two credentials are named “SYNTHETIC-TAKEN”", "SYNTHETIC-EDIT"])
        XCTAssertTrue(model.decisions.isInLibrary)
        XCTAssertEqual(model.decisions.recycled.values.map(\.macName), ["A"])
        XCTAssertEqual(open[2].detail, "Changed here and on “A”")

        try await show(open[0])
        XCTAssertEqual(model.sheet?.heldItems.map(\.title), ["SYNTHETIC-HELD"])
        XCTAssertEqual(model.sheet?.heldItems.map(\.fields), [["Value"]])
        let hold = try XCTUnwrap(model.sheet?.holds.first)
        XCTAssertNil(model.sheet?.sides[hold.token]?.other?.value, "nothing is shown before the reveal")
        model.toggleTable(hold.digest)
        model.reveal()
        try await until("the contents") { model.sheet?.revealed != nil }
        XCTAssertEqual(model.sheet?.revealed?.sides.thisMac?.value, "synthetic-value")
        XCTAssertEqual(model.sheet?.revealed?.sides.other?.value, "synthetic-removed")
        model.decide(.keep)
        try await until("the decision") { model.sheet == nil }

        open = try await rows(["Two credentials are named “SYNTHETIC-TAKEN”", "SYNTHETIC-EDIT"])
        try await show(open[0])
        XCTAssertEqual(model.name, "SYNTHETIC-TAKEN (from A)")
        model.name = "SYNTHETIC-EDIT"
        model.rename()
        try await until("the name that is taken") { model.sheet?.feedback != nil }
        model.name = "SYNTHETIC-RENAMED"
        model.rename()
        try await until("the new name") { model.sheet == nil }

        open = try await rows(["SYNTHETIC-EDIT"])
        try await show(open[0])
        model.reveal()
        try await until("the contents") { model.sheet?.revealed != nil }
        XCTAssertEqual(model.sheet?.revealed?.sides.other?.value, "synthetic-other")
        model.resolve(.keepBoth)
        try await until("the choice") { model.sheet == nil }
        _ = try await rows([])
        XCTAssertEqual(Set(try b.credentials), [
            "SYNTHETIC-EDIT = synthetic-own, ask", "SYNTHETIC-EDIT (from A) = synthetic-other, ask",
            "SYNTHETIC-GONE = synthetic-value, ask (deleted)", "SYNTHETIC-HELD = synthetic-removed, ask",
            "SYNTHETIC-RENAMED = synthetic-other, ask", "SYNTHETIC-TAKEN = synthetic-own, ask",
        ])
    }
}
