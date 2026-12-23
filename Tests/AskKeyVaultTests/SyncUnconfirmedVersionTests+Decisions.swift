import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What a restriction may not take back, and what a cleanup and a Hide wait for.
extension SyncUnconfirmedVersionTests {
    // MARK: What a restriction says

    /// The applied version is stricter than one of this Mac's that loosened it and got no answer. Nobody asks for the stricter
    /// one again, so none is built: not by a frozen Mac, and not before new content in an asset.
    func testALooseningRestrictsNothing() async throws {
        let soon = Date(timeIntervalSince1970: 1_900_000_000), later = soon + 1_000
        for what in ["unhide", "restore", "longer"] {
            let (library, macs) = try await makeMember(), vault = library.vault, expiry = what == "longer" ? soon : nil
            let (_, id) = try remoteCredential(library, macs, Self.name, permission: what == "unhide" ? .hidden : .allowed, expiresAt: expiry)
            switch what {
            case "unhide": try vault.updateCredentialPermission(id: id, permission: .allowed, using: .allow)
            case "restore":
                try vault.deleteTextCredential(id: id, using: .allow)
                try confirm(library, build(library, macs))
                try vault.restoreRecycledTextCredential(id: id, using: .allow)
            default: try save(library, id, value: "synthetic-second", expiresAt: later)
            }
            let loosened = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
            XCTAssertFalse(try vault.hasRestrictionToBuild(as: here(macs), frozen: true), what)
            XCTAssertEqual(try build(library, macs, frozen: true), [], what)
            XCTAssertEqual(try waiting(library).version(), loosened, what)

            try save(library, id, value: large, expiresAt: expiry.map { _ in later })
            XCTAssertEqual(try build(library, macs, frozen: true), [], what)
            let next = try XCTUnwrap(build(library, macs).first), content = try object(next.content)
            XCTAssertFalse(try waiting(library).restrictionOnly, what)
            XCTAssertEqual(content.components.map(\.value), [.text(large)], what)
            XCTAssertEqual(content.permission, .allowed, what)
            XCTAssertNil(content.deletedAt, what)
            XCTAssertEqual(content.expiresAt, expiry.map { _ in later }, what)
        }
    }

    /// A deletion says nothing of the permission. What a frozen Mac publishes for it is recycled, and as strict as what the
    /// person chose before: a Hide counts in any case, and another restriction once it was built.
    func testADeletionKeepsWhatWasRestricted() async throws {
        for (permission, step) in [(CredentialPermission.hidden, "recorded"), (.hidden, "sent"), (.ask, "built"), (.ask, "sent")] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            let what = "\(permission), \(step)"
            var seen = [remote.version.vector]
            try library.vault.updateCredentialPermission(id: id, permission: permission, using: .allow)
            if step != "recorded" {
                let restriction = try XCTUnwrap(build(library, macs, frozen: true).first, what)
                seen.append(restriction.vector)
                if step == "sent" {
                    XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: 1), [restriction.itemID], what)
                }
            }
            try delete(library, id)
            let next = try XCTUnwrap(build(library, macs, frozen: true).first, what), content = try object(next.content)
            try assertFresh(next, over: seen, macs)
            XCTAssertNotNil(content.deletedAt, what)
            XCTAssertEqual(content.permission, permission, what)
            XCTAssertEqual(try build(library, macs, frozen: true), [], "once, \(what)")
            let deletion = try XCTUnwrap(build(library, macs).first, what)
            XCTAssertEqual(deletion.contentFormat, SyncItemVersion.tombstoneFormat, what)
        }
    }

    /// CloudKit may have a recycling, or a shorter expiry, that the person has taken back since. A Hide from a frozen Mac
    /// dominates it, and does not tell that it was taken back, which loosens. That goes after the thaw.
    func testAFrozenHideLoosensNothing() async throws {
        let soon = Date(timeIntervalSince1970: 1_900_000_000), later = soon + 1_000
        for step in ["recycling built", "recycling sent", "restore built", "expiry sent"] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            let expires = step == "expiry sent"
            if expires { try save(library, id, expiresAt: soon) } else { try library.vault.deleteTextCredential(id: id, using: .allow) }
            let strict = try XCTUnwrap(step == "recycling built" ? build(library, macs).first : sendWithoutAnswer(library, macs).first, step)
            var seen = [remote.version.vector, strict.vector]
            if expires {
                try save(library, id, expiresAt: later)
            } else {
                try library.vault.restoreRecycledTextCredential(id: id, using: .allow)
            }
            if step == "restore built" { seen.append(try XCTUnwrap(build(library, macs).first, step).vector) }
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)

            let hide = try XCTUnwrap(build(library, macs, frozen: true).first, step), content = try object(hide.content)
            try assertFresh(hide, over: seen, macs)
            XCTAssertEqual(content.permission, .hidden, step)
            XCTAssertEqual(content.deletedAt != nil, step == "recycling sent" || step == "restore built", step)
            XCTAssertEqual(content.expiresAt, expires ? soon : nil, step)
            XCTAssertEqual(try build(library, macs, frozen: true), [], "once, \(step)")
            try confirm(library, [hide])
            for next in try build(library, macs) {
                let content = try object(next.content)
                XCTAssertEqual(content.permission, .hidden, step)
                XCTAssertNil(content.deletedAt, step)
                XCTAssertEqual(content.expiresAt, expires ? later : nil, step)
                try confirm(library, [next])
            }
            XCTAssertEqual(try library.row(id), .hidden, step)
            XCTAssertEqual(try library.vault.listRecycledTextCredentials().map(\.id), [], step)
            XCTAssertEqual(try build(library, macs), [], step)
        }
    }

    /// What goes before new content says what the person wants now. CloudKit may have a recycling or a shorter expiry that was
    /// taken back since, and it does not last until the content is uploaded.
    func testWhatGoesBeforeContentTakesARestrictionBack() async throws {
        let soon = Date(timeIntervalSince1970: 1_900_000_000), later = soon + 1_000
        for expires in [false, true] {
            let what = "expires: \(expires)"
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            if expires { try save(library, id, expiresAt: soon) } else { try library.vault.deleteTextCredential(id: id, using: .allow) }
            let strict = try XCTUnwrap(sendWithoutAnswer(library, macs).first, what)
            if !expires { try library.vault.restoreRecycledTextCredential(id: id, using: .allow) }
            try save(library, id, value: large, .hidden, expiresAt: expires ? later : nil)

            let restriction = try XCTUnwrap(build(library, macs).first, what), content = try object(restriction.content)
            XCTAssertTrue(try waiting(library).restrictionOnly, what)
            try assertFresh(restriction, over: [remote.version.vector, strict.vector], macs)
            XCTAssertEqual(content.permission, .hidden, what)
            XCTAssertNil(content.deletedAt, what)
            XCTAssertEqual(content.expiresAt, expires ? later : nil, what)
        }
    }

    // MARK: What a cleanup waits for

    /// Keep the Other's, of A's branch whose content takes an asset, and a Hide. The restriction that goes first is confirmed,
    /// and covers both sides without the content that was chosen.
    private func decidedWithAHide(_ library: SyncPermissionLibrary, _ macs: Macs) throws -> (item: SyncID, branch: SyncInboundItem) {
        let (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
        let branch = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                   content: Macs.credential(Self.name, value: large, permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try resolve(library, try conflict(library), .keepTheOthers)
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let restriction = try build(library, macs)
        XCTAssertTrue(try waiting(library).restrictionOnly)
        try confirm(library, restriction)
        return (remote.version.itemID, branch)
    }

    /// A second decision replaces the first one's resolution, which nobody confirmed, and takes that decision along under a
    /// pair of its own. Neither branch is closed before CloudKit has it.
    func testNoCleanupGoesBeforeASecondResolution() async throws {
        let (library, macs) = try await makeMember(), (item, first) = try decidedWithAHide(library, macs)
        let second = try macs.item("B", Macs.id("second branch"), ["B": 2], kind: .branch, origin: item,
                                   content: Macs.credential(Self.name, value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, second), [.conflict])
        let resolution = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        XCTAssertEqual(resolution.itemID, item)
        try resolve(library, try conflict(library), .keepThisMacs)
        let next = try XCTUnwrap(build(library, macs).first)
        XCTAssertEqual(next.resolves, [resolution.digest, second.version.digest].sorted())
        XCTAssertEqual(try object(next.content).components.map(\.value), [.text(large)])
        XCTAssertEqual(try build(library, macs), [], "CloudKit has neither resolution")
        try confirm(library, [next])
        var closed: [SyncID] = []
        for _ in 0..<2 { closed += try send(library, macs).map(\.itemID) }
        XCTAssertEqual(closed, [first.version.itemID, second.version.itemID])
        XCTAssertEqual(try build(library, macs), [])
    }

    /// Another Mac's change of the original meets the resolution before CloudKit has it. What was chosen goes on as this Mac's
    /// branch, or, where the other side has the same content, in an automatic resolution that names no pair. The branch that
    /// was decided is not closed before CloudKit has that.
    func testNoCleanupGoesBeforeWhatAConflictMadeOfTheResolution() async throws {
        for isSame in [false, true] {
            let (library, macs) = try await makeMember(), (item, branch) = try decidedWithAHide(library, macs)
            if !isSame { try sendWithoutAnswer(library, macs) }
            let other = try macs.item("B", item, ["B": 2], content: Macs.credential(Self.name, value: isSame ? large : "synthetic-b",
                                                                                 permission: .allowed))
            XCTAssertEqual(try receive(library, macs, other), [.conflict])
            let mine = try XCTUnwrap(build(library, macs).first)
            XCTAssertEqual(mine.kind, isSame ? .credential : .branch)
            XCTAssertEqual(mine.resolves, [])
            XCTAssertEqual(try object(mine.content).components.map(\.value), [.text(large)])
            XCTAssertEqual(try build(library, macs), [], "same: \(isSame)")
            try confirm(library, [mine])
            XCTAssertEqual(try build(library, macs).map(\.itemID), [branch.version.itemID], "same: \(isSame)")
        }
    }

    /// Another Mac's edit has replaced the resolution here, so the pair that the applied version names says nothing. A
    /// restriction that goes alone from a frozen Mac carries no decision, so the cleanup does not wait for CloudKit to have it.
    func testACleanupDoesNotWaitForARestriction() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
        let item = remote.version.itemID
        let branch = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: item,
                                   content: Macs.credential(Self.name, value: "synthetic-a", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try resolve(library, try conflict(library), .keepThisMacs)
        let resolution = try XCTUnwrap(send(library, macs).first)
        let edited = try macs.item("B", item, ["A": 1, "B": 2, "Here": resolution.vector.counter(for: here(macs))],
                                   content: Macs.credential(Self.name, value: "synthetic-b", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, edited), [.applied])
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs, frozen: true).map(\.itemID), [item])
        XCTAssertTrue(try waiting(library).restrictionOnly)
        XCTAssertEqual(try build(library, macs).map(\.itemID), [branch.version.itemID])
    }

    // MARK: What a Hide waits for

    /// B decides A's branch, which A restricts meanwhile, and chooses Hidden as this Mac did. Once the resolution and its
    /// cleanup are both here, in whichever order they come, this Mac's Hide has done its work: B's unhide after that stays.
    func testAHiddenResolutionEndsTheHide() async throws {
        for cleanupFirst in [false, true] {
            let what = "cleanup first: \(cleanupFirst)"
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name)
            let item = remote.version.itemID, branch = Macs.id("branch")
            let versions = try [(UInt64(1), CredentialPermission.ask), (2, .hidden)].map { counter, permission in
                try macs.item("A", branch, ["A": counter, "B": 1], kind: .branch, origin: item,
                              content: Macs.credential(Self.name, value: "synthetic-a", permission: permission))
            }
            for version in versions { XCTAssertEqual(try receive(library, macs, version), [.conflict], what) }
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let hide = try XCTUnwrap(send(library, macs).first), mine = hide.vector.counter(for: try here(macs))
            let pair = [hide.digest, versions[0].version.digest]
            func fromB(_ counter: UInt64, resolves: [SyncDigest], _ permission: CredentialPermission) throws -> SyncInboundItem {
                try macs.item("B", item, ["A": 1, "B": counter, "Here": mine], resolves: resolves,
                              content: Macs.credential(Self.name, value: "synthetic-b", permission: permission))
            }
            let cleanup = try macs.item("B", branch, ["A": 1, "B": 3, "Here": mine], kind: .branch, origin: item, resolves: pair, content: nil)
            var arrivals: [(SyncInboundItem, SyncApplyOutcome)] = [(try fromB(2, resolves: pair, .hidden), .applied), (cleanup, .closedBranch)]
            if cleanupFirst { arrivals.reverse() }
            for (arrival, outcome) in arrivals {
                XCTAssertTrue(try library.state(id).hasHideIntent, what)
                XCTAssertEqual(try receive(library, macs, arrival), [outcome], what)
            }
            XCTAssertFalse(try library.state(id).hasHideIntent, what)
            XCTAssertNil(try record(library, item)?.payload.awaitedResolution, what)
            XCTAssertEqual(try library.row(id), .hidden, what)

            XCTAssertEqual(try receive(library, macs, fromB(4, resolves: [], .ask)), [.applied], what)
            XCTAssertEqual(try build(library, macs), [], what)
            XCTAssertEqual(try library.row(id), .ask, what)
        }
    }
}
