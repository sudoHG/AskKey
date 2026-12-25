import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The choice at a fork with the App's own sync services (#511): the sheet asks them for the lists, and they follow the choice.
@MainActor
final class SyncChooserCallsTests: SyncServicesTestCase {
    /// A added a Mac while B removed C, where the person looks. C follows neither side.
    private func forked() async throws -> (c: SyncServicesMac, ofA: SyncDigest, ofB: SyncDigest) {
        let a = try mac("A"), b = try mac("B"), c = try mac("C"), d = try mac("D")
        try c.storeIdentity()
        try await a.found()
        for other in [b, c] {
            try await a.add(other)
            try await other.join(addedBy: a)
        }
        for mac in [a, b, c] { try await mac.coordinator.refresh() }
        server.ignoresChangeTags = true
        defer { server.ignoresChangeTags = false }
        let hold = a.transport.holdNext(.send, at: .request)
        let adding = Task { try await a.add(d) }
        await hold.reached()
        let ofB = try await b.remove(c.admission)
        await hold.release()
        let ofA = try await adding.value
        return (services(on: c), ofA.digest, ofB.digest)
    }

    func testTheSheetAsksTheServicesAndTheyFollowTheChoice() async throws {
        for keepsThisMac in [true, false] {
            try await closeServices()
            try await startOver()
            let (c, ofA, ofB) = try await forked()
            var services: SyncServices?
            let model = SyncChooserModel(calls: .asking({ services }, join: { nil }, keepSession: { true })) { _ in .authenticated(.accepted) }
            model.open()
            try await Task.sleep(for: .milliseconds(20))
            XCTAssertEqual(model.sheet?.lists, .waiting, "the services are not there yet")
            await c.launch()
            services = c.sync
            try await until("the services know the fork") { c.status?.freeze == .fork }
            model.refresh()
            try await until("the lists") { model.sheet?.lists != .waiting }
            guard case .known(let lists) = model.sheet?.lists else { return XCTFail("\(String(describing: model.sheet))") }
            XCTAssertEqual(Set(lists.map(\.id)), [ofA, ofB])
            let list = try XCTUnwrap(lists.first { $0.id == (keepsThisMac ? ofA : ofB) })
            XCTAssertEqual(list.members, keepsThisMac ? [.init(name: "A"), .init(name: "B"), .init(name: "C", isThisMac: true), .init(name: "D")]
                                                      : [.init(name: "A"), .init(name: "B")])
            XCTAssertEqual(list.signers, [keepsThisMac ? "A" : "B"])
            model.choose(list.id)
            try await until("the end of the sheet") { model.sheet == nil }
            XCTAssertFalse(model.isChoosing)
            if keepsThisMac {
                try await until("sync goes on") { c.status.map { $0.freeze == nil } ?? false }
            } else {
                try await until("this Mac is out") { if case .ended = c.state { true } else { false } }
            }
        }
    }
}
