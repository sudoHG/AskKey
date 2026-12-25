import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The same fork as the person meets it (#511): the group offers the choice, and the sheet makes it for the join, which goes
/// on at once.
extension SyncMergeFlowTests {
    private enum Choice: CaseIterable { case merges, leaves, isRemoved }

    /// The sheet as the window has it: whenever the services or the join say something else, it reads again
    /// (`SyncWorkspaceUpdates`).
    @MainActor
    private final class Sheet {
        private(set) var model: SyncChooserModel!
        private(set) var reads = 0
        private let services: SyncServices, join: SyncEnrollmentJoin
        private var before: (SyncServicesState, SyncJoinState?)

        init(_ services: SyncServices, _ join: SyncEnrollmentJoin) {
            (self.services, self.join, before) = (services, join, (services.state, join.state))
            var calls = SyncChooserModel.Calls.asking({ services }, join: { join }, keepSession: { true })
            let read = calls.read
            calls.read = { [weak self] in
                self?.reads += 1
                return try await read()
            }
            model = SyncChooserModel(calls: calls) { _ in .authenticated(.accepted) }
            model.open()
            follow()
        }

        private func follow() {
            let now = withObservationTracking { (services.state, join.state) } onChange: { [weak self] in
                Task { @MainActor in self?.follow() }
            }
            if now != before { model.refresh() }
            before = now
        }

        var lists: [SyncListChoice]? { if case .known(let lists)? = model.sheet?.lists { lists } else { nil } }
    }

    private func openSheet() -> Sheet { Sheet(b.sync, join) }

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

            let sheet = openSheet()
            try await until("the lists: \(choice)") { sheet.lists != nil }
            let lists = try XCTUnwrap(sheet.lists)
            XCTAssertEqual(Set(lists.map(\.id)), [fork.ofA.digest, fork.ofC.digest])
            // This Mac joined last.
            XCTAssertEqual(lists.map { $0.members.map(\.isThisMac) },
                           lists.map { choice == .isRemoved && $0.id == fork.ofC.digest ? [false, false] : [false, false, true] }, "\(choice)")
            sheet.model.choose(try XCTUnwrap(lists.first { $0.id == fork.ofC.digest }))
            try await until("the end of the sheet: \(choice)") { sheet.model.sheet == nil && !sheet.model.isChoosing }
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

    /// C has added D and then removed A. The join begins each scan with nothing, and wherever that one stands, the sheet that
    /// opens then has all of both sides.
    func testTheSheetHasBothListsWhileTheLibraryIsReadAgain() async throws {
        let fork = try await forked { c, _ in
            let add = try await c.add(try self.mac("D"))
            _ = try await c.remove(self.a.mac.admission)
            return add
        }
        try await pass(5 * 60)
        guard case .forkOpen(let forks)? = join.state?.obstacle else { return XCTFail("\(String(describing: join.state))") }
        let own = enrolled.joinerName
        var parts = 0
        b.mac.transport.pageSize = 1
        for pages in 1..<server.records(in: Mac.libraryID).count {
            let hold = b.mac.transport.holdNext(.scanZone, after: pages)
            // The longest wait between two scans.
            advance(by: 10 * 60)
            await hold.reached()
            let coordinator = try XCTUnwrap(b.sync.running?.coordinator)
            if try await coordinator.openForks != forks { parts += 1 }

            let sheet = openSheet()
            try await until("the lists after \(pages) pages") { sheet.lists != nil }
            let names = Dictionary(uniqueKeysWithValues: (sheet.lists ?? []).map { ($0.id, $0.members.map(\.name)) })
            XCTAssertEqual(names, [fork.ofA.digest: ["A", "C", own], fork.ofC.digest: ["C", own, "D"]], "after \(pages) pages")
            await hold.release()
            try await rest()
            XCTAssertEqual(join.state?.obstacle, .forkOpen(forks))
            XCTAssertEqual(sheet.lists?.count, 2)
            sheet.model.close()
        }
        XCTAssertGreaterThan(parts, 0, "the coordinator had only a part of them")
    }

    /// Another account is signed in, and then the library's again. The join looks only later, so its obstacle stands. The
    /// services say something else with each step that they are asked for meanwhile, and the sheet must not ask because of that.
    func testTheSheetNeedsNoCoordinatorAndReadsOnce() async throws {
        let fork = try await forked { c, _ in try await c.rotate() }
        try await pass(5 * 60)
        for account in ["synthetic-other", Mac.account] {
            b.mac.backend.accountState = .available(userRecordName: account)
            await b.devices.accountMayHaveChanged()
            try await until("nothing runs: \(account)") { self.b.sync.running == nil && self.b.state == .unfinished }
            guard case .forkOpen? = join.state?.obstacle else { return XCTFail("\(account): \(String(describing: join.state))") }
            if account == Mac.account {
                // A step of another flow has made one, which has read nothing.
                let isNew = try await b.sync.withCoordinator { await $0.pass == nil }
                XCTAssertTrue(isNew)
            }
            let sheet = openSheet()
            try await until("the lists: \(account)") { sheet.lists != nil }
            XCTAssertEqual(Set(sheet.lists?.map(\.id) ?? []), [fork.ofA.digest, fork.ofC.digest], account)
            XCTAssertEqual(sheet.lists?.map { $0.members.map(\.isThisMac) }, .init(repeating: [false, false, true], count: 2), account)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(sheet.reads, 1, account)
            sheet.model.close()
        }

        // The device services close, and the join says nothing any more.
        let sheet = openSheet()
        try await until("the lists") { sheet.lists != nil }
        b.devices.stop()
        try await until("nobody knows them") {
            self.join.state == nil && self.b.state == .unfinished && sheet.model.sheet?.lists == .waiting
        }
        try await Task.sleep(for: .milliseconds(100))
        let reads = sheet.reads
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(sheet.reads, reads)
    }
}
