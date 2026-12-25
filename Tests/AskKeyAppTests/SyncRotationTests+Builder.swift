import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What the one builder of Removes and Rotates derives: the entries, the envelopes and their epochs (credential-sync
/// spec → Membership statements → Departed entries, New epochs).
extension SyncRotationTests {
    /// Removes `target` as T13 will.
    @discardableResult
    func remove(_ target: Mac, by mac: Mac, recoveryKey: SyncRotation.RecoveryKey = .keep) async throws -> SyncStatement {
        let vault = mac.vault, target = try target.admission
        return try await mac.coordinator.append {
            try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: recoveryKey), in: vault)
        }
    }

    /// The epochs in the envelope that `statement` issued to `mac`.
    func epochs(for mac: Mac, in statement: SyncStatement, signedBy signer: Mac) throws -> [UInt32] {
        let envelopes = try statement.envelopes(fromField: XCTUnwrap(try record(statement.recordName).envelopes))
        let index = try XCTUnwrap(statement.envelopes.firstIndex { try $0.recipient == mac.admission })
        let opened = try envelopes[index].open(identity: mac.identity, purpose: .member, transcript: nil, libraryID: Mac.libraryID)
        return try opened.accept(statement, signerCard: signer.card).epochKeys.keys.sorted()
    }

    func epochsInUse(on mac: Mac) async throws -> [UInt32] { try await mac.pass.epochsInUse(in: mac.vault) }

    // MARK: Entries

    /// A Remove lists what this Mac applied of the target's, also where another version has replaced it since. A side of a
    /// conflict and a version whose name is taken are not listed, and are held with it.
    func testARemoveListsWhatThisMacApplied() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let applied = try c.version(Mac.id("applied"), [(c, 1)], content: Mac.content("SYNTHETIC-APPLIED"))
        let replaced = try c.version(Mac.id("replaced"), [(c, 2)], content: Mac.content("SYNTHETIC-REPLACED"))
        let side = try c.version(Mac.id("edit"), [(a, 1), (c, 3)], content: Mac.content("SYNTHETIC-EDIT", "synthetic-c"))
        let colliding = try c.version(Mac.id("colliding"), [(c, 4)], content: Mac.content("SYNTHETIC-APPLIED", "synthetic-other"))
        insert(try await a.item(Mac.id("edit"), [(a, 2)], "SYNTHETIC-EDIT", "synthetic-a"))
        for version in [applied, replaced] { insert(try await c.sealed(version)) }
        try await b.coordinator.refresh()
        for version in [side, colliding] { insert(try await c.sealed(version)) }
        insert(try await a.item(Mac.id("replaced"), [(c, 2), (a, 3)], "SYNTHETIC-REPLACED", "synthetic-a"))
        try await b.coordinator.refresh()
        XCTAssertEqual(try b.vault.syncConflicts().count, 1)
        XCTAssertEqual(try b.vault.syncCollisions().count, 1)
        let expected = ["SYNTHETIC-APPLIED = synthetic-value, ask", "SYNTHETIC-EDIT = synthetic-a, ask", "SYNTHETIC-REPLACED = synthetic-a, ask"]
        XCTAssertEqual(try b.credentials, expected)

        let removed = try await remove(c, by: b)
        guard case .remove(_, .lostOrOutOfControl, 2, let departed, .keep) = removed.body else { return XCTFail("another Remove") }
        XCTAssertEqual(departed.count, 2)
        XCTAssertEqual(Set(departed), [Self.departed(applied), Self.departed(replaced)])
        XCTAssertEqual(removed.envelopes.map(\.recipient), [try a.admission, try b.admission].sorted())
        XCTAssertEqual(try b.credentials, expected)
        XCTAssertEqual(try b.vault.syncConflicts().count, 0)
        XCTAssertEqual(Set(try b.vault.syncHolds().map(\.itemID)), [side.itemID, colliding.itemID])
    }

    /// Entries of 80 bytes fill the 8 MiB body: it is signed, sent and followed. The version that no longer fits is held
    /// everywhere, and the one that does counts where it arrives later.
    func testEntriesOverTheBodyLimitAreLeftOut() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], target = try c.admission, vault = b.vault
        let first = try c.version(Mac.id("!"), [(c, 1)], content: Mac.content("SYNTHETIC-FIRST"))
        let last = try c.version(Mac.id("~"), [(c, 2)], content: Mac.content("SYNTHETIC-LAST"))
        for version in [first, last] { insert(try await c.sealed(version)) }
        try await b.coordinator.refresh()
        let digest = Mac.digest("synthetic"), others = (0..<105_000).map { index in
            // Between the two.
            let item = Data("0".utf8) + Data(repeating: 0, count: 7) + withUnsafeBytes(of: UInt64(index).bigEndian) { Data($0) }
            return SyncStatement.DepartedVersion(writerAdmission: target, itemID: SyncID(rawValue: item)!, versionDigest: digest)
        }
        let removed = try await b.coordinator.append { pass in
            guard let draft = try pass.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .keep), in: vault),
                  case .remove(_, _, _, let departed, _) = draft.body else { return nil }
            XCTAssertEqual(departed.count, 2)
            return SyncChainDraft(body: draft.body.listing(others + departed), epochKeys: draft.epochKeys)
        }
        guard case .remove(_, _, _, let departed, _) = removed.body else { return XCTFail("another Remove") }
        XCTAssertEqual(departed.first, Self.departed(first))
        XCTAssertFalse(departed.contains(Self.departed(last)))
        XCTAssertEqual(departed.count, 104_857)
        for mac in [b, a] {
            try await mac.coordinator.refresh()
            let tip = try await mac.pass.chain.tip
            XCTAssertEqual(tip, removed, mac.name)
            XCTAssertEqual(try mac.vault.syncHolds().map(\.itemID), [last.itemID], mac.name)
            XCTAssertTrue(try mac.credentials.contains("SYNTHETIC-FIRST = synthetic-value, ask"), mac.name)
        }
    }

    /// D's version is held at its removal, on a branch that this Mac then gives up for one where D is a member still. An
    /// exclusion is final, so the Rotate for D's Leave there does not list it.
    func testAVersionHeldAtAnEarlierDepartureIsNotListed() async throws {
        let macs = try await library("A", "B", "C", "D"), a = macs[0], b = macs[1], c = macs[2], d = macs[3], item = Mac.id("item")
        insert(try await d.item(item, [(d, 1)], "SYNTHETIC-ONE"))
        try await c.coordinator.refresh()
        for name in ["B", "D"] { server.withhold(from: name) }
        try await a.remove(d.admission)
        try await c.coordinator.refresh()
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [item])
        server.ignoresChangeTags = true
        let added = try await b.add(try mac("E"))
        server.ignoresChangeTags = false
        server.release(to: "D")
        for mac in [c, d] {
            try await mac.coordinator.refresh()
            let branches = try await mac.coordinator.openForks.flatMap(\.branches)
            try await mac.coordinator.choose(try XCTUnwrap(branches.first { $0.child == added.digest }), using: .allow)
            try await mac.coordinator.refresh()
        }
        let leave = try await d.leave()
        try await c.coordinator.refresh()
        let tip = try await c.pass.chain.tip
        XCTAssertEqual(tip.body, .rotate(leaves: [leave.digest], newEpoch: 3, departed: [], recoveryKey: .keep))
        XCTAssertEqual(try c.vault.syncHolds().map(\.itemID), [item])
    }

    // MARK: Epochs

    /// An epoch is in use while an item is wrapped under it, while the last head of a member is, and while a member's is not
    /// here; a leaver's does not count. A new envelope holds those in use and the new one.
    func testAnEnvelopeHoldsTheEpochsInUse() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], item = Mac.id("item")
        let version = try a.version(item, [(a, 1)], content: Mac.content("SYNTHETIC-ONE"))
        insert(try await a.sealed(version))
        try await b.coordinator.refresh()
        try await a.rotate()
        for mac in [a, b, c] { try await mac.coordinator.refresh() }
        insert(try await c.head(epoch: 1))
        insert(try await a.head())
        insert(try await a.sealed(version, epoch: 2))
        try await b.coordinator.refresh()
        var inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2], "of B itself no head is here, and C's is under the first")
        insert(try await c.head())
        try await b.coordinator.refresh()
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2], "of B itself no head is here")
        insert(try await b.head())
        try await b.coordinator.refresh()
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [2])
        insert(try await c.head(epoch: 1))
        insert(try await a.sealed(version, epoch: 1))
        try await b.coordinator.refresh()
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2], "of C, and of the item")
        insert(try await a.sealed(version, epoch: 2))
        try await b.coordinator.refresh()
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2], "of C")

        try await c.leave()
        try await b.coordinator.refresh()
        let rotate = try await b.pass.chain.tip
        XCTAssertEqual(rotate.body, .rotate(leaves: [rotate.predecessor], newEpoch: 3, departed: [], recoveryKey: .keep))
        for mac in [a, b] { XCTAssertEqual(try epochs(for: mac, in: rotate, signedBy: b), [2, 3], mac.name) }
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [2, 3])
        // The Mac keeps the key of an epoch that is not in use until it is retired (T10c).
        let held = try await b.pass.keyring.epochKeys.keys.sorted()
        XCTAssertEqual(held, [1, 2, 3])

        // With a row that does not open nothing says which epochs it needs.
        _ = try b.damage(item)
        inUse = try await epochsInUse(on: b)
        XCTAssertEqual(inUse, [1, 2, 3])
        let removed = try await remove(a, by: b)
        XCTAssertEqual(try epochs(for: b, in: removed, signedBy: b), [1, 2, 3, 4])
    }

    /// A chain that never retires an epoch has more than an envelope holds. The members have the oldest from earlier ones.
    func testAnEnvelopeLeavesTheOldestEpochsOut() async throws {
        let macs = try await library("A", "B"), a = macs[0], b = macs[1], vault = a.vault
        // As many Rotates as it takes, signed without a coordinator, which would follow the chain anew for each.
        let pass = try await a.pass, signer = try a.admission, key = pass.keyring.membershipKey
        let recordKey = SyncKeys.membershipRecordKey(membershipKey: key, libraryID: Mac.libraryID)
        var state = pass.chain.state, keys = pass.keyring.epochKeys, tip = pass.chain.tip
        for epoch in UInt32(2)...254 {
            keys[epoch] = SymmetricKey(size: .bits256)
            let draft = SyncChainDraft(body: .rotate(leaves: [], newEpoch: epoch, departed: [], recoveryKey: .keep), epochKeys: keys)
            let signed = try await draft.signed(in: Mac.libraryID, after: state, as: signer, membershipKey: key, at: a.clock.now(),
                                                identity: SyncSigningIdentity(base: a.identity, grant: nil))
            tip = try SyncStatement(bytes: signed.statement)
            state = try state.appending(tip)
            insert(SyncFetchedRecord(type: .member, name: tip.recordName.text, formatVersion: 1, epoch: 0,
                                     body: try tip.sealed(membershipRecordKey: recordKey), envelopes: signed.envelopes, systemFields: Data()))
        }
        insert(SyncFetchedRecord(type: .member, name: SyncRecordName.tip.text, formatVersion: 1, epoch: 0,
                                 body: try tip.tip.sealed(membershipRecordKey: recordKey, libraryID: Mac.libraryID), systemFields: Data()))
        for epoch in [UInt32(255), 256] {
            let rotate = try await a.coordinator.append { try $0.draft(for: .rotate, in: vault) }
            XCTAssertEqual(rotate.body.newEpoch, epoch)
            let held = try epochs(for: b, in: rotate, signedBy: a)
            XCTAssertEqual(held, Array((epoch - 254)...epoch))
        }
        // Without a new epoch there is room for one more.
        let secret = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
        let set = try await a.coordinator.append(approvedBy: a.grant(.setRecoveryKey(secret.publicKeys))) {
            try $0.draft(for: .setRecoveryKey(secret), in: vault)
        }
        XCTAssertEqual(try epochs(for: secret, in: set, signedBy: a), Array(2...256))
        try await b.coordinator.refresh()
        let received = try await b.pass.keyring.epochKeys.keys.sorted()
        XCTAssertEqual(received, Array(1...256))
    }

    // MARK: The recovery key

    /// The key goes with the member that set it, and stays with an envelope of its own when another one leaves.
    func testTheRotateClearsTheKeyOfTheOneThatLeft() async throws {
        for setterLeaves in [true, false] {
            try await startOver()
            let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], setter = setterLeaves ? c : a
            let key = try SyncRecoveryKey(secret: Data(repeating: 5, count: 16), libraryID: Mac.libraryID)
            try await setter.coordinator.append(approvedBy: try await setter.grant(.setRecoveryKey(key.publicKeys))) { pass in
                SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
            }
            let leave = try await c.leave()
            try await b.coordinator.refresh()
            let tip = try await b.pass.chain.tip, state = try await b.pass.chain.state
            XCTAssertEqual(tip.body, .rotate(leaves: [leave.digest], newEpoch: 2, departed: [], recoveryKey: setterLeaves ? .clear : .keep))
            XCTAssertEqual(state.recoveryKey == nil, setterLeaves)
            XCTAssertEqual(tip.recoveryEnvelope == nil, setterLeaves)
        }
    }

    /// The epochs in the recovery envelope that `statement` issued.
    func epochs(for key: SyncRecoveryKey, in statement: SyncStatement, signedBy signer: Mac) throws -> [UInt32] {
        let name = SyncRecordName.recoveryEnvelope(try XCTUnwrap(statement.recoveryEnvelope))
        let opened = try SyncEnvelope(record: XCTUnwrap(try record(name).body), name: name).open(recoveryKey: key)
        return try opened.accept(statement, signerCard: signer.card).epochKeys.keys.sorted()
    }

    /// The first key brings one envelope, with the epochs in use, and no epoch. Whatever ends a key brings a new epoch, with
    /// an envelope for each member left and one for the key that comes next.
    func testWhatAChangeOfTheRecoveryKeyBrings() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2], vault = b.vault, target = try c.admission
        let keys = try (UInt8(1)...3).map { try SyncRecoveryKey(secret: Data(repeating: $0, count: 16), libraryID: Mac.libraryID) }
        // Epoch 1 is in use no more.
        try await a.rotate()
        for mac in macs {
            try await mac.coordinator.refresh()
            insert(try await mac.head())
        }
        try await b.coordinator.refresh()
        func append(_ rotation: SyncRotation, _ operation: SyncApprovedOperation) async throws -> SyncStatement {
            try await b.coordinator.append(approvedBy: b.grant(operation)) { try $0.draft(for: rotation, in: vault) }
        }
        let set = try await append(.setRecoveryKey(keys[0]), .setRecoveryKey(keys[0].publicKeys))
        XCTAssertEqual(set.body, .recovery(.set(keys[0].publicKeys)))
        XCTAssertEqual(set.envelopes, [])
        XCTAssertEqual(try epochs(for: keys[0], in: set, signedBy: b), [2])

        let replaced = try await append(.replaceRecoveryKey(set.digest, with: keys[1]), .replaceRecoveryKey(keys[1].publicKeys))
        XCTAssertEqual(replaced.body, .recovery(.replace(keys[1].publicKeys, newEpoch: 3)))
        for mac in macs { XCTAssertEqual(try epochs(for: mac, in: replaced, signedBy: b), [2, 3], mac.name) }
        XCTAssertEqual(try epochs(for: keys[1], in: replaced, signedBy: b), [2, 3])
        XCTAssertThrowsError(try epochs(for: keys[0], in: replaced, signedBy: b))

        let removed = try await append(.remove(target, exposure: .replacedOrReset, recoveryKey: .replace(keys[2])),
                                       .remove(target, .replacedOrReset, replacingRecoveryKeyWith: keys[2].publicKeys))
        XCTAssertEqual(removed.body, .remove(target: target, exposure: .replacedOrReset, newEpoch: 4, departed: [],
                                             recoveryKey: .replace(keys[2].publicKeys)))
        XCTAssertEqual(try removed.envelopes.map(\.recipient), [try a.admission, try b.admission].sorted())
        XCTAssertEqual(try epochs(for: keys[2], in: removed, signedBy: b), [2, 3, 4])

        let last = try await append(.removeRecoveryKey(removed.digest), .removeRecoveryKey)
        XCTAssertEqual(last.body, .recovery(.remove(newEpoch: 5)))
        XCTAssertEqual(last.envelopes.count, 2)
        XCTAssertNil(last.recoveryEnvelope)
        XCTAssertNil(last.recoveryAnchor)
    }

    /// Each attempt derives it from the chain as it is then, with an epoch key of its own, and nothing once the key that the
    /// person saw is no longer the one that is set.
    func testAChangeOfTheRecoveryKeyIsDerivedAnew() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], vault = a.vault, target = try macs[2].admission
        let key = try SyncRecoveryKey(secret: Data(repeating: 1, count: 16), libraryID: Mac.libraryID)
        let other = try SyncRecoveryKey(secret: Data(repeating: 2, count: 16), libraryID: Mac.libraryID)
        func draft(_ rotation: SyncRotation) async throws -> SyncChainDraft? { try await a.pass.draft(for: rotation, in: vault) }
        let elsewhere = Mac.digest("another statement")
        for rotation in [.replaceRecoveryKey(elsewhere, with: other), .removeRecoveryKey(elsewhere),
                         .remove(target, exposure: .replacedOrReset, recoveryKey: .replace(other))] as [SyncRotation] {
            let none = try await draft(rotation)
            XCTAssertNil(none, "no key is set")
        }
        let set = try await a.coordinator.append(approvedBy: a.grant(.setRecoveryKey(key.publicKeys))) {
            try $0.draft(for: .setRecoveryKey(key), in: vault)
        }
        for rotation in [.setRecoveryKey(other), .replaceRecoveryKey(elsewhere, with: other), .removeRecoveryKey(elsewhere)] as [SyncRotation] {
            let none = try await draft(rotation)
            XCTAssertNil(none, "another key is set")
        }
        let first = try await draft(.replaceRecoveryKey(set.digest, with: other)), second = try await draft(.replaceRecoveryKey(set.digest, with: other))
        XCTAssertEqual(first?.body, second?.body)
        XCTAssertNotNil(first?.epochKeys[2])
        XCTAssertNotEqual(first?.epochKeys[2], second?.epochKeys[2])
        try await a.rotate()
        let third = try await draft(.replaceRecoveryKey(set.digest, with: other))
        XCTAssertEqual(third?.body, .recovery(.replace(other.publicKeys, newEpoch: 3)))
        XCTAssertNotNil(third?.recoveryKey)
    }

    // MARK: No longer possible

    /// Nothing is signed for this Mac itself, for a Mac that is gone, or while a Leave is pending, with either key.
    func testARemoveThatDoesNotApplySignsNothing() async throws {
        let macs = try await library("A", "B", "C"), a = macs[0], b = macs[1], c = macs[2]
        let messages = SyncReadCount(), approvals = b.identity.approvals
        b.identity.onMessageSignature { _ = messages.next() }
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await remove(b, by: b) }
        // Keeps the Leave pending.
        try await c.leave(naming: c.signedHead())
        await assertThrows(SyncChainViolation.leavePending) { try await remove(a, by: b) }
        await assertThrows(SyncCoordinatorError.changeNoLongerApplies) { try await remove(c, by: b) }
        XCTAssertNil(try b.stored)
        XCTAssertEqual(statementCount, 4)
        XCTAssertEqual(messages.count, 0)
        XCTAssertEqual(b.identity.approvals, approvals)
    }
}
