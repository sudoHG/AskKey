import AskKeyBroker
import AskKeyDevices
import AskKeyDevicesTestSupport
import Foundation
import GRDB
import XCTest
@testable import AskKeyVault

/// What both Macs show after a merge (credential-sync spec → Joining and the merge plan). Synthetic values only.
final class SyncMergeCommitTests: SyncMergeTestCase {
    private typealias Shown = SyncShownCredential
    private let day: TimeInterval = 24 * 60 * 60
    private let early = Date(timeIntervalSince1970: 3_900_000_000), late = Date(timeIntervalSince1970: 4_000_000_000)

    /// Every way, and what another Mac shows of it.
    func testBothMacsShowWhatThePlanSaid() async throws {
        for allowRemote in [true, false] {
            let message = "Use Allow from other Macs \(allowRemote)"
            let (library, macs) = try await makeJoining()
            try local(library, "SYNTHETIC-SAME", "synthetic-same")
            try local(library, "synthetic-spelling", "synthetic-spelling")
            try local(library, "SYNTHETIC-MINE", "synthetic-mine", .allowed, group: "SYNTHETIC-TEAM")
            try local(library, "SYNTHETIC-CHAIN", "synthetic-chain")
            try local(library, "SYNTHETIC-CHAIN (Here)", "synthetic-second")
            try local(library, "SYNTHETIC-DIFFERENT", "synthetic-mine")
            try local(library, "SYNTHETIC-BIN", "synthetic-bin", .hidden, expiresAt: early, recycled: true)
            try local(library, "SYNTHETIC-RECYCLED", "synthetic-recycled", recycled: true)
            let items = try [
                remote(macs, "SYNTHETIC-SAME", "synthetic-same"),
                remote(macs, "SYNTHETIC-SPELLING", "synthetic-spelling"),
                remote(macs, "SYNTHETIC-THERE", "synthetic-there", .allowed, group: "SYNTHETIC-B"),
                // Each of the two links takes the name that the next one gives up.
                remote(macs, "SYNTHETIC-CHAIN", "synthetic-b"), remote(macs, "SYNTHETIC-CHAIN (Here)", "synthetic-chain"),
                remote(macs, "SYNTHETIC-CHAIN (Here) (Here)", "synthetic-second"),
                remote(macs, "SYNTHETIC-DIFFERENT", "synthetic-b"),
                remote(macs, "SYNTHETIC-BIN", "synthetic-bin", .allowed),
                remote(macs, "SYNTHETIC-BIN-THERE", "synthetic-b", deletedAt: Date(timeIntervalSince1970: 1_800_000_200)),
            ]
            let other = try otherMac(library, macs, items)
            let allowed: CredentialPermission = allowRemote ? .allowed : .ask
            var expected: [String: Shown] = [
                "SYNTHETIC-SAME": .used("synthetic-same"), "SYNTHETIC-SPELLING": .used("synthetic-spelling"),
                "SYNTHETIC-THERE": .used("synthetic-there", allowed, group: "SYNTHETIC-B"),
                "SYNTHETIC-CHAIN": .used("synthetic-b"), "SYNTHETIC-CHAIN (Here)": .used("synthetic-chain"),
                "SYNTHETIC-CHAIN (Here) (Here)": .used("synthetic-second"),
                "SYNTHETIC-DIFFERENT": .used("synthetic-b"), "SYNTHETIC-DIFFERENT (Here)": .used("synthetic-mine"),
                "SYNTHETIC-BIN": .used("synthetic-bin", allowed),
                "SYNTHETIC-BIN-THERE": .recycled(), "SYNTHETIC-RECYCLED": .recycled(),
                "SYNTHETIC-MINE": .used("synthetic-mine", .allowed, group: "SYNTHETIC-TEAM"),
            ]
            let plan = try merge(library, macs, items, allowRemote: allowRemote)
            XCTAssertEqual([plan.same, plan.joining, plan.addedHere], [5, 3, 4], message)
            XCTAssertEqual(try shown(library), expected, message)
            XCTAssertEqual(try events(library), [], message)
            XCTAssertNil(try library.vault.syncMergeDigests(), message)
            XCTAssertEqual(try library.vault.syncAllowRemote(libraryID: macs.libraryID).isOn, allowRemote, message)

            // Only what this Mac brings is sent: nothing of a linked one, nor of the copy that was in the Recycle Bin.
            let sent = try deliver(library, macs, to: other)
            XCTAssertEqual(Set(try sent.map { try object($0.content).name }),
                           ["SYNTHETIC-MINE", "SYNTHETIC-DIFFERENT (Here)", "SYNTHETIC-RECYCLED"], message)
            expected["SYNTHETIC-MINE"]?.permission = allowed
            expected["SYNTHETIC-THERE"]?.permission = .allowed
            expected["SYNTHETIC-BIN"]?.permission = .allowed
            XCTAssertEqual(try shown(other), expected, message)
            XCTAssertEqual(try other.vault.syncConflicts(), [], message)
            XCTAssertEqual(try other.vault.listCredentialGroups().sorted(), ["SYNTHETIC-B", "SYNTHETIC-TEAM"], message)
        }
    }

    /// The stricter permission and the earlier expiry of a linked pair, on both Macs whatever the setting is. The group is
    /// the library's.
    func testALinkedPairTakesTheStricterSettings() async throws {
        for allowRemote in [true, false] {
            let message = "Use Allow from other Macs \(allowRemote)"
            let (library, macs) = try await makeJoining()
            typealias Case = (name: String, here: Shown, there: Shown, settings: Set<SyncMergePlan.Setting>, merged: Shown)
            // Off, what is allowed here stays allowed here, and what only the library allows asks.
            let kept: CredentialPermission = allowRemote ? .ask : .allowed
            let cases: [Case] = [
                ("SYNTHETIC-HIDDEN-HERE", .used("1", .hidden), .used("1", .allowed), [.permission], .used("1", .hidden)),
                ("SYNTHETIC-ASK-HERE", .used("2", .ask), .used("2", .allowed), [.permission], .used("2", .ask)),
                ("SYNTHETIC-ASK-THERE", .used("3", .allowed), .used("3", .ask), [.permission], .used("3", kept)),
                // Off, this Mac's own Allow is not what it publishes with the earlier expiry.
                ("SYNTHETIC-ASK-THERE-EARLY-HERE", .used("12", .allowed, expiresAt: early), .used("12", .ask, expiresAt: late),
                 [.permission, .expiry], .used("12", kept, expiresAt: early)),
                ("SYNTHETIC-HIDDEN-THERE", .used("4", .allowed), .used("4", .hidden), [.permission], .used("4", .hidden)),
                ("SYNTHETIC-BOTH-ALLOW", .used("5", .allowed), .used("5", .allowed), [], .used("5", .allowed)),
                ("SYNTHETIC-EARLY-HERE", .used("6", expiresAt: early), .used("6", expiresAt: late), [.expiry], .used("6", expiresAt: early)),
                ("SYNTHETIC-EARLY-THERE", .used("7", expiresAt: late), .used("7", expiresAt: early), [.expiry], .used("7", expiresAt: early)),
                ("SYNTHETIC-ONLY-HERE", .used("8", expiresAt: late), .used("8"), [.expiry], .used("8", expiresAt: late)),
                ("SYNTHETIC-ONLY-THERE", .used("9"), .used("9", expiresAt: late), [.expiry], .used("9", expiresAt: late)),
                ("SYNTHETIC-GROUP", .used("10", group: "SYNTHETIC-HERE"), .used("10", group: "SYNTHETIC-THERE"), [.group],
                 .used("10", group: "SYNTHETIC-THERE")),
                ("SYNTHETIC-NO-GROUP", .used("11", group: "SYNTHETIC-HERE"), .used("11"), [.group], .used("11")),
            ]
            for (name, here, _, _, _) in cases {
                try local(library, name, here.value ?? "", here.permission, group: here.group, expiresAt: here.expiresAt)
            }
            let items = try cases.map { name, _, there, _, _ in
                try remote(macs, name, there.value ?? "", there.permission, group: there.group, expiresAt: there.expiresAt)
            }
            let other = try otherMac(library, macs, items)
            let plan = try merge(library, macs, items, allowRemote: allowRemote)
            XCTAssertEqual(Dictionary(uniqueKeysWithValues: plan.differing.map { ($0.name, $0.settings) }),
                           Dictionary(uniqueKeysWithValues: cases.filter { !$0.settings.isEmpty }.map { ($0.name, $0.settings) }), message)
            XCTAssertEqual(try shown(library), Dictionary(uniqueKeysWithValues: cases.map { ($0.name, $0.merged) }), message)

            let sent = try deliver(library, macs, to: other).filter { $0.kind == .credential }
            XCTAssertEqual(Set(try sent.map { try object($0.content).name }),
                           ["SYNTHETIC-HIDDEN-HERE", "SYNTHETIC-ASK-HERE", "SYNTHETIC-ASK-THERE-EARLY-HERE", "SYNTHETIC-EARLY-HERE",
                            "SYNTHETIC-ONLY-HERE"],
                           "only what is stricter: \(message)")
            var merged = Dictionary(uniqueKeysWithValues: cases.map { ($0.name, $0.merged) })
            for name in ["SYNTHETIC-ASK-THERE", "SYNTHETIC-ASK-THERE-EARLY-HERE"] { merged[name]?.permission = .ask }
            XCTAssertEqual(try shown(other), merged, message)
            XCTAssertEqual(try other.vault.syncConflicts(), [], message)
        }
    }

    /// The library's Recycle Bin wins, and its 30 days begin here with the merge.
    func testACredentialInTheLibrarysRecycleBinMovesToTheOneHere() async throws {
        let clock = ManualDeviceClock(), recycled = clock.now().addingTimeInterval(-40 * day)
        let (library, macs) = try await makeJoining(now: clock.now)
        try local(library, "SYNTHETIC-RECYCLED-THERE", "synthetic-same", .hidden)
        let items = try [remote(macs, "SYNTHETIC-RECYCLED-THERE", "synthetic-same", deletedAt: recycled),
                         remote(macs, "SYNTHETIC-ONLY-THERE", "synthetic-b", deletedAt: recycled)]
        let plan = try merge(library, macs, items)
        XCTAssertEqual(plan.recycledHere, ["SYNTHETIC-RECYCLED-THERE"])
        XCTAssertEqual(try shown(library), ["SYNTHETIC-RECYCLED-THERE": .recycled(.hidden), "SYNTHETIC-ONLY-THERE": .recycled()])
        let sent = try XCTUnwrap(try send(library, macs).first)
        XCTAssertEqual(try object(sent.content).permission, .hidden)
        // The first pass is done with the staged records, which keep a credential from the purge.
        try library.vault.clearSyncStage(binding: XCTUnwrap(library.vault.syncBinding()?.id))
        XCTAssertEqual(try object(sent.content).deletedAt, recycled, "it stays in the library's Recycle Bin, since then")

        func purge() throws -> Int { try library.vault.purgeExpiredRecycledCredentials(afterFetchUnder: library.fetchPermit).count }
        try advance(clock, library, by: 30 * day - 60)
        XCTAssertEqual(try purge(), 0)
        try advance(clock, library, by: 120)
        XCTAssertEqual(try purge(), 2)
    }

    /// What the library deleted for good goes to the Recycle Bin here, also when another credential has its name since. What
    /// was deleted here for good comes back.
    func testTheKeptMappingCountsOnlyForWhatTheLibraryDeleted() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let vault = library.vault
        let (gone, _) = try remoteCredential(library, macs, "SYNTHETIC-GONE")
        let (replaced, _) = try remoteCredential(library, macs, "SYNTHETIC-REPLACED")
        let (deletedHere, id) = try remoteCredential(library, macs, "SYNTHETIC-DELETED-HERE")
        let held = try macs.item("C", Macs.id("held"), ["C": 1], content: Macs.credential("SYNTHETIC-HELD"))
        XCTAssertEqual(try receive(library, macs, held), [.applied])
        try vault.deleteTextCredential(id: id, using: .allow)
        try vault.permanentlyDeleteRecycledTextCredential(id: id, using: .allow)
        try await rejoin(library, macs)
        let items = try [
            macs.item("B", gone.version.itemID, ["B": 2], content: nil),
            macs.item("B", replaced.version.itemID, ["B": 2], content: nil),
            remote(macs, "SYNTHETIC-REPLACED", "synthetic-b", item: "its successor"), deletedHere,
            // C deleted it too, but C was removed, so nobody has accepted that.
            macs.item("C", Macs.id("held"), ["C": 2], content: nil),
        ]
        try await macs.remove("C", by: "A")
        let other = try otherMac(library, macs, items)
        let plan = try merge(library, macs, items)
        XCTAssertEqual(plan.recycledHere, ["SYNTHETIC-GONE", "SYNTHETIC-REPLACED (Here)"])
        XCTAssertEqual(plan.renamed, [.init(from: "SYNTHETIC-REPLACED", to: "SYNTHETIC-REPLACED (Here)")])
        XCTAssertEqual([plan.same, plan.joining, plan.addedHere, plan.removedMacChanges], [0, 3, 2, 1])
        let expected: [String: Shown] = [
            "SYNTHETIC-GONE": .recycled(), "SYNTHETIC-REPLACED (Here)": .recycled(),
            "SYNTHETIC-REPLACED": .used("synthetic-b"), "SYNTHETIC-DELETED-HERE": .used("synthetic-value"),
            "SYNTHETIC-HELD": .used("synthetic-value"),
        ]
        XCTAssertEqual(try shown(library), expected)
        try deliver(library, macs, to: other, epoch: macs.state.newestEpoch)
        XCTAssertEqual(try shown(other), expected)
    }

    /// Caps of an earlier membership, and settings of a copy in the Recycle Bin, are nobody's choice.
    func testNobodysChoiceStaysHere() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "C", "Here"])
        let vault = library.vault
        let frozen = try macs.item("B", Macs.id("SYNTHETIC-FROZEN"), ["B": 1], content: Macs.credential("SYNTHETIC-FROZEN", permission: .allowed))
        let withdrawn = try macs.item("C", Macs.id("SYNTHETIC-KEPT"), ["C": 1], content: Macs.credential("SYNTHETIC-KEPT", permission: .allowed))
        XCTAssertEqual(try receive(library, macs, frozen, withdrawn), [.applied, .applied])
        let hidden = try remoteCredential(library, macs, "SYNTHETIC-HIDDEN-HERE", permission: .allowed)
        _ = try vault.updateTextCredential(id: hidden.id, .init(name: "SYNTHETIC-HIDDEN-HERE", value: "synthetic-value",
                                                                permission: .hidden), using: .allow)
        try local(library, "SYNTHETIC-BIN", "synthetic-bin", expiresAt: Date(timeIntervalSince1970: 1_000), recycled: true)
        try await macs.remove("C", by: "A")
        XCTAssertEqual(try vault.withdrawSyncVersions(context: macs.context(here: "Here")).count, 1)
        try vault.setSyncFreeze(true, libraryID: library.libraryID)
        XCTAssertEqual(try shown(library)["SYNTHETIC-FROZEN"]?.permission, .ask)
        XCTAssertEqual(try shown(library)["SYNTHETIC-KEPT"]?.permission, .hidden)

        try await rejoin(library, macs)
        let items = try [
            frozen, hidden.item, remote(macs, "SYNTHETIC-BIN", "synthetic-bin", .allowed),
            // B kept what C had written.
            remote(macs, "SYNTHETIC-KEPT", "synthetic-value", .allowed, counters: ["B": 1, "C": 1], epoch: 2),
        ]
        let other = try otherMac(library, macs, items)
        XCTAssertEqual(try merge(library, macs, items).differing, [.init(name: "SYNTHETIC-HIDDEN-HERE", settings: [.permission])])
        let expected: [String: Shown] = [
            "SYNTHETIC-FROZEN": .used("synthetic-value", .allowed), "SYNTHETIC-KEPT": .used("synthetic-value", .allowed),
            "SYNTHETIC-BIN": .used("synthetic-bin", .allowed), "SYNTHETIC-HIDDEN-HERE": .used("synthetic-value", .hidden),
        ]
        XCTAssertEqual(try shown(library), expected)
        let sent = try deliver(library, macs, to: other, epoch: macs.state.newestEpoch)
        XCTAssertEqual(try sent.map { try object($0.content).name }, ["SYNTHETIC-HIDDEN-HERE"])
        XCTAssertEqual(try library.store.readSyncTables { try $0.rows(.recycle).count }, 0, "nothing here is recycled any more")
        XCTAssertEqual(try shown(other), expected)
    }

    /// A Mac that is frozen before it merges starts with that cap, on what it links too, and publishes none of it.
    func testAFrozenMacStartsWithTheCap() async throws {
        let (library, macs) = try await makeJoining()
        let names = ["SYNTHETIC-LINKED", "SYNTHETIC-HERE", "SYNTHETIC-THERE"]
        for name in names.dropLast() { try local(library, name, "synthetic-value", .allowed) }
        try library.vault.setSyncFreeze(true, libraryID: macs.libraryID)
        try merge(library, macs, [remote(macs, names[0], "synthetic-value", .allowed), remote(macs, names[2], "synthetic-value", .allowed)])
        XCTAssertEqual(try shown(library), Dictionary(uniqueKeysWithValues: names.map { ($0, .used("synthetic-value", .ask)) }))
        XCTAssertEqual(try intents(library).map(\.permission), [.allowed], "the credential that this Mac adds")
        try library.vault.setSyncFreeze(false, libraryID: macs.libraryID)
        XCTAssertEqual(try shown(library), Dictionary(uniqueKeysWithValues: names.map { ($0, .used("synthetic-value", .allowed)) }))
    }

    /// The group list is the union. A group here that the library spells otherwise is the library's item.
    func testTheGroupsOfBothSides() async throws {
        let (library, macs) = try await makeJoining()
        let vault = library.vault
        for name in ["SYNTHETIC-EMPTY-HERE", "SYNTHETIC-BOTH"] { try vault.createCredentialGroup(name, using: .allow) }
        try local(library, "SYNTHETIC-MEMBER", "synthetic-member", group: "Synthetic-Team")
        let items = try [
            group(macs, "B", Macs.id("empty there"), ["B": 1], "SYNTHETIC-EMPTY-THERE"),
            group(macs, "B", Macs.id("both"), ["B": 1], "synthetic-both"),
            group(macs, "B", Macs.id("removed"), ["B": 1], "SYNTHETIC-REMOVED", present: false),
            remote(macs, "SYNTHETIC-MEMBER", "synthetic-member", group: "SYNTHETIC-TEAM"),
        ]
        let other = try otherMac(library, macs, items)
        XCTAssertEqual(try merge(library, macs, items).differing, [], "another spelling is no other group")
        XCTAssertEqual(try vault.listCredentialGroups().sorted(),
                       ["SYNTHETIC-BOTH", "SYNTHETIC-EMPTY-HERE", "SYNTHETIC-EMPTY-THERE", "Synthetic-Team"])
        XCTAssertEqual(try shown(library)["SYNTHETIC-MEMBER"]?.group, "Synthetic-Team", "this Mac's spelling stays")
        let sent = try deliver(library, macs, to: other)
        XCTAssertEqual(Set(try sent.map { try groupObject($0.content).name }), ["SYNTHETIC-EMPTY-HERE"],
                       "a group of its members alone has no item")
        XCTAssertEqual(Set(try other.vault.listCredentialGroups().map { $0.lowercased() }),
                       ["synthetic-both", "synthetic-empty-here", "synthetic-empty-there", "synthetic-team"])
    }

    /// An open branch is a conflict here too, one that the original covers is none, and what the plan left staged stays so.
    /// Two credentials of one name are a collision, as Receiving has it.
    func testTheLibrarysStatesAreWhatReceivingMakesOfThem() async throws {
        let (library, macs) = try await makeJoining(adding: ["B", "C", "D", "Here"])
        try local(library, "SYNTHETIC-CONFLICT", "synthetic-value", .allowed)
        let original = Macs.id("SYNTHETIC-CONFLICT"), newer = Macs.id("SYNTHETIC-NEWER")
        func branch(_ name: String, of origin: SyncID, _ counters: [String: UInt64], _ content: Data?) throws -> SyncInboundItem {
            try macs.item("A", Macs.id(name), counters, kind: .branch, origin: origin,
                          resolves: content == nil ? [Macs.digest("one side"), Macs.digest("other side")] : [], content: content)
        }
        let theirs = try Macs.credential("SYNTHETIC-CONFLICT", value: "synthetic-a")
        let applied = try [
            remote(macs, "SYNTHETIC-CONFLICT", "synthetic-value", .allowed, counters: ["A": 1, "B": 2]),
            branch("open", of: original, ["A": 2, "B": 1], theirs), branch("covered", of: original, ["A": 1, "B": 1], theirs),
            branch("closed", of: original, ["A": 3, "B": 1], nil),
            remote(macs, "SYNTHETIC-TWICE", "synthetic-1", item: "first"), remote(macs, "SYNTHETIC-TWICE", "synthetic-2", item: "second"),
        ]
        let left = try [
            macs.item("B", newer, ["B": 3], content: Data("synthetic".utf8), contentFormat: 9),
            branch("of a newer one", of: newer, ["A": 3], theirs),
            remote(macs, "SYNTHETIC-REMOVED", "synthetic-c", writer: "C"),
            remote(macs, "SYNTHETIC-LEAVER", "synthetic-d", writer: "D"),
        ]
        try await macs.remove("C", by: "A")
        try await macs.leave("D")
        let plan = try merge(library, macs, applied + left), vault = library.vault
        XCTAssertEqual([plan.openConflicts, plan.addedHere, plan.same], [1, 1, 1])
        let conflict = try conflict(library)
        XCTAssertEqual(conflict.source, Macs.id("open").rawValue)
        XCTAssertEqual(try vault.syncCollisions().count, 1)
        XCTAssertEqual(try vault.syncHolds(), [])
        let first = SyncRecordName.item(Macs.id("first")).text < SyncRecordName.item(Macs.id("second")).text
        XCTAssertEqual(try shown(library), ["SYNTHETIC-CONFLICT": .used("synthetic-value", .ask),
                                            "SYNTHETIC-TWICE": .used(first ? "synthetic-1" : "synthetic-2")], "the conflict caps it")
        XCTAssertEqual(try send(library, macs), [], "the cap is not published")

        // A normal pass over the same records changes nothing of what the merge applied, and decides what it left.
        let context = try macs.context(excluded: vault.syncHeldDigests(), here: "Here")
        let fields = Data("fields".utf8)
        let rows = try storedRows(library)
        _ = try vault.applySyncItems(applied.map { .init(version: $0.version, wrapEpoch: $0.wrapEpoch, systemFields: fields) },
                                     context: context)
        XCTAssertEqual(try storedRows(library), rows)
        _ = try vault.applySyncItems(left, context: context)
        XCTAssertEqual(try vault.syncHolds().count, 1)
        XCTAssertEqual(try vault.syncConflicts(), [conflict])
    }

    /// This Mac wrote the branch in its earlier membership. Its conflict opens here all the same, and what the link publishes
    /// is what the person chose, not what the conflict caps.
    func testALinkWithAnOpenConflictPublishesThePersonsPermission() async throws {
        let (library, macs) = try await makeMember(adding: ["B", "Here"])
        let (original, id) = try remoteCredential(library, macs, "SYNTHETIC-OWN-BRANCH", permission: .allowed)
        _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-OWN-BRANCH", value: "synthetic-value",
                                                                 permission: .ask), using: .allow)
        let branch = try macs.item("Here", Macs.id("own branch"), ["Here": 7, "B": 1], kind: .branch, origin: original.version.itemID,
                                   content: Macs.credential("SYNTHETIC-OWN-BRANCH", value: "synthetic-earlier", permission: .hidden))
        try await rejoin(library, macs, listing: [branch.version])
        try merge(library, macs, [original, branch])
        XCTAssertEqual(try conflict(library).source, branch.version.itemID.rawValue)
        XCTAssertEqual(try shown(library)["SYNTHETIC-OWN-BRANCH"]?.permission, .hidden, "the conflict's cap")
        let intent = try intent(library, credential: id)
        XCTAssertEqual(intent.permission, .ask, "the person's choice")
        XCTAssertNil(intent.revision)
    }

    /// B resolved a conflict without the Hide that this Mac had published over it: the version applied, and the Hide stands.
    func testAHideThatIsNotFulfilledIsTheChoiceHere() async throws {
        let (library, macs) = try await makeMember()
        let (remote, other, id) = try conflictOnTheOriginal(library, macs, "SYNTHETIC-HIDE")
        try library.vault.updateCredentialPermission(id: id, permission: .hidden, using: .allow)
        let branch = try XCTUnwrap(try send(library, macs).first { $0.kind == .branch })
        let (resolution, cleanup) = try resolverVersions(macs, remote: remote, other: other, branch: branch, value: "synthetic-local")
        try receive(library, macs, resolution, cleanup)
        XCTAssertEqual(try library.state(id).base, .ask)
        XCTAssertTrue(try library.state(id).hasHideIntent)

        try await rejoin(library, macs, listing: [branch])
        let plan = try merge(library, macs, [resolution, cleanup])
        XCTAssertEqual(plan.differing, [.init(name: "SYNTHETIC-HIDE", settings: [.permission])])
        XCTAssertEqual(try intent(library, credential: id).permission, .hidden)
        XCTAssertEqual(try shown(library), ["SYNTHETIC-HIDE": .used("synthetic-local", .hidden)])
    }

    // MARK: Nothing half done

    /// A merge with something for every step of its transaction.
    private func makeEveryStep() async throws -> (SyncPermissionLibrary, Macs, [SyncInboundItem]) {
        let (library, macs) = try await makeMember(adding: ["B", "Here"])
        let vault = library.vault
        let (gone, _) = try remoteCredential(library, macs, "SYNTHETIC-GONE")
        try await rejoin(library, macs)
        try local(library, "SYNTHETIC-LINKED", "synthetic-linked", .hidden, group: "SYNTHETIC-HERE")
        try local(library, "SYNTHETIC-SPELLED", "synthetic-spelled")
        try local(library, "SYNTHETIC-TAKEN", "synthetic-here")
        try local(library, "SYNTHETIC-BIN", "synthetic-bin", recycled: true)
        try vault.createCredentialGroup("SYNTHETIC-EMPTY", using: .allow)
        let original = Macs.id("SYNTHETIC-CONFLICT")
        return (library, macs, try [
            macs.item("B", gone.version.itemID, ["B": 2], content: nil),
            remote(macs, "SYNTHETIC-LINKED", "synthetic-linked", group: "SYNTHETIC-THERE"),
            remote(macs, "SYNTHETIC-SPELLED (Here)", "synthetic-spelled"), remote(macs, "SYNTHETIC-SPELLED", "synthetic-b"),
            remote(macs, "SYNTHETIC-TAKEN", "synthetic-b"), remote(macs, "SYNTHETIC-BIN", "synthetic-bin"),
            remote(macs, "SYNTHETIC-CONFLICT", "synthetic-b"),
            macs.item("A", Macs.id("branch"), ["A": 1], kind: .branch, origin: original,
                      content: Macs.credential("SYNTHETIC-CONFLICT", value: "synthetic-a")),
            macs.item("A", Macs.id("closed branch"), ["A": 2], kind: .branch, origin: original,
                      resolves: [Macs.digest("one side"), Macs.digest("other side")], content: nil),
            group(macs, "B", Macs.id("group"), ["B": 1], "SYNTHETIC-THERE-EMPTY"),
        ])
    }

    /// Each trigger refuses one step's write, as a full disk would.
    func testAFailedStepLeavesEverythingAsItWas() async throws {
        let (library, macs, items) = try await makeEveryStep()
        let vault = library.vault, store = try library.store
        let id = { (name: String) throws in try XCTUnwrap(vault.listTextCredentials().first { $0.name == name }).id }
        let linked = try id("SYNTHETIC-LINKED"), spelled = try id("SYNTHETIC-SPELLED"), taken = try id("SYNTHETIC-TAKEN")
        let bin = try XCTUnwrap(vault.listRecycledTextCredentials().first { $0.name == "SYNTHETIC-BIN" }).id
        func hex(_ item: String) -> String { Macs.id(item).rawValue.map { String(format: "%02X", $0) }.joined() }
        let steps: [(step: String, trigger: String)] = [
            ("the member's binding", #"INSERT ON "sync_state" WHEN NEW."key" = 'binding'"#),
            ("what is cleared", #"DELETE ON "sync_records""#),
            ("a row given up", #"DELETE ON "credentials" WHEN OLD."id" = '\#(bin)'"#),
            ("a new name", #"UPDATE ON "credentials" WHEN OLD."id" = '\#(taken)'"#),
            ("a group's item", #"INSERT ON "sync_records" WHEN NEW."kind" = 2"#),
            ("a name given up", #"UPDATE ON "credentials" WHEN OLD."id" = '\#(spelled)'"#),
            ("a link", #"UPDATE ON "credentials" WHEN OLD."id" = '\#(linked)'"#),
            ("a new credential", #"INSERT ON "credentials""#),
            ("a branch", #"INSERT ON "sync_records" WHEN NEW."item_id" = X'\#(hex("branch"))'"#),
            ("a cleanup", #"INSERT ON "sync_records" WHEN NEW."item_id" = X'\#(hex("closed branch"))'"#),
            ("an intent of a link", #"INSERT ON "sync_outbound" WHEN NEW."record_name" = '\#(SyncRecordName.item(Macs.id("SYNTHETIC-LINKED")).text)'"#),
            ("a credential of this Mac", #"INSERT ON "sync_records" WHEN NEW."credential_id" = '\#(taken)'"#),
            ("the stored plan", #"DELETE ON "sync_state" WHEN OLD."key" = 'pending-plan'"#),
        ]
        let plan = try plan(library, macs, items), inventory = try scan(library, macs, items)
        let rows = try storedRows(library), before = try shown(library), counters = try vault.syncCounters()
        let notices = expectation(forNotification: .askKeyCredentialSnapshotDidChange, object: nil)
        notices.isInverted = true
        for (step, trigger) in steps {
            try await store.db.write { db in
                try db.execute(sql: "CREATE TEMP TRIGGER synthetic_failure BEFORE \(trigger) BEGIN SELECT RAISE(ABORT, 'synthetic'); END")
            }
            XCTAssertThrowsError(try commit(library, macs, plan, inventory), step) {
                XCTAssertEqual(($0 as? DatabaseError)?.message, "synthetic", "\(step): \($0)")
            }
            try await store.db.write { try $0.execute(sql: "DROP TRIGGER synthetic_failure") }
            XCTAssertEqual(try storedRows(library), rows, step)
            XCTAssertEqual(try shown(library), before, step)
        }
        await fulfillment(of: [notices], timeout: 0.1)
        XCTAssertEqual(try vault.syncCounters(), counters)

        let once = expectation(forNotification: .askKeyCredentialSnapshotDidChange, object: nil)
        once.expectedFulfillmentCount = 1
        once.assertForOverFulfill = true
        try commit(library, macs, plan, inventory)
        await fulfillment(of: [once], timeout: 1)
        XCTAssertEqual(Set(try shown(library).keys), [
            "SYNTHETIC-GONE", "SYNTHETIC-LINKED", "SYNTHETIC-SPELLED", "SYNTHETIC-SPELLED (Here)", "SYNTHETIC-TAKEN",
            "SYNTHETIC-TAKEN (Here)", "SYNTHETIC-BIN", "SYNTHETIC-CONFLICT",
        ])
        XCTAssertEqual(try vault.syncCounters(), counters, "no version was built")
    }

    /// Anything that the person has not seen means a new plan.
    func testAChangeSinceThePlanIsNotCommitted() async throws {
        typealias Change = (name: String, make: (SyncPermissionLibrary, Macs, inout [SyncInboundItem]) async throws -> Void)
        let changes: [Change] = [
            ("a local edit", { library, _, _ in
                let id = try XCTUnwrap(library.vault.listTextCredentials().first).id
                _ = try library.vault.updateTextCredential(id: id, .init(name: "SYNTHETIC-LINKED", value: "synthetic-next"), using: .allow)
            }),
            ("a new group", { library, _, _ in try library.vault.createCredentialGroup("SYNTHETIC-NEW", using: .allow) }),
            ("an agent's write", { [self] library, _, _ in
                try agentCommit(library.vault, .create(name: "SYNTHETIC-AGENT", value: "synthetic-agent"))
            }),
            ("a new version", { [self] _, macs, items in
                items[0] = try remote(macs, "SYNTHETIC-LINKED", "synthetic-linked", .hidden, writer: "C", counters: ["B": 1, "C": 1])
            }),
            ("a new record", { [self] _, macs, items in items.append(try remote(macs, "SYNTHETIC-NEW", "synthetic-b")) }),
            ("a new statement", { _, macs, _ in try await macs.add("E", by: "A") }),
        ]
        for (name, make) in changes {
            let (library, macs) = try await makeJoining(adding: ["B", "C", "Here"])
            try local(library, "SYNTHETIC-LINKED", "synthetic-linked")
            var items = try [remote(macs, "SYNTHETIC-LINKED", "synthetic-linked", writer: "C")]
            let plan = try plan(library, macs, items)
            try await make(library, macs, &items)
            let inventory = try scan(library, macs, items), rows = try storedRows(library)
            XCTAssertThrowsError(try commit(library, macs, plan, inventory), name) { XCTAssertEqual($0 as? SyncMergeError, .changed, name) }
            XCTAssertEqual(try storedRows(library), rows, name)
        }
    }

    /// A final head decides a leaver's version, and moves neither the tip nor a digest.
    func testAChangedVerdictIsNotCommitted() async throws {
        let (library, macs) = try await makeJoining(adding: ["B", "Here"])
        let items = try [remote(macs, "SYNTHETIC-LEAVER", "synthetic-b")]
        let head = try await macs.leave("B", listing: items.map(\.version))
        let plan = try plan(library, macs, items)
        XCTAssertEqual([plan.addedHere, plan.removedMacChanges], [0, 1])
        let inventory = try scan(library, macs, items, finalHeads: [head])
        XCTAssertThrowsError(try commit(library, macs, plan, inventory)) { XCTAssertEqual($0 as? SyncMergeError, .changed) }
        XCTAssertEqual(try library.vault.planSyncMerge(inventory).addedHere, 1)
    }

    /// The library's stage may change between the scan and the transaction.
    func testAStagedRecordIsJudgedAgainWhenItIsOpened() async throws {
        let (library, macs) = try await makeJoining()
        let judged = try remote(macs, "SYNTHETIC-THERE", "synthetic-1")
        let inventory = try scan(library, macs, [judged]), next = try remote(macs, "SYNTHETIC-THERE", "synthetic-2", counters: ["B": 2])
        let swapped = SyncMergeInventory(binding: inventory.binding, libraryID: inventory.libraryID, tip: inventory.tip,
                                         ownDevice: inventory.ownDevice, ownName: inventory.ownName, eligibility: inventory.eligibility,
                                         records: inventory.records, newerRecords: 0) { _ in next }
        XCTAssertThrowsError(try library.vault.planSyncMerge(swapped)) { XCTAssertEqual($0 as? SyncMergeError, .changed) }
    }

    /// A late or a second commit writes nothing at all, the one Use Allow from other Macs of this Mac included.
    func testWhatIsRefusedLeavesTheSettingAsItWas() async throws {
        let (library, macs) = try await makeJoining()
        let vault = library.vault, items = try [remote(macs, "SYNTHETIC-THERE", "synthetic-there")]
        try vault.saveSyncAllowRemote(true, libraryID: macs.libraryID)
        func assertRefused(_ plan: SyncMergePlan, _ inventory: SyncMergeInventory, session: UInt64? = nil, _ message: String,
                           _ matches: (Error) -> Bool = { $0 as? SyncMergeError == .refused }) throws {
            let session = try session ?? vault.authorizeSyncMerge(using: .allow), rows = try storedRows(library)
            XCTAssertThrowsError(try vault.commitSyncMerge(plan, with: inventory, allowRemote: false, session: session,
                                                           under: macs.permit), message) { XCTAssertTrue(matches($0), "\(message): \($0)") }
            XCTAssertEqual(try storedRows(library), rows, message)
            XCTAssertEqual(try vault.syncAllowRemote(libraryID: macs.libraryID), .on, message)
        }
        let plan = try plan(library, macs, items), inventory = try scan(library, macs, items)
        XCTAssertThrowsError(try vault.authorizeSyncMerge(using: .deny))
        let session = try vault.authorizeSyncMerge(using: .allow)
        vault.endManagementSession()
        try vault.beginManagementSession(using: .allow)
        try assertRefused(plan, inventory, session: session, "a session that closed") { !($0 is SyncMergeError) }

        try library.store.writeSyncTables { try $0.endBinding(.left) }
        try assertRefused(plan, inventory, "an ended binding")
        try join(library, macs)
        try assertRefused(plan, inventory, "another binding")
        let otherPermit = try SyncPermit(macs.access.permit(), libraryID: .random(), userRecordName: "synthetic-account")
        let next = try self.plan(library, macs, items)
        XCTAssertThrowsError(try vault.commitSyncMerge(next, with: scan(library, macs, items), allowRemote: false,
                                                       session: vault.authorizeSyncMerge(using: .allow), under: otherPermit)) {
            XCTAssertEqual($0 as? SyncMergeError, .refused, "another library's permit")
        }
        try assertRefused(plan, try scan(library, macs, items), "the plan of another binding")
        try commit(library, macs, next, scan(library, macs, items))
        try assertRefused(next, try scan(library, macs, items), "a second commit")
    }

    /// What stood when the commit began is checked again in its transaction.
    func testAChangeJustBeforeTheTransactionIsNotCommittedOver() async throws {
        let changes: [(name: String, make: (SyncPermissionLibrary) throws -> Void, isExpected: (Error) -> Bool)] = [
            ("the binding ends", { try $0.store.writeSyncTables { try $0.endBinding(.left) } }, { $0 as? SyncMergeError == .refused }),
            ("the session closes", { $0.vault.endManagementSession() }, { $0 is VaultError }),
            ("a credential goes", { try $0.store.db.write { try $0.execute(sql: "DELETE FROM credentials") } },
             { $0 as? SyncMergeError == .changed }),
        ]
        for (name, make, isExpected) in changes {
            let (library, macs) = try await makeJoining()
            try local(library, "SYNTHETIC-LINKED", "synthetic-linked")
            let items = try [remote(macs, "SYNTHETIC-LINKED", "synthetic-linked", .hidden)]
            let plan = try plan(library, macs, items), inventory = try scan(library, macs, items)
            let session = try library.vault.authorizeSyncMerge(using: .allow)
            // A permit asks whether its storage stands when it is made, and again once the exclusive change has begun.
            nonisolated(unsafe) var change: (() throws -> Void)?
            let permit = SyncPermit(try macs.access.permit(verifyStorage: {
                try change?()
                return true
            }), libraryID: macs.libraryID, userRecordName: "synthetic-account")
            change = { try make(library) }
            XCTAssertThrowsError(try library.vault.commitSyncMerge(plan, with: inventory, allowRemote: true, session: session,
                                                                   under: permit), name) { XCTAssertTrue(isExpected($0), "\(name): \($0)") }
            XCTAssertNotEqual(try library.vault.syncBinding()?.state, .member, name)
            XCTAssertNil(try record(library, items[0].version.itemID), name)
        }
    }

    /// A record that comes out otherwise than the plan has it ends the transaction.
    func testAnUnexpectedOutcomeIsNotCommitted() async throws {
        let (library, macs) = try await makeJoining()
        let items = try [remote(macs, "SYNTHETIC-THERE", "synthetic-there")]
        var plan = try plan(library, macs, items)
        plan.arrivals = [.init(item: items[0].version.itemID, outcomes: [.collision])]
        let inventory = try scan(library, macs, items), rows = try storedRows(library)
        XCTAssertThrowsError(try commit(library, macs, plan, inventory)) { XCTAssertEqual($0 as? SyncMergeError, .unexpected(.applied)) }
        XCTAssertEqual(try storedRows(library), rows)
    }

    /// What was asked for or handed out under the old content ends.
    func testRequestsForWhatChangedEnd() async throws {
        let (library, macs) = try await makeJoining()
        let linked = try local(library, "SYNTHETIC-LINKED", "synthetic-linked", .allowed)
        let renamed = try local(library, "SYNTHETIC-TAKEN", "synthetic-taken"), kept = try local(library, "SYNTHETIC-MINE", "synthetic-mine")
        let pending = try [library.pendingApproval(linked, "synthetic-linked"), library.pendingApproval(renamed, "synthetic-taken")]
        let other = try library.pendingApproval(kept, "synthetic-mine")
        try merge(library, macs, [remote(macs, "SYNTHETIC-LINKED", "synthetic-linked", .hidden), remote(macs, "SYNTHETIC-TAKEN", "synthetic-b")])
        for ticket in pending { XCTAssertEqual(try library.status(ticket), .cancelled) }
        XCTAssertNotEqual(try library.status(other), .cancelled)
    }

    /// A merge that only adds a group changes the catalog.
    func testAGroupAloneChangesTheCatalog() async throws {
        let (library, macs) = try await makeJoining()
        let once = expectation(forNotification: .askKeyCredentialSnapshotDidChange, object: nil)
        try merge(library, macs, [group(macs, "B", Macs.id("group"), ["B": 1], "SYNTHETIC-TEAM")])
        await fulfillment(of: [once], timeout: 1)
        XCTAssertEqual(try library.vault.listCredentialGroups(), ["SYNTHETIC-TEAM"])
    }
}
