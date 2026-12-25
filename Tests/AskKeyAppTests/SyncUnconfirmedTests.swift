import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// A change to an item of which CloudKit may have a version that it never confirmed (credential-sync spec → Sending →
/// Unconfirmed versions; Seam 3). Two or three coordinators over one server, with real Vaults, on a manual clock. What
/// makes room for what is in `SyncUnconfirmedTests+Room.swift`, and what confirms a version after all in
/// `SyncUnconfirmedTests+Answers.swift`. Synthetic values only.
final class SyncUnconfirmedTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac
    static let one = "SYNTHETIC-ONE"

    // MARK: Lost answers

    /// What A has just made and sends without hearing back.
    private enum Subject {
        case edit, loosened, create, resolution, copy, keep, branch

        /// While a conflict is open, the person can only hide it.
        var steps: [Next] { self == .branch ? [.nothing, .hide] : Next.allCases }
        /// The value that the credential has afterwards.
        var value: String {
            switch self {
            case .loosened: "synthetic-value"
            case .copy: "synthetic-other"
            default: "synthetic-mine"
            }
        }
    }

    /// What the person does before the next cycle, each to a credential of its own.
    private enum Next: String, CaseIterable {
        case nothing, hide, hideTakenBack, recycle, delete, edit

        var original: String { "SYNTHETIC-\(rawValue)" }
    }

    /// Leaves A with `subject` to send for each step.
    private func prepare(_ subject: Subject) async throws -> [Mac] {
        let macs = subject == .keep ? try await library("A", "B", "C") : try await library("A", "B")
        let a = macs[0], b = macs[1], names = subject.steps.map(\.original)
        guard subject != .create else {
            for name in names { try a.create(name, "synthetic-mine") }
            return macs
        }
        for name in names { try a.create(name, permission: subject == .loosened ? .hidden : .ask) }
        try await assertSame(macs)
        switch subject {
        case .create: break
        case .edit: for name in names { try a.change(name, to: "synthetic-mine") }
        case .loosened: for name in names { try a.set(name, .ask) }
        case .keep:
            for name in names { try macs[2].change(name, to: "synthetic-mine") }
            try await macs[2].sync()
            try await a.sync()
            try await b.remove(macs[2].admission)
            try await a.coordinator.refresh()
            for hold in try a.vault.syncHolds() {
                try a.vault.decideSyncHolds([hold], choice: .keep, renameSuffix: { _, number in "(\(number))" }, using: .accepted)
            }
            return [a, b]
        case .resolution, .copy, .branch:
            for name in names { try b.change(name, to: "synthetic-other") }
            try await b.sync()
            for name in names { try a.change(name, to: "synthetic-mine") }
            // The fetch builds the branches.
            try await a.coordinator.refresh()
            guard subject != .branch else { break }
            try await a.send()
            for name in names { try a.decide(subject == .copy ? .keepBoth : .keepThisMacs, on: name) }
        }
        return macs
    }

    /// Every way a send can end without an answer, with CloudKit having saved it and not, before each thing that the person
    /// may do next. Both Macs then show the same library, and it is what the person last saw.
    private func loseAnswers(of subject: Subject) async throws {
        // Nil: it is built, and never sent.
        let ends: [(SyncTransportError?, isSaved: Bool)] = [(nil, false)]
            + [.timedOut, .cancelled, .other].flatMap { [($0, false), ($0, true)] }
        for (error, isSaved) in ends {
            try await startOver()
            let macs = try await prepare(subject), a = macs[0]
            let what = "\(subject), \(error.map { "\($0)" } ?? "never sent"), saved: \(isSaved)", log = try await a.logged(isFresh: true)
            if let error {
                let transport = a.transport!
                log.onSend {
                    guard $0.saves.contains(where: { $0.name.recordType == .item }) else { return }
                    transport.failNext(.send, with: error, after: isSaved ? 200 : 0)
                }
            } else {
                await a.coordinator.wait.note(SyncTransportError.networkUnavailable, at: a.clock.now())
            }
            // CKSyncEngine's fetches leave out what this Mac saved, so only another send of it finds the answer.
            a.leavesOutOwnSaves = isSaved && error == .cancelled
            try await a.send()
            log.onSend(nil)
            XCTAssertEqual(log.items.isEmpty, error == nil, what)
            XCTAssertEqual(try a.vault.syncBuiltVersions().isEmpty, false, what)

            var expected: [String] = []
            for step in subject.steps {
                let name = step.original + (subject == .copy ? " (copy 1)" : ""), value = subject.value
                switch step {
                case .nothing: break
                case .hide: try a.set(name, .hidden)
                case .hideTakenBack:
                    try a.set(name, .hidden)
                    try a.set(name, .ask)
                case .recycle: try a.recycle(name)
                case .delete: try a.delete(name)
                case .edit: try a.change(name, to: "m")
                }
                switch step {
                case .nothing, .hideTakenBack: expected.append("\(name) = \(value), ask")
                case .hide: expected.append("\(name) = \(value), hidden")
                case .recycle, .delete: break
                case .edit: expected.append("\(name) = m, ask")
                }
                if subject == .copy { expected.append("\(step.original) = synthetic-mine, ask") }
            }
            a.clock.advance(by: 60)
            if subject == .branch {
                for _ in 0..<3 { for mac in macs { try await mac.sync() } }
                XCTAssertEqual(try a.vault.syncConflicts().count, 2, what)
                for step in subject.steps { try a.decide(.keepThisMacs, on: step.original) }
            }
            try await assertSame(macs, expected.sorted(), what)
            guard subject != .branch else {
                // Nothing of the conflict is left open, not even by the version that came back, so the Hide can be taken back.
                for mac in macs {
                    let open = try mac.vault.listTextCredentials().flatMap { try mac.vault.syncPermissionState(credentialID: $0.id)?.reasons ?? [] }
                    XCTAssertEqual(open, [], "\(mac.name) \(what)")
                }
                try a.set(Next.hide.original, .ask)
                try await assertSame(macs, subject.steps.map { "\($0.original) = \(subject.value), ask" }.sorted(), what)
                continue
            }
            let recycled = "\(Next.recycle.original)\(subject == .copy ? " (copy 1)" : "") = \(subject.value), ask (deleted)"
            for mac in macs { XCTAssertTrue(try mac.credentials.contains(recycled), "\(mac.name) \(what)") }
        }
    }

    func testALostAnswerToAnEdit() async throws { try await loseAnswers(of: .edit) }
    /// A Hide says what the applied version says here, and it takes back the unhide that CloudKit may have.
    func testALostAnswerToAnUnhide() async throws { try await loseAnswers(of: .loosened) }
    func testALostAnswerToANewCredential() async throws { try await loseAnswers(of: .create) }
    func testALostAnswerToAResolution() async throws { try await loseAnswers(of: .resolution) }
    func testALostAnswerToTheCopyOfKeepBoth() async throws { try await loseAnswers(of: .copy) }
    func testALostAnswerToAKeep() async throws { try await loseAnswers(of: .keep) }
    func testALostAnswerToABranch() async throws { try await loseAnswers(of: .branch) }
}
