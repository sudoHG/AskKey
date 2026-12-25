import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What Credentials to Change and the cards of a fork say (#511).
extension SyncPresentationTests {
    private func exposures(_ values: SyncSettingsValues) -> SyncExposurePresentation { SyncExposurePresentation(values) }

    private func exposures(_ exposures: SyncDepartureExposure..., in state: SyncServicesState = .noLibrary) -> SyncExposurePresentation {
        self.exposures(States.values(state) { $0.decisions.exposures = exposures })
    }

    private func shown(_ departure: SyncExposurePresentation.Departure?) -> [String] {
        guard let departure else { return [] }
        return [departure.line] + departure.rows.map { [$0.title, $0.detail].compactMap { $0 }.joined(separator: " | ") }
    }

    // MARK: Credentials to Change

    func testALostMacHasARowForEachCredential() {
        let presentation = exposures(States.exposure(1, States.toChange))
        XCTAssertEqual(presentation.departures.count, 1)
        // What still has to be changed, or that nothing has to.
        XCTAssertEqual(shown(presentation.departures.first), [
            "“MacBook Air” could read these. Change them at their services.",
            "Deploy Key | Replacement saved", "NAS | Value", "Production Database | Password · Server Address",
        ])
        XCTAssertEqual(presentation.departures.first?.rows.last?.entries, Array(States.toChange[0...2]), "also what is saved already")
        XCTAssertEqual(presentation.departures.first?.rows.map(\.names), [[], [], []])
        XCTAssertEqual(presentation.departures.first?.rows.map(\.admission), Array(repeating: States.digest(1), count: 3))
    }

    func testAReplacedMacHasOneRowThatOpensToTheNames() throws {
        let departure = try XCTUnwrap(exposures(States.exposure(1, .replacedOrReset, States.toChange)).departures.first)
        XCTAssertEqual(shown(departure), ["“MacBook Air” could read these. Change them at their services.",
                                          "3 credentials “MacBook Air” could read"])
        XCTAssertEqual(departure.rows[0].names, ["Deploy Key", "NAS", "Production Database"])
        XCTAssertEqual(departure.rows[0].entries, States.toChange)
        let one = exposures(States.exposure(1, mac: nil, .replacedOrReset, [States.entry(1, "NAS"), States.entry(1, "NAS", "API_KEY")]))
        XCTAssertEqual(shown(one.departures.first), ["“Mac” could read these. Change them at their services.", "1 credential “Mac” could read"])
    }

    /// While the sync group asks whether a Mac that left is lost, only that question names it (#513).
    func testAMacThatLeftIsListedAsLostUnlessTheGroupAsks() {
        let left = States.exposure(1, nil, States.toChange), lost = States.exposure(1, States.toChange)
        func shown(_ exposure: SyncDepartureExposure, _ state: SyncServicesState, asksAbout departed: Int?) -> SyncExposurePresentation {
            exposures(States.values(state) {
                ($0.admissions, $0.decisions.exposures) = (States.admissions([States.studio, States.air, States.air, States.mini]), [exposure])
                $0.library = departed.map { index in
                    SyncLibraryValues(departures: [0, 1, 2, 3].map { .init(admission: States.digest($0), mac: nil, asks: $0 == index) })
                }
            })
        }
        let listed = shown(lost, .noLibrary, asksAbout: nil), running = SyncServicesState.running(States.status())
        XCTAssertFalse(listed.isEmpty)
        for state in [SyncServicesState.noLibrary, .ended(.left), .waiting(.noAccount), .running(nil), .unreadable] {
            XCTAssertEqual(shown(left, state, asksAbout: 1), listed, "nobody asks: \(state)")
        }
        XCTAssertTrue(shown(left, running, asksAbout: 1).isEmpty)
        // It has left twice, and the group asks about the last time.
        XCTAssertTrue(shown(left, running, asksAbout: 2).isEmpty)
        XCTAssertEqual(shown(left, running, asksAbout: 3), listed, "another Mac")
        XCTAssertEqual(shown(left, running, asksAbout: nil), listed)
        XCTAssertEqual(shown(lost, running, asksAbout: 1), listed, "it has its answer")
    }

    func testWithoutEntriesThereIsNoGroup() {
        XCTAssertTrue(exposures().isEmpty)
        XCTAssertTrue(exposures(States.exposure(1, [])).isEmpty)
        let unreadable = exposures(States.values(.noLibrary) { $0.decisions.hasUnreadableExposure = true })
        XCTAssertFalse(unreadable.isEmpty, "something may be missing")
        XCTAssertTrue(unreadable.isIncomplete)
        XCTAssertEqual(unreadable.departures, [])
    }

    func testCredentialsOfTheSameNameStandInOneOrder() {
        let same = [States.entry(3, "NAS"), States.entry(1, "NAS"), States.entry(2, "nas 10"), States.entry(4, "NAS 9")]
        let expected = exposures(States.exposure(1, same)).departures.first?.rows.map { $0.entries[0].itemID }
        XCTAssertEqual(expected, [1, 3, 4, 2].map(States.item))
        XCTAssertEqual(exposures(States.exposure(1, same.reversed())).departures.first?.rows.map { $0.entries[0].itemID }, expected)
    }

    // MARK: The fork

    func testACardSaysWhoSignedItAndWhoChangedTheRecoveryKey() {
        func list(_ branch: SyncForkBranch) -> SyncListChoice { SyncListChoice(branch, ownAdmission: States.digest(1)) }
        XCTAssertEqual(States.fork.branches.map { list($0).provenance }, [
            ["Signed by “Mac Studio”"], ["Signed by “MacBook Air”", "Recovery key changed by “MacBook Air”"],
        ])
        // Each Mac once, also one that is a member of neither list any more.
        XCTAssertEqual(list(States.branch(1, [0], signers: [3, 1], changes: [1, 3, 1])).provenance, [
            "Signed by “iMac”", "Signed by “MacBook Air”", "Recovery key changed by “MacBook Air”", "Recovery key changed by “iMac”",
        ])
        // In the order of the group, and a chain has them in another one.
        XCTAssertEqual(list(States.branch(1, [2, 0, 1], signers: [0])).members, [
            .init(name: States.studio), .init(name: States.air, isThisMac: true), .init(name: States.mini),
        ])
    }
}
