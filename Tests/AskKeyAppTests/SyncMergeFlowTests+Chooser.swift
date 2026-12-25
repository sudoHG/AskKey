import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The same fork as the person meets it (#511): the group offers the choice, and the sheet makes it for the join, which goes
/// on at once.
extension SyncMergeFlowTests {
    private enum Choice: CaseIterable { case merges, leaves, isRemoved }

    func testTheSheetChoosesForAJoin() async throws {
        let language = AppLanguage.current
        defer { AppLanguage.current = language }
        for choice in Choice.allCases {
            let fork = try await forked { c, add in choice == .isRemoved ? try await c.remove(add.digest) : try await c.rotate() }
            try await pass(5 * 60)
            if choice == .leaves {
                try await join.cancel()
                try await rest()
            }
            let page = try SyncTestPage(b), text = choice == .leaves ? "Cancelling…" : "Getting the library…"
            page.model.pageOpened(in: page.window)
            defer { page.model.pageClosed() }
            try await until("the group offers it: \(choice)") {
                page.rows.last == .begun(.init(text: text, isWarning: false), stop: SyncSettingsPresentation.line(of: .fork),
                                         .chooseList(canCancel: choice != .leaves))
            }

            let services = b.sync, join = join
            let model = SyncChooserModel(calls: .asking({ services }, join: { join }, keepSession: { true })) { _ in .authenticated(.accepted) }
            model.open()
            try await until("the lists: \(choice)") { if case .known? = model.sheet?.lists { true } else { false } }
            guard case .known(let lists)? = model.sheet?.lists else { return XCTFail("\(choice)") }
            XCTAssertEqual(Set(lists.map(\.id)), [fork.ofA.digest, fork.ofC.digest])
            // This Mac joined last.
            XCTAssertEqual(lists.map { $0.members.map(\.isThisMac) },
                           lists.map { choice == .isRemoved && $0.id == fork.ofC.digest ? [false, false] : [false, false, true] }, "\(choice)")
            model.choose(fork.ofC.digest)
            try await until("the end of the sheet: \(choice)") { model.sheet == nil && !model.isChoosing }
            // Without another five minutes.
            switch choice {
            case .merges:
                try await rest()
                try assertItIsPlanned()
            case .leaves: try await assertItEnded(.left)
            case .isRemoved: try await assertItEnded(.removed)
            }
        }
    }
}
