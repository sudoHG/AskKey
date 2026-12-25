import AskKeyBroker
@testable import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// A later change to an item whose last version CloudKit has not confirmed (credential-sync spec → Sending → Unconfirmed
/// versions): what replaces it, and what is still owed. A member library ("Here") with A and B. What a restriction may not
/// take back, and what a cleanup and a Hide wait for, is in `SyncUnconfirmedVersionTests+Decisions.swift`. Synthetic values
/// only.
final class SyncUnconfirmedVersionTests: SyncConflictTestCase {
    static let name = "SYNTHETIC-ONE"
    let large = String(repeating: "x", count: 1_000_000)

    func queue(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncQueuedSend] {
        try library.vault.syncSendQueue(as: try XCTUnwrap(macs.admissions["Here"]), under: 1)
    }

    func save(_ library: SyncPermissionLibrary, _ id: String, value: String = "synthetic-value",
              _ permission: CredentialPermission = .allowed, expiresAt: Date? = nil) throws {
        _ = try library.vault.updateTextCredential(id: id, .init(name: Self.name, value: value, permission: permission, expiresAt: expiresAt),
                                                   using: .allow)
    }

    func delete(_ library: SyncPermissionLibrary, _ id: String) throws {
        try library.vault.deleteTextCredential(id: id, using: .allow)
        try library.vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
    }

    /// Builds what is due and hands it over, as a send does that ends without an answer.
    @discardableResult
    func sendWithoutAnswer(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> [SyncItemVersion] {
        let built = try build(library, macs), sends = try queue(library, macs)
        XCTAssertEqual(try library.vault.handOverSyncVersions(sends, under: 1, at: Date()), Set(sends.map(\.itemID)))
        return built
    }

    /// The only version that awaits confirmation.
    func waiting(_ library: SyncPermissionLibrary, line: UInt = #line) throws -> SyncBuiltVersion {
        let built = try library.vault.syncBuiltVersions()
        XCTAssertEqual(built.count, 1, line: line)
        return try XCTUnwrap(built.first, line: line)
    }

    // MARK: What replaces it

    /// The change replaces the version, whether or not a send had it: one row, a vector over everything that either saw, and
    /// a fresh entry of this Mac's. Only a version that a send had is remembered as one that CloudKit may have.
    func testALaterChangeReplacesTheVersion() async throws {
        for isHandedOver in [false, true] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            try save(library, id, value: "synthetic-first")
            let first = try XCTUnwrap(isHandedOver ? sendWithoutAnswer(library, macs).first : build(library, macs).first)
            // Another Mac's version, which this Mac's first one had not seen, does not reach the queue: that is a conflict.
            for (index, value) in ["synthetic-second", "synthetic-third"].enumerated() {
                try save(library, id, value: value)
                XCTAssertEqual(try intents(library).count, 1)
                let next = try XCTUnwrap(build(library, macs).first)
                XCTAssertEqual(next.itemID, remote.version.itemID)
                try assertFresh(next, over: [remote.version.vector, first.vector], macs)
                XCTAssertEqual(try object(next.content).components.map(\.value), [.text(value)])
                let waiting = try waiting(library)
                XCTAssertEqual(try waiting.version(), next)
                XCTAssertEqual(try waiting.baseVector(), remote.version.vector, "confirmed is what it was built on")
                XCTAssertEqual(waiting.replaced?.count ?? 0, isHandedOver ? 1 : 0, "\(index)")
                XCTAssertEqual(try intents(library), [])
            }
            XCTAssertEqual(try build(library, macs), [], "nothing has changed since")
            try confirm(library, [try waiting(library).version()])
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
        }
    }

    /// A new credential's change goes out with the vector of the one that nobody confirmed, and there is no base.
    func testALaterChangeOfANewCredential() async throws {
        let (library, macs) = try await makeMember(), id = try library.create(Self.name, .allowed)
        let first = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        XCTAssertNil(try waiting(library).baseVector())
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs, frozen: true), [], "a frozen Mac sends no content")
        let next = try XCTUnwrap(build(library, macs).first), waiting = try waiting(library)
        try assertFresh(next, over: [first.vector], macs)
        XCTAssertEqual(try object(next.content).permission, .hidden)
        XCTAssertNil(try waiting.baseVector())
        XCTAssertFalse(waiting.restrictionOnly)
        XCTAssertTrue(try XCTUnwrap(queue(library, macs).first).restricts)
        XCTAssertFalse(try XCTUnwrap(queue(library, macs).first).restrictionOnly)
    }

    /// CloudKit may have a version under every epoch that a send used, and one that it replaced as well, however the epochs
    /// went on. Nothing else here says so, and all of them are in use. In another library they are not.
    func testTheEpochsThatSendsUsed() async throws {
        let (library, macs) = try await makeMember(), id = try library.create(Self.name, .allowed)
        try build(library, macs)
        XCTAssertNil(try waiting(library).sentEpochs)
        for epoch in [1, 1, 3] { XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: UInt32(epoch), at: Date()).count, 1) }
        XCTAssertEqual(try waiting(library).sentEpochs, [1, 3])
        try save(library, id, value: "synthetic-second")
        try build(library, macs)
        XCTAssertEqual(try waiting(library).sentEpochs, [1, 3])
        XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: 4, at: Date()).count, 1)
        XCTAssertEqual(try waiting(library).sentEpochs, [1, 3, 4])
        XCTAssertEqual(try library.vault.syncWrapEpochs(libraryID: library.libraryID).items, [1, 3, 4])

        let next = SyncID.random()
        try library.store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: next).encoded()) }
        XCTAssertEqual(try library.vault.syncWrapEpochs(libraryID: next).items, [])
        try save(library, id, value: "synthetic-third")
        try build(library, macs, libraryID: next)
        XCTAssertNil(try waiting(library).replaced)
        XCTAssertEqual(try library.vault.syncWrapEpochs(libraryID: next).items, [1])
    }

    /// A frozen Mac sends the restriction of what it has not sent yet, or of what it never got an answer for, and keeps the
    /// content back. That replaces the restriction later, which has no answer either, and covers all that went before.
    func testContentReplacesARestrictionThatNobodyConfirmed() async throws {
        for (wasSent, isHidden) in [(false, true), (true, true), (true, false)] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            // Only a Hide is remembered apart from the version.
            try save(library, id, value: "synthetic-second", isHidden ? .hidden : .ask)
            var seen = [remote.version.vector]
            if wasSent { seen += try sendWithoutAnswer(library, macs).map(\.vector) }
            let restriction = try XCTUnwrap(build(library, macs, frozen: true).first, "sent: \(wasSent), hidden: \(isHidden)")
            XCTAssertTrue(try waiting(library).restrictionOnly)
            try assertFresh(restriction, over: seen, macs)
            XCTAssertEqual(try object(restriction.content).components.map(\.value), [.text("synthetic-value")])
            XCTAssertEqual(try object(restriction.content).permission, isHidden ? .hidden : .ask)
            XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: 1, at: Date()), [restriction.itemID])
            XCTAssertEqual(try intents(library).count, 1)
            XCTAssertEqual(try build(library, macs, frozen: true), [], "once")
            let next = try XCTUnwrap(build(library, macs).first)
            try assertFresh(next, over: seen + [restriction.vector], macs)
            XCTAssertEqual(try object(next.content).components.map(\.value), [.text("synthetic-second")])
            XCTAssertEqual(try object(next.content).permission, isHidden ? .hidden : .ask)
            XCTAssertFalse(try waiting(library).restrictionOnly)
            XCTAssertEqual(try intents(library), [])
        }
    }

    /// A frozen Mac loosens nothing, not even over a restriction of its own that has no answer. That one goes on, and what the
    /// person chose follows it after the thaw.
    func testAFrozenMacLoosensNothing() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let hide = try XCTUnwrap(build(library, macs, frozen: true).first)
        XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: 1, at: Date()), [hide.itemID])
        try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
        XCTAssertEqual(try build(library, macs, frozen: true), [])
        XCTAssertEqual(try queue(library, macs).map(\.digest), [hide.digest])
        let next = try XCTUnwrap(build(library, macs).first)
        try assertFresh(next, over: [remote.version.vector, hide.vector], macs)
        XCTAssertEqual(try object(next.content).permission, .ask)
    }

    /// An edit that was sent before another Mac's branch came may still reach CloudKit. So may the Hide that replaces it, with
    /// the same content: it does not wait for the person to decide about the branch.
    func testAHideKeepsTheContentWhileABranchIsOpen() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name)
        try save(library, id, value: "synthetic-second", .ask)
        let edit = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        let theirs = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                   content: Macs.credential(Self.name, value: "synthetic-a"))
        XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let next = try XCTUnwrap(build(library, macs).first)
        XCTAssertEqual(next.itemID, remote.version.itemID)
        try assertFresh(next, over: [remote.version.vector, edit.vector], macs)
        XCTAssertEqual(try object(next.content).components.map(\.value), [.text("synthetic-second")])
        XCTAssertEqual(try object(next.content).permission, .hidden)
        XCTAssertEqual(try intents(library), [])
        XCTAssertEqual(try library.vault.syncConflicts().count, 1, "still open")
    }

    /// The version of another Mac that dominates what this one had, but not what it sent, is a conflict over what the person
    /// did last. The branch carries that, with everything that was seen.
    func testAConflictTakesTheLastChange() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name)
        try save(library, id, value: "synthetic-first", .ask)
        let first = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        try save(library, id, value: "synthetic-second", .hidden)
        try build(library, macs)
        let other = try macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(Self.name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, other), [.conflict])
        let branch = try XCTUnwrap(build(library, macs).first)
        XCTAssertEqual(branch.originID, remote.version.itemID)
        XCTAssertEqual(branch.vector.compare(first.vector), .dominates)
        XCTAssertEqual(try object(branch.content).components.map(\.value), [.text("synthetic-second")])
        XCTAssertEqual(try object(branch.content).permission, .hidden)
    }

    /// A group has no permission, and what is done to it next replaces the version that nobody confirmed.
    func testALaterChangeToAGroup() async throws {
        let (library, macs) = try await makeMember(), vault = library.vault
        try vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
        var seen = [try XCTUnwrap(sendWithoutAnswer(library, macs).first)]
        for present in [false, true] {
            if present {
                try vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow)
            } else {
                try vault.deleteCredentialGroup("SYNTHETIC-TEAM", using: .allow)
            }
            let next = try XCTUnwrap(build(library, macs).first), send = try XCTUnwrap(queue(library, macs).first)
            XCTAssertEqual(next.itemID, seen[0].itemID)
            try assertFresh(next, over: seen.map(\.vector), macs)
            XCTAssertEqual(try groupObject(next.content).present, present)
            XCTAssertFalse(send.restricts)
            XCTAssertEqual(try vault.handOverSyncVersions([send], under: 1, at: Date()), [next.itemID])
            seen.append(next)
        }
    }

    // MARK: A restriction

    /// CloudKit may have an unhide that this Mac has taken back. What takes it back says what the applied version says, and
    /// goes out all the same.
    func testARestrictionIsBuiltThoughItEqualsTheAppliedVersion() async throws {
        for frozen in [false, true] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .hidden)
            try library.vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
            let unhide = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
            XCTAssertEqual(try object(unhide.content).permission, .allowed)
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            XCTAssertEqual(try library.vault.syncSendsDue(), [], "the unhide does not go again")
            let hide = try XCTUnwrap(build(library, macs, frozen: frozen).first), send = try XCTUnwrap(queue(library, macs).first)
            try assertFresh(hide, over: [remote.version.vector, unhide.vector], macs)
            XCTAssertEqual(try object(hide.content).permission, .hidden)
            XCTAssertTrue(send.restricts)
            XCTAssertEqual(try build(library, macs, frozen: frozen), [], "once")
            try confirm(library, [hide])
            XCTAssertEqual(try library.row(id), .hidden)
            XCTAssertEqual(try build(library, macs), [])
        }
    }

    /// New content that takes an asset goes after the restriction that came with it, which carries the content that CloudKit
    /// has. Where that takes an asset too, one version says both, and so it does for small content.
    func testARestrictionGoesBeforeContentThatTakesAnAsset() async throws {
        let cases = [("synthetic-value", large, true), ("synthetic-value", "synthetic-second", false), (large, large + "y", false)]
        for (confirmed, value, isApart) in cases {
            for isLate in [false, true] {
                let what = "\(confirmed.count) to \(value.count), late: \(isLate)", (library, macs) = try await makeMember()
                let id = try library.create(Self.name, .allowed)
                try save(library, id, value: confirmed)
                try confirm(library, build(library, macs))
                try save(library, id, value: value, isLate ? .allowed : .hidden)
                if isLate {
                    // The content was on its way already.
                    try sendWithoutAnswer(library, macs)
                    try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
                }
                let first = try XCTUnwrap(build(library, macs).first), waiting = try waiting(library)
                XCTAssertEqual(waiting.restrictionOnly, isApart, what)
                XCTAssertEqual(try object(first.content).permission, .hidden, what)
                XCTAssertEqual(try object(first.content).components.map(\.value), [.text(isApart ? confirmed : value)], what)
                XCTAssertEqual(try intents(library).count, isApart ? 1 : 0, "what it does not carry waits, \(what)")
                XCTAssertEqual(try build(library, macs), [], what)
                try confirm(library, [first])
                let second = try build(library, macs)
                XCTAssertEqual(try second.map { try object($0.content).components.map(\.value) }, isApart ? [[.text(value)]] : [], what)
                XCTAssertEqual(try second.map { try object($0.content).permission }, isApart ? [.hidden] : [], what)
                try confirm(library, second)
                XCTAssertEqual(try self.value(library, id), value, what)
                XCTAssertEqual(try build(library, macs), [], what)
            }
        }
    }

    /// The content that a restriction leaves behind may be a resolution's, whether that was sent or not. Its pair and its
    /// decision come back with it, so the conflict still closes and its branch gets its cleanup. The restriction covers both
    /// sides, as the resolution does that follows it. A frozen Mac's does as well, over a resolution that was sent.
    func testARestrictionLeavesTheResolutionInTheQueue() async throws {
        for (wasSent, frozen) in [(true, false), (false, false), (true, true)] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            let theirs = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                       content: Macs.credential(Self.name, value: large, permission: .allowed))
            XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
            try resolve(library, try conflict(library), .keepTheOthers)
            var seen = [remote.version.vector, theirs.version.vector]
            if wasSent { seen += try sendWithoutAnswer(library, macs).map(\.vector) }
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let hide = try XCTUnwrap(build(library, macs, frozen: frozen).first)
            XCTAssertEqual(hide.resolves, [])
            XCTAssertEqual(try object(hide.content).components.map(\.value), [.text("synthetic-value")])
            try assertFresh(hide, over: seen, macs)
            try confirm(library, [hide])
            let next = try XCTUnwrap(build(library, macs).first { $0.itemID == remote.version.itemID })
            XCTAssertEqual(next.resolves, [remote.version.digest, theirs.version.digest].sorted())
            XCTAssertEqual(try object(next.content).components.map(\.value), [.text(large)])
            XCTAssertEqual(try object(next.content).permission, .hidden)
            XCTAssertEqual(try build(library, macs), [], "no cleanup while only the restriction is confirmed")
            try confirm(library, [next])
            let cleanup = try XCTUnwrap(build(library, macs).first)
            XCTAssertEqual([cleanup.itemID], [theirs.version.itemID])
            XCTAssertEqual(cleanup.resolves, next.resolves)
        }
    }

    // MARK: What a send may still carry

    /// Once something stricter than a version is recorded, no send takes that version, and the one that has it ends. What is
    /// not stricter waits for the send.
    func testWhatSupersedesAVersion() async throws {
        let soon = Date(timeIntervalSince1970: 1_900_000_000), later = soon + 1_000
        let steps: [(what: String, isSuperseded: Bool, change: (SyncPermissionLibrary, String) throws -> Void)] = [
            ("nothing", false, { _, _ in }), ("edit", false, { try self.save($0, $1, value: "synthetic-second", expiresAt: later) }),
            ("allow", false, { try self.save($0, $1, .allowed, expiresAt: later) }),
            ("longer", false, { try self.save($0, $1, expiresAt: later + 1) }),
            ("ask", true, { try $0.vault.updateCredentialPermission(id: $1, permission: .ask, using: .allow) }),
            ("hide", true, { try $0.vault.updateCredentialPermission(id: $1, permission: .hidden, using: .allow) }),
            ("shorter", true, { try self.save($0, $1, expiresAt: soon) }),
            ("recycle", true, { try $0.vault.deleteTextCredential(id: $1, using: .allow) }), ("delete", true, { try self.delete($0, $1) })
        ]
        for step in steps {
            let (library, macs) = try await makeMember(), id = try library.create(Self.name, .allowed), vault = library.vault
            _ = try library.create("SYNTHETIC-OTHER", .allowed)
            try save(library, id, step.what == "allow" ? .ask : .allowed, expiresAt: later)
            try build(library, macs)
            let sends = try queue(library, macs), item = try XCTUnwrap(sends.first { try record(library, $0.itemID)?.credentialID == id })
            XCTAssertEqual(sends.count, 2)
            XCTAssertFalse(try vault.hasSupersededSend(sends))
            try step.change(library, id)
            XCTAssertEqual(try vault.hasSupersededSend(sends), step.isSuperseded, step.what)
            XCTAssertFalse(try vault.hasSupersededSend(sends.filter { $0.itemID != item.itemID }), step.what)
            XCTAssertEqual(try queue(library, macs).contains { $0.itemID == item.itemID }, !step.isSuperseded, step.what)
            XCTAssertEqual(try vault.syncSendsDue().count, step.isSuperseded ? 1 : 2, step.what)
            XCTAssertEqual(try vault.handOverSyncVersions(sends, under: 1, at: Date()).count, step.isSuperseded ? 1 : 2, step.what)
            // One that is gone from the queue, or no longer the one that the send has, counts too.
            try build(library, macs)
            XCTAssertEqual(try vault.hasSupersededSend(sends), step.what != "nothing", step.what)
        }
    }

    /// The branch that stands for this Mac's side of a conflict is restricted by what the person does to the credential.
    func testWhatSupersedesABranch() async throws {
        for hides in [false, true] {
            let (library, macs) = try await makeMember(), (_, _, id) = try conflictOnTheOriginal(library, macs, Self.name)
            let branch = try XCTUnwrap(build(library, macs).first), sends = try queue(library, macs)
            XCTAssertEqual(branch.kind, .branch)
            XCTAssertEqual(try library.vault.handOverSyncVersions(sends, under: 1, at: Date()), [branch.itemID])
            if hides { try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow) }
            XCTAssertEqual(try library.vault.hasSupersededSend(sends), hides)
            XCTAssertEqual(try library.vault.hasRestrictionToBuild(as: here(macs), frozen: false), hides)
            let next = try build(library, macs)
            XCTAssertEqual(next.map(\.itemID), hides ? [branch.itemID] : [])
            for next in next {
                try assertFresh(next, over: [branch.vector], macs)
                XCTAssertEqual(try object(next.content).permission, .hidden)
                XCTAssertTrue(try XCTUnwrap(queue(library, macs).first).restricts)
            }
        }
    }

    /// Of a side that is too large to be published, a Hide goes out alone, over the other side. What else that side says, here
    /// a shorter expiry, does not hold it back. A version of this Mac's from before the conflict does not go once the Hide is
    /// recorded, and the pair of one that was a resolution stays with the content.
    func testAHideOverTheOtherSideOfALocalOnlyConflict() async throws {
        for older in ["none", "edit", "resolution"] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name), vault = library.vault
            let item = remote.version.itemID
            switch older {
            case "edit": try save(library, id, value: "synthetic-second", .ask)
            case "resolution":
                XCTAssertEqual(try receive(library, macs, macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                                                    content: Macs.credential(Self.name, value: "synthetic-a"))), [.conflict])
                try resolve(library, try conflict(library), .keepThisMacs)
            default: break
            }
            let sent = older == "none" ? [] : try sendWithoutAnswer(library, macs)
            let notes = String(repeating: "n", count: SyncWriterCap.paddedCount)
            _ = try vault.updateTextCredential(id: id, .init(name: Self.name, value: "synthetic-large", privateNotes: notes, permission: .ask,
                                                             expiresAt: Date(timeIntervalSince1970: 1_900_000_000)), using: .allow)
            let other = try macs.item("B", item, ["B": 2], content: Macs.credential(Self.name, value: "synthetic-b"))
            XCTAssertEqual(try receive(library, macs, other), [.conflict], older)
            XCTAssertEqual(try build(library, macs), [], older)
            XCTAssertTrue(try conflict(library, source: other.version.digest.rawValue).isLocalOnly, older)
            try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            XCTAssertEqual(try vault.syncSendsDue(), [], older)
            let hide = try XCTUnwrap(build(library, macs).first, older), sends = try queue(library, macs)
            try assertFresh(hide, over: [other.version.vector] + sent.map(\.vector), macs)
            XCTAssertEqual(try object(hide.content).components.map(\.value), [.text("synthetic-b")], older)
            XCTAssertEqual(try object(hide.content).permission, .hidden, older)
            XCTAssertEqual(sends.map(\.digest), [hide.digest], older)
            XCTAssertFalse(try vault.hasSupersededSend(sends), older)
            XCTAssertEqual(try vault.handOverSyncVersions(sends, under: 1, at: Date()), [hide.itemID], older)
            XCTAssertEqual(try build(library, macs), [], "once, \(older)")
            let kept = try XCTUnwrap(intents(library).first)
            XCTAssertEqual(try object(kept.revision).components.map(\.value), [.text("synthetic-large")], older)
            XCTAssertEqual(try kept.resolutionDigests(), sent.first?.resolves ?? [], older)
        }
    }

    /// Whether something waits that goes before other content, which is what ends an upload.
    func testWhatMakesRoomForItself() async throws {
        let steps: [(what: String, restricts: Bool, whenFrozen: Bool, change: (SyncPermissionLibrary, String) throws -> Void)] = [
            ("nothing", false, false, { _, _ in }), ("edit", false, false, { try self.save($0, $1, value: "synthetic-second") }),
            ("create", false, false, { library, _ in try library.create("SYNTHETIC-NEW", .hidden) }),
            ("group", false, false, { library, _ in try library.vault.createCredentialGroup("SYNTHETIC-TEAM", using: .allow) }),
            ("hide", true, true, { try $0.vault.updateCredentialPermission(id: $1, permission: .hidden, using: .allow) }),
            ("hide in an asset", true, true, { try self.save($0, $1, value: self.large, .hidden) }),
            ("recycle", true, true, { try $0.vault.deleteTextCredential(id: $1, using: .allow) }),
            ("delete", true, true, { try self.delete($0, $1) })
        ]
        for step in steps {
            let (library, macs) = try await makeMember(), (_, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            try step.change(library, id)
            for frozen in [false, true] {
                XCTAssertEqual(try library.vault.hasRestrictionToBuild(as: here(macs), frozen: frozen), frozen ? step.whenFrozen : step.restricts,
                               "\(step.what), frozen: \(frozen)")
            }
            try confirm(library, build(library, macs))
            try confirm(library, build(library, macs))
            XCTAssertFalse(try library.vault.hasRestrictionToBuild(as: here(macs), frozen: false), step.what)
        }
    }

    // MARK: What CloudKit may have

    /// The values of a version that a later one has replaced count as published while CloudKit may have it: for a departure
    /// that comes later as well, until the later one is confirmed.
    func testTheValuesOfAReplacedVersionCount() async throws {
        for (isHandedOver, isConfirmed) in [(true, false), (false, false), (true, true)] {
            let (library, macs) = try await makeMember(), id = try library.create(Self.name, .ask)
            try confirm(library, build(library, macs))
            try save(library, id, value: "synthetic-second", .ask)
            if isHandedOver { try sendWithoutAnswer(library, macs) } else { try build(library, macs) }
            try save(library, id, value: "synthetic-third", .ask)
            let last = try build(library, macs)
            if isConfirmed { try confirm(library, last) }
            try await macs.remove("B", by: "A")
            try library.vault.recordSyncExposures(try macs.state.exposures)
            let departed = try XCTUnwrap(macs.admissions["B"])
            let entries = try XCTUnwrap(library.store.readSyncTables { try $0.exposure(departed) }).entries
            XCTAssertEqual(entries.count, 1)
            // One that left before any of these was written could read none of them.
            let earlier = SyncExposure(admission: Macs.digest("earlier"), lastEpoch: 0, answer: nil, statement: Macs.digest("statement"))
            try library.vault.recordSyncExposures([earlier])
            XCTAssertEqual(try library.store.readSyncTables { try $0.exposure(earlier.admission) }?.entries, [])
            XCTAssertEqual(entries.first?.values.count, isHandedOver && !isConfirmed ? 2 : 1,
                           "handed over: \(isHandedOver), confirmed: \(isConfirmed)")
        }
    }

    /// Another Mac put back what this one deleted for good. Its version dominates the deletion, which nobody confirmed here.
    /// That one is confirmed by it, so nothing is due any more, and nothing is owed.
    func testADroppedVersionConfirmsTheDeletion() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name)
        let item = remote.version.itemID
        try delete(library, id)
        let deletion = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        XCTAssertEqual(deletion.contentFormat, SyncItemVersion.tombstoneFormat)
        let restored = try macs.item("B", item, ["B": 2, "Here": deletion.vector.counter(for: here(macs))], content: Macs.credential(Self.name))
        for _ in 0..<2 {
            XCTAssertEqual(try receive(library, macs, restored), [.deletedHere])
            XCTAssertEqual(try library.vault.syncBuiltVersions(), [])
            XCTAssertEqual(try library.vault.syncTombstonesOwed(), [])
            XCTAssertEqual(try build(library, macs), [])
        }
        XCTAssertEqual(try record(library, item)?.payload.applied?.version(), deletion)
        XCTAssertEqual(try library.vault.listTextCredentials().map(\.id), [])
    }

    /// B decides A's branch, which A restricts meanwhile. The resolution applies here, though it has not seen that, and B's
    /// cleanup closes the branch. Then nothing is left to wait for, and a Hide of this Mac's ends once it is confirmed.
    func testAResolutionThatIsHereLeavesNothingToAwait() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name)
        let item = remote.version.itemID, branch = Macs.id("branch")
        let first = try macs.item("A", branch, ["A": 1, "B": 1], kind: .branch, origin: item,
                                  content: Macs.credential(Self.name, value: "synthetic-a"))
        let second = try macs.item("A", branch, ["A": 2, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential(Self.name, value: "synthetic-a", permission: .hidden))
        for version in [first, second] { XCTAssertEqual(try receive(library, macs, version), [.conflict]) }
        let pair = [remote.version.digest, first.version.digest].sorted()
        let resolution = try macs.item("B", item, ["A": 1, "B": 2], resolves: pair, content: Macs.credential(Self.name, value: "synthetic-b"))
        XCTAssertEqual(try receive(library, macs, resolution), [.applied])
        let cleanup = try macs.item("B", branch, ["A": 1, "B": 3], kind: .branch, origin: item, resolves: pair, content: nil)
        XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
        XCTAssertNil(try record(library, item)?.payload.awaitedResolution)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        try confirm(library, build(library, macs))
        XCTAssertFalse(try library.state(id).hasHideIntent)
    }

    /// The records under another epoch than the newest are listed, whoever wrapped them.
    func testWhatIsWrappedUnderAnotherEpochIsListed() async throws {
        let (library, macs) = try await makeMember()
        let theirs = try macs.item("B", Macs.id("theirs"), ["B": 1], content: Macs.credential("SYNTHETIC-THEIRS"))
        let remote = SyncInboundItem(version: theirs.version, wrapEpoch: 1, systemFields: Data([1]))
        XCTAssertEqual(try receive(library, macs, remote), [.applied])
        _ = try library.create(Self.name, .ask)
        let mine = try XCTUnwrap(build(library, macs).first), permit = try macs.permit
        XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: mine.itemID, digest: mine.digest, wrapEpoch: 2, systemFields: Data([2]),
                                                           permit: permit))
        XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 1), [mine.itemID], "of a branch that was left")
        XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 2), [remote.version.itemID])
        XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 3), [remote.version.itemID, mine.itemID])

        // The rows of an earlier library stay, and none of their records is in this one.
        let next = SyncID.random()
        try library.store.writeSyncTables { try $0.setState(.binding, SyncBindingPayload(libraryID: next).encoded()) }
        XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 3), [])
        let id = try credentialID(library, mine.itemID)
        try save(library, id, value: "synthetic-second")
        let here = try XCTUnwrap(build(library, macs, libraryID: next).first)
        XCTAssertTrue(try library.vault.confirmSyncVersion(itemID: here.itemID, digest: here.digest, wrapEpoch: 2, systemFields: Data([3]),
                                                           permit: permit))
        XCTAssertEqual(try library.vault.syncItemsNotWrapped(under: 3), [mine.itemID])
    }

    // MARK: The status

    /// A decision is not done before the branch it decided is closed on the other Macs too. One that has nothing left to do
    /// does not count, whoever closed the branch.
    func testADecisionCountsUntilItsCleanupIsConfirmed() async throws {
        for closesElsewhere in [false, true] {
            let (library, macs) = try await makeMember(), (remote, _) = try remoteCredential(library, macs, Self.name)
            let item = remote.version.itemID
            func waiting() throws -> Set<SyncID> { try library.vault.syncOutboundStatus(writer: here(macs)).waiting }
            let theirs = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                       content: Macs.credential(Self.name, value: "synthetic-a"))
            XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
            XCTAssertEqual(try waiting(), [])
            try resolve(library, try conflict(library), .keepThisMacs)
            XCTAssertEqual(try waiting(), [item])
            let resolution = try build(library, macs)
            try confirm(library, resolution)
            XCTAssertEqual(try waiting(), [item], "its cleanup is not built yet")
            if closesElsewhere {
                let cleanup = try macs.item("B", theirs.version.itemID, ["A": 1, "B": 2, "Here": 9], kind: .branch, origin: item,
                                            resolves: resolution[0].resolves, content: nil)
                XCTAssertEqual(try receive(library, macs, cleanup), [.closedBranch])
            } else {
                let cleanup = try build(library, macs)
                XCTAssertEqual(try waiting(), [theirs.version.itemID])
                try confirm(library, cleanup)
            }
            XCTAssertEqual(try waiting(), [])
        }
    }
}
