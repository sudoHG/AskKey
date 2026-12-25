import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What Credentials to Change says of a Mac that departs, joins again and departs again (credential-sync spec → Removal,
/// leaving, erase and reset), on every Mac and also in no library. Synthetic values only.
final class SyncComingBackTests: SyncServicesTestCase {
    private enum First: CaseIterable {
        case left, leftAndReplaced, leftAndLost, removedAsReplaced, removedAsLost

        /// What A knows after the departure.
        var answer: SyncStatement.Exposure? {
            switch self {
            case .left: nil
            case .leftAndReplaced, .removedAsReplaced: .replacedOrReset
            case .leftAndLost, .removedAsLost: .lostOrOutOfControl
            }
        }
        /// What the chain says of it, so that every Mac does.
        var signed: SyncStatement.Exposure? { self == .removedAsReplaced || self == .removedAsLost ? answer : nil }
    }

    private struct Shown: Equatable {
        /// Which admission of B's, from 1.
        let stay: Int
        let answer: SyncStatement.Exposure?
        var asks = false
    }

    private var admissions: [SyncDigest] = []

    /// The departures of B that this Mac lists, each with everything that B could read then.
    private func assertShown(_ expected: [Shown], on mac: Mac, _ message: String, line: UInt = #line) throws {
        let listed = try mac.vault.syncCredentialsToChange().filter { admissions.contains($0.admission) }
        let shown = try listed.map { Shown(stay: try XCTUnwrap(admissions.firstIndex(of: $0.admission)) + 1, answer: $0.answer, asks: $0.asks) }
        XCTAssertEqual(shown.sorted { $0.stay < $1.stay }, expected, "\(mac.name) \(message)", line: line)
        for departure in listed {
            XCTAssertEqual(Set(departure.entries.map(\.name)), ["SYNTHETIC-A", "SYNTHETIC-B", "SYNTHETIC-C"], "\(mac.name) \(message)", line: line)
        }
    }

    private func leave(_ mac: Mac) async throws {
        let grant = try await mac.grant(.leave(.leaveSync))
        try await mac.coordinator.leaveSync(approvedBy: grant, withoutUnsent: true)
        XCTAssertEqual(try mac.vault.syncBinding()?.state, .left)
    }

    private func comeBack(_ b: Mac, addedBy a: Mac) async throws {
        await b.coordinator.stop()
        b.stay += 1
        try await a.add(b)
        try await b.join(addedBy: a)
        admissions.append(try b.admission)
    }

    /// A stays, B goes and comes, and C leaves while B is back: what the chain said last goes on counting on C.
    func testAMacThatComesBackAndDepartsAgain() async throws {
        for first in First.allCases {
            try await startOver()
            let macs = try await synced(["A", "B", "C"]), (a, b, c) = (macs[0], macs[1], macs[2]), name = "\(first)"
            admissions = [try b.admission]

            if let signed = first.signed {
                try await a.coordinator.remove(SyncRemovalOrder(target: admissions[0], exposure: signed))
                try? await b.coordinator.refresh()
            } else {
                try await leave(b)
            }
            for _ in 0..<2 { for mac in [a, c] { try await mac.sync() } }
            for mac in [a, c] {
                try assertShown([.init(stay: 1, answer: first.signed, asks: first.signed == nil)], on: mac, "\(name) departed")
            }
            if let answer = first.answer, first.signed == nil { try a.vault.answerSyncDeparture(admission: admissions[0], exposure: answer) }
            try assertShown([], on: b, "\(name) departed")

            // Whoever knows that it was lost goes on seeing that.
            func whileBack(_ answer: SyncStatement.Exposure?) -> [Shown] {
                answer == .lostOrOutOfControl ? [.init(stay: 1, answer: answer)] : []
            }
            try await comeBack(b, addedBy: a)
            for _ in 0..<2 { for mac in macs { try await mac.sync() } }
            try assertShown(whileBack(first.answer), on: a, "\(name) is back")
            for mac in [b, c] { try assertShown(whileBack(first.signed), on: mac, "\(name) is back") }

            try await leave(c)
            try assertShown(whileBack(first.signed), on: c, "\(name) after its own Leave")
            // Another library, which C gives up, and after which it is in none.
            _ = try c.vault.beginSyncBinding(libraryID: .random(), userRecordName: Mac.account)
            try assertShown(whileBack(first.signed), on: c, "\(name) joining another one")
            try c.vault.endSyncOnThisMac()
            XCTAssertNil(try c.vault.syncBinding())
            try assertShown(whileBack(first.signed), on: c, "\(name) in no library")

            // Only the newest departure asks.
            try await a.sync()
            try await leave(b)
            for _ in 0..<2 { try await a.sync() }
            try assertShown([.init(stay: 1, answer: first.answer), .init(stay: 2, answer: nil, asks: true)], on: a, "\(name) departed again")
            try assertShown(whileBack(first.signed), on: b, "\(name) departed again")
            try a.vault.answerSyncDeparture(admission: admissions[1], exposure: .lostOrOutOfControl)
            try assertShown([.init(stay: 1, answer: first.answer ?? .lostOrOutOfControl), .init(stay: 2, answer: .lostOrOutOfControl)], on: a,
                            "\(name) was lost then")

            // Back once more, the list of a lost Mac stays until its entries are marked.
            try await comeBack(b, addedBy: a)
            for _ in 0..<2 { try await a.sync() }
            let isFirstListed = first.answer != .replacedOrReset
            try assertShown((isFirstListed ? [.init(stay: 1, answer: .lostOrOutOfControl)] : []) + [.init(stay: 2, answer: .lostOrOutOfControl)], on: a,
                            "\(name) is back again")
            for departure in try a.vault.syncCredentialsToChange() where departure.admission == admissions[1] {
                try a.vault.markSyncExposuresRevoked(admission: departure.admission, departure.entries)
            }
            try assertShown(isFirstListed ? [.init(stay: 1, answer: .lostOrOutOfControl)] : [], on: a, "\(name) marked")
        }
    }
}
