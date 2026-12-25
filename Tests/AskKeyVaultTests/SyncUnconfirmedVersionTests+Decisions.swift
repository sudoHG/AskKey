import AskKeyDevices
import Foundation
import XCTest
@testable import AskKeyVault

/// What a restriction may not take back, what a cleanup and a Hide wait for, and what comes back of this Mac's own.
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
            XCTAssertEqual(try build(library, macs, frozen: true), [], what)
            XCTAssertEqual(try waiting(library).version(), loosened, what)

            try save(library, id, value: large, expiresAt: expiry.map { _ in later })
            for frozen in [true, false] { XCTAssertFalse(try vault.hasRestrictionToBuild(as: here(macs), frozen: frozen), what) }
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
                    XCTAssertEqual(try library.vault.handOverSyncVersions(queue(library, macs), under: 1, at: Date()), [restriction.itemID], what)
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

    /// A deletion that got no answer goes out as a recycling once the Mac is frozen. That says no more of the permission and
    /// the expiry than CloudKit has confirmed.
    func testAFrozenMacRecyclesWhatItDeleted() async throws {
        let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
        try delete(library, id)
        let deletion = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
        XCTAssertEqual(deletion.contentFormat, SyncItemVersion.tombstoneFormat)
        let recycling = try XCTUnwrap(build(library, macs, frozen: true).first), content = try object(recycling.content)
        XCTAssertTrue(try waiting(library).restrictionOnly)
        try assertFresh(recycling, over: [remote.version.vector, deletion.vector], macs)
        XCTAssertNotNil(content.deletedAt)
        XCTAssertEqual(content.permission, .allowed)
        XCTAssertNil(content.expiresAt)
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
            let after = try build(library, macs)
            XCTAssertEqual(after.count, step == "recycling built" ? 0 : 1, step)
            for next in after {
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

    /// What goes before new content says what the person wants now. A recycling or a shorter expiry that CloudKit may have, but
    /// never confirmed, and that was taken back since, does not last until the content is uploaded.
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

    // MARK: What goes before a decision

    /// The version as a fetch brings it, so that this Mac knows what CloudKit holds under its name.
    private func fetched(_ item: SyncInboundItem) -> SyncInboundItem {
        SyncInboundItem(version: item.version, wrapEpoch: item.wrapEpoch, systemFields: Data([7]))
    }

    /// `decided` was built to publish the other side, `theirs`, which CloudKit holds and this Mac never applied. The first build
    /// is that decision itself, and no restriction of the content from before replaces `theirs`: not from a frozen Mac, and
    /// not for a Hide after it, which goes with the decision.
    private func assertNothingGoesBefore(_ library: SyncPermissionLibrary, _ macs: Macs, _ id: String, over theirs: SyncItemVersion,
                                         _ what: String, line: UInt = #line) throws {
        let chosen = try object(theirs.content)
        func assertDecides(_ version: SyncItemVersion, _ permission: CredentialPermission) throws {
            XCTAssertEqual(version.itemID, theirs.itemID, what, line: line)
            XCTAssertFalse(try waiting(library).restrictionOnly, what, line: line)
            XCTAssertEqual(version.vector.compare(theirs.vector), .dominates, what, line: line)
            XCTAssertEqual(try object(version.content).components.map(\.value), chosen.components.map(\.value), what, line: line)
            XCTAssertEqual(try object(version.content).permission, permission, what, line: line)
        }
        let decided = try XCTUnwrap(sendWithoutAnswer(library, macs).first, what, line: line)
        try assertDecides(decided, .ask)
        XCTAssertEqual(try build(library, macs, frozen: true), [], what, line: line)
        // It is what a Mac that is not frozen any more sends.
        XCTAssertEqual(try build(library, macs), [], what, line: line)
        XCTAssertEqual(try queue(library, macs).map(\.digest), [decided.digest], what, line: line)

        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        XCTAssertEqual(try build(library, macs, frozen: true), [], what, line: line)
        let hidden = try XCTUnwrap(build(library, macs).first, what, line: line)
        try assertDecides(hidden, .hidden)
        XCTAssertEqual(hidden.resolves, decided.resolves, what, line: line)
        XCTAssertEqual(try queue(library, macs).map(\.restricts), [true], what, line: line)
    }

    /// This Mac's side of a conflict is its own branch, and the person keeps the other one, which is stricter than the version
    /// that both were made from.
    func testNothingGoesBeforeAResolutionOverTheOtherSide() async throws {
        for value in [large, "synthetic-b"] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            try save(library, id, value: "synthetic-local")
            let theirs = try fetched(macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(Self.name, value: value)))
            XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
            XCTAssertEqual(try send(library, macs).map(\.kind), [.branch])
            try resolve(library, try conflict(library), .keepTheOthers)
            try assertNothingGoesBefore(library, macs, id, over: theirs.version, "\(value.count)")
        }
    }

    /// The person keeps the version of a Mac that was removed.
    func testNothingGoesBeforeAKeptVersion() async throws {
        for value in [large, "synthetic-b"] {
            let (library, macs) = try await makeMember(), item = Macs.id("held")
            let first = try macs.item("A", item, ["A": 1], content: Macs.credential(Self.name, value: "synthetic-a", permission: .allowed))
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            let held = try fetched(macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(Self.name, value: value)))
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try receive(library, macs, held), [.held])
            try library.vault.decideSyncHolds([try XCTUnwrap(library.vault.syncHolds().first)], choice: .keep,
                                              renameSuffix: { _, number in "\(number)" }, using: .allow)
            try assertNothingGoesBefore(library, macs, credentialID(library, item), over: held.version, "\(value.count)")
        }
    }

    /// The decision about the version of a Mac that was removed has a change of the person's own in it, whose content takes an
    /// asset, and a stricter permission: one made after a Keep, or one that a Discard publishes. What is built first is that
    /// change. No restriction goes before it, and none from a Mac that is frozen meanwhile: that one would not cover the
    /// version that CloudKit holds, and could never be saved.
    func testNothingGoesBeforeAChangeInADecision() async throws {
        for (choice, isFrozen) in [(SyncHoldChoice.keep, false), (.keep, true), (.discard, false), (.discard, true)] {
            let (library, macs) = try await makeMember(), item = Macs.id("held"), what = "\(choice), frozen: \(isFrozen)"
            let first = try macs.item("A", item, ["A": 1], content: Macs.credential(Self.name, value: "synthetic-a", permission: .allowed))
            XCTAssertEqual(try receive(library, macs, first), [.applied])
            let id = try credentialID(library, item)
            if choice == .discard { try save(library, id, value: large, .hidden) }
            let held = try fetched(macs.item("B", item, ["A": 1, "B": 1], content: Macs.credential(Self.name, value: "synthetic-b")))
            try await macs.remove("B", by: "A")
            XCTAssertEqual(try receive(library, macs, held), [.held])
            try library.vault.decideSyncHolds([try XCTUnwrap(library.vault.syncHolds().first)], choice: choice,
                                              renameSuffix: { _, number in "\(number)" }, using: .allow)
            if choice == .keep { try save(library, id, value: large, .hidden) }
            XCTAssertNil(try intent(library, credential: id).decision, what)

            if isFrozen { XCTAssertEqual(try build(library, macs, frozen: true), [], what) }
            let change = try XCTUnwrap(build(library, macs).first, what), content = try object(change.content)
            XCTAssertFalse(try waiting(library).restrictionOnly, what)
            XCTAssertEqual(change.vector.compare(held.version.vector), .dominates, what)
            XCTAssertEqual(content.components.map(\.value), [.text(large)], what)
            XCTAssertEqual(content.permission, .hidden, what)
            XCTAssertEqual(try queue(library, macs).map(\.digest), [change.digest], what)
        }
    }

    /// B made the same edit as this Mac, and the automatic resolution of the two names no pair.
    func testNothingGoesBeforeAnAutomaticResolution() async throws {
        for value in [large, "synthetic-same"] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            try save(library, id, value: value)
            let theirs = try fetched(macs.item("B", remote.version.itemID, ["B": 2], content: Macs.credential(Self.name, value: value)))
            XCTAssertEqual(try receive(library, macs, theirs), [.conflict])
            try assertNothingGoesBefore(library, macs, id, over: theirs.version, "\(value.count)")
            XCTAssertEqual(try waiting(library).version().resolves, [])
        }
    }

    /// CloudKit holds an earlier version of this Mac's, which got no answer and was replaced since, so the applied version
    /// does not cover what it holds. That is no decision: a Hide goes out over both at once.
    func testARestrictionGoesOverAnEarlierVersionOfThisMacs() async throws {
        for (value, frozen) in [(large, false), ("synthetic-third", true)] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            try save(library, id, value: "synthetic-second")
            let earlier = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
            try save(library, id, value: value)
            let later = try XCTUnwrap(build(library, macs).first)
            XCTAssertEqual(try receive(library, macs, fetched(arrival(earlier))), [.ignored])
            XCTAssertEqual(try record(library, earlier.itemID)?.payload.server?.version.digest, earlier.digest.rawValue)

            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let hide = try XCTUnwrap(build(library, macs, frozen: frozen).first, "frozen: \(frozen)")
            XCTAssertTrue(try waiting(library).restrictionOnly, "frozen: \(frozen)")
            XCTAssertEqual(try object(hide.content).permission, .hidden)
            try assertFresh(hide, over: [remote.version.vector, earlier.vector, later.vector], macs)
        }
    }

    /// The same with a restriction that went before a decision, whose content is still to come. The next one goes out at once
    /// too, also where CloudKit holds one that this Mac has replaced since.
    func testARestrictionBeforeADecisionGoesOverAnEarlierOne() async throws {
        for frozen in [false, true] {
            let (library, macs) = try await makeMember(), (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
            let branch = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                       content: Macs.credential(Self.name, value: large, permission: .allowed))
            XCTAssertEqual(try receive(library, macs, branch), [.conflict])
            try resolve(library, try conflict(library), .keepTheOthers)
            try library.vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
            let first = try XCTUnwrap(sendWithoutAnswer(library, macs).first)
            try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let second = try XCTUnwrap(build(library, macs).first)
            XCTAssertEqual(try receive(library, macs, fetched(arrival(first))), [.ignored])

            try library.vault.deleteTextCredential(id: id, using: .allow)
            let third = try XCTUnwrap(build(library, macs, frozen: frozen).first, "frozen: \(frozen)"), content = try object(third.content)
            XCTAssertTrue(try waiting(library).restrictionOnly, "frozen: \(frozen)")
            try assertFresh(third, over: [branch.version.vector, first.vector, second.vector], macs)
            XCTAssertEqual(content.permission, .hidden)
            XCTAssertNotNil(content.deletedAt)
        }
    }

    // MARK: What a cleanup waits for

    /// Keep the Other's, of A's branch whose content takes an asset, and a stricter permission. The restriction that goes first
    /// is confirmed, and covers both sides without the content that was chosen.
    private func decided(_ library: SyncPermissionLibrary, _ macs: Macs,
                         restrictedTo permission: CredentialPermission = .hidden) throws -> (item: SyncID, branch: SyncInboundItem) {
        let (remote, id) = try remoteCredential(library, macs, Self.name, permission: .allowed)
        let branch = try macs.item("A", Macs.id("branch"), ["A": 1, "B": 1], kind: .branch, origin: remote.version.itemID,
                                   content: Macs.credential(Self.name, value: large, permission: .allowed))
        XCTAssertEqual(try receive(library, macs, branch), [.conflict])
        try resolve(library, try conflict(library), .keepTheOthers)
        try library.vault.updateCredentialPermission(id: id, permission: permission, using: .allow)
        let restriction = try build(library, macs)
        XCTAssertTrue(try waiting(library).restrictionOnly)
        try confirm(library, restriction)
        return (remote.version.itemID, branch)
    }

    /// A second decision replaces the first one's resolution, which nobody confirmed, and takes that decision along under a
    /// pair of its own. Neither branch is closed before CloudKit has it.
    func testNoCleanupGoesBeforeASecondResolution() async throws {
        let (library, macs) = try await makeMember(), (item, first) = try decided(library, macs)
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
    /// was decided is not closed before CloudKit has that. A Hide meanwhile goes with the automatic resolution.
    func testNoCleanupGoesBeforeWhatAConflictMadeOfTheResolution() async throws {
        for (isSame, isHidden) in [(false, false), (true, false), (true, true)] {
            let (library, macs) = try await makeMember(), (item, branch) = try decided(library, macs, restrictedTo: .ask)
            let what = "same: \(isSame), hidden: \(isHidden)"
            if !isSame { try sendWithoutAnswer(library, macs) }
            let other = try fetched(macs.item("B", item, ["B": 2], content: Macs.credential(Self.name, value: isSame ? large : "synthetic-b",
                                                                                         permission: .allowed)))
            XCTAssertEqual(try receive(library, macs, other), [.conflict], what)
            var mine = try XCTUnwrap(build(library, macs).first, what)
            XCTAssertEqual(mine.kind, isSame ? .credential : .branch, what)
            XCTAssertEqual(mine.resolves, [], what)
            XCTAssertEqual(try object(mine.content).components.map(\.value), [.text(large)], what)
            XCTAssertEqual(try build(library, macs), [], what)
            if isHidden {
                try library.vault.updateCredentialPermission(id: credentialID(library, item), permission: .hidden, using: .allow)
                mine = try XCTUnwrap(build(library, macs).first, what)
                XCTAssertFalse(try waiting(library).restrictionOnly, what)
                XCTAssertEqual(try object(mine.content).components.map(\.value), [.text(large)], what)
                XCTAssertEqual(try object(mine.content).permission, .hidden, what)
                XCTAssertEqual(try build(library, macs), [], what)
            }
            try confirm(library, [mine])
            XCTAssertEqual(try build(library, macs).map(\.itemID), [branch.version.itemID], what)
        }
    }

    /// The resolution still waits behind its restriction when the person keeps a later version, of a Mac that was removed: a
    /// change or a deletion. What was chosen for the branch goes on as a branch of its own, right behind the version that was
    /// kept, and the kept one, which names no pair, waits like a resolution does. The branch that was decided is closed after it.
    func testNoCleanupGoesBeforeAKeptVersion() async throws {
        for isDeletion in [false, true] {
            let (library, macs) = try await makeMember(adding: ["B", "C", "Here"]), what = "deletion: \(isDeletion)"
            let (item, branch) = try decided(library, macs, restrictedTo: .ask)
            let restriction = try XCTUnwrap(record(library, item)?.payload.applied?.version(), what)
            let held = try fetched(macs.item("C", item, ["A": 1, "B": 1, "C": 1, "Here": restriction.vector.counter(for: here(macs))],
                                             content: isDeletion ? nil : Macs.credential(Self.name, value: "synthetic-c")))
            try await macs.remove("C", by: "A")
            XCTAssertEqual(try receive(library, macs, held), [.held], what)
            try library.vault.decideSyncHolds([try XCTUnwrap(library.vault.syncHolds().first)], choice: .keep,
                                              renameSuffix: { _, number in "\(number)" }, using: .allow)
            XCTAssertEqual(try intents(library).map(\.resolves), [nil], what)

            let built = try build(library, macs)
            XCTAssertEqual(built.map(\.kind), [.credential, .branch], what)
            XCTAssertEqual(built.first?.meaning, isDeletion ? .deletion : .version, what)
            XCTAssertEqual(try object(built.last?.content).components.map(\.value), [.text(large)], what)
            XCTAssertEqual(try build(library, macs), [], what)
            try confirm(library, built)
            XCTAssertEqual(try build(library, macs).map(\.itemID), [branch.version.itemID], what)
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

    // MARK: What comes back

    /// CloudKit saved this Mac's branch, but the answer was lost, and a Hide has replaced that version since. When a fetch
    /// brings it, it opens no conflict with this Mac's own credential, which nothing could decide: it only says what the next
    /// save replaces. Once the conflict is decided, nothing stays open, and the Hide can be taken back.
    func testAnEarlierVersionOfThisMacsBranchOpensNothing() async throws {
        for isFrozen in [false, true] {
            let (library, macs) = try await makeMember(), (_, other, id) = try conflictOnTheOriginal(library, macs, Self.name)
            let what = "frozen: \(isFrozen)", vault = library.vault
            let earlier = try XCTUnwrap(sendWithoutAnswer(library, macs).first, what)
            XCTAssertEqual(earlier.kind, .branch, what)
            try vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
            let hide = try XCTUnwrap(build(library, macs).first, what)
            XCTAssertEqual(hide.itemID, earlier.itemID, what)

            XCTAssertEqual(try receive(library, macs, fetched(arrival(earlier)), frozen: isFrozen), [.ignored], what)
            XCTAssertEqual(try library.state(id).reasons.map(\.source), [other.version.digest.rawValue], what)
            let branch = try XCTUnwrap(record(library, earlier.itemID), what)
            XCTAssertNil(branch.payload.applied, what)
            XCTAssertEqual(branch.payload.server?.version.digest, earlier.digest.rawValue, what)
            XCTAssertEqual(try queue(library, macs).map(\.digest), [hide.digest], what)
            XCTAssertEqual(try queue(library, macs).map(\.target), [.replacing(systemFields: Data([7]))], what)

            try confirm(library, [hide])
            try resolve(library, try conflict(library), .keepThisMacs)
            XCTAssertEqual(try library.state(id).reasons, [], what)
            for _ in 0..<2 { try send(library, macs) }
            XCTAssertEqual(try build(library, macs), [], what)
            try vault.updateCredentialPermission(id: id, permission: .ask, using: .allow)
            XCTAssertEqual(try library.row(id), .ask, what)
            XCTAssertEqual(try object(XCTUnwrap(send(library, macs).first).content).permission, .ask, what)
        }
    }
}
