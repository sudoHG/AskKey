@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyVault

/// The stored enrollment (credential-sync spec → Enrollment pairing → After kind 3). Synthetic values only.
final class SyncEnrollmentStorageTests: SyncOutboundTestCase {
    private func card() throws -> DeviceCard {
        try DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    private func result(_ libraryID: SyncID, deadline: Date = Date(timeIntervalSince1970: 1_800_086_400)) throws -> SyncEnrollmentResult {
        let joiner = try card(), transcript = SyncDigest(rawValue: Data((0..<32).map { _ in .random(in: 0...255) }))!
        return SyncEnrollmentResult(
            libraryID: libraryID, memberCard: try card(), memberDisplayName: "Studio Mac", joinerCard: joiner,
            joinerDisplayName: "Desk Mac", transcript: transcript,
            enrollmentTag: SyncEnrollmentDerivation.enrollmentTag(transcript: transcript), deadline: deadline,
            confirmation: SyncEnrollmentConfirmation(joinerID: joiner.deviceID, transcript: transcript,
                                                     signature: Data(count: HybridSignature.byteCount)),
            sealedConfirmation: nil)
    }

    private func enrollment(_ libraryID: SyncID, deadline: Date = Date(timeIntervalSince1970: 1_800_086_400)) throws -> SyncEnrollment {
        let result = try result(libraryID, deadline: deadline)
        return SyncEnrollment(result, state: .appending(.init(confirmation: result.confirmation.bytes, headID: .random())))
    }

    private func founder() throws -> SyncStatement.Member {
        SyncStatement.Member(card: try card(), headID: .random(), displayName: "Studio Mac")
    }

    private func assertRowRefused<T>(_ action: @autoclosure () throws -> T, _ message: String = "",
                                     file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), message, file: file, line: line) {
            XCTAssertEqual($0 as? SyncStorageError, .rowRefused(table: "sync_state"), message, file: file, line: line)
        }
    }

    private func assertChanged(_ action: @autoclosure () throws -> Void, _ message: String = "",
                               file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try action(), message, file: file, line: line) {
            XCTAssertTrue($0 is SyncEnrollmentChanged, message, file: file, line: line)
        }
    }

    /// A member with a binding as a founding or a join leaves it.
    private func makeMember() throws -> SyncPermissionLibrary {
        let library = try makeLibrary()
        _ = try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
        try library.bind([])
        return library
    }

    func testAMemberHasOneEnrollmentAtATime() throws {
        let library = try makeMember(), vault = library.vault, first = try enrollment(library.libraryID)
        XCTAssertNil(try vault.syncEnrollment())
        vault.endManagementSession()
        XCTAssertThrowsError(try vault.beginSyncEnrollment(first), "no session")
        try vault.beginManagementSession(using: .allow)
        assertRowRefused(try vault.beginSyncEnrollment(enrollment(.random())), "another library's")
        try vault.beginSyncEnrollment(first)
        XCTAssertEqual(try vault.syncEnrollment(), first)
        let second = try enrollment(library.libraryID)
        assertRowRefused(try vault.beginSyncEnrollment(second), "one stands")
        assertRowRefused(try vault.beginSyncEnrollment(first), "not even the same one")
        XCTAssertEqual(try vault.syncEnrollment(), first)

        // Only the enrollment that a caller means is changed and ended. A cancel changes nothing else of the state.
        guard case .appending(var closed) = first.state else { return XCTFail("the member's") }
        closed.isClosed = true
        assertChanged(try vault.updateSyncEnrollment(second.transcript, from: first.state, to: .appending(closed)))
        assertChanged(try vault.endSyncEnrollment(second.transcript, from: first.state))
        XCTAssertEqual(try vault.syncEnrollment(), first)
        // The state goes on without a session, and says nothing else.
        vault.endManagementSession()
        try vault.updateSyncEnrollment(first.transcript, from: first.state, to: .appending(closed))
        var expected = first
        expected.state = .appending(closed)
        XCTAssertEqual(try vault.syncEnrollment(), expected)
        // Of two that decided on the same state, the second finds another one.
        assertChanged(try vault.updateSyncEnrollment(first.transcript, from: first.state, to: first.state))
        assertChanged(try vault.endSyncEnrollment(first.transcript, from: first.state))
        XCTAssertEqual(try vault.syncEnrollment(), expected)
        try vault.endSyncEnrollment(first.transcript, from: expected.state)
        XCTAssertNil(try vault.syncEnrollment())
        XCTAssertNil(try library.store.readSyncTables { try $0.state(.enrollment) })
        for state in [first.state, expected.state] {
            assertChanged(try vault.updateSyncEnrollment(first.transcript, from: state, to: state), "an ended one does not come back")
            assertChanged(try vault.endSyncEnrollment(first.transcript, from: state))
        }
        try vault.beginManagementSession(using: .allow)
        try vault.beginSyncEnrollment(second)
        XCTAssertEqual(try vault.syncEnrollment(), second)
    }

    func testEveryChangeHoldsTheGatesLock() throws {
        let library = try makeMember(), vault = library.vault, enrollment = try enrollment(library.libraryID)
        assertItHoldsTheGatesLock(vault, "it begins") { try vault.beginSyncEnrollment(enrollment) }
        XCTAssertEqual(try vault.syncEnrollment(), enrollment)
        assertItHoldsTheGatesLock(vault, "it changes") {
            try vault.updateSyncEnrollment(enrollment.transcript, from: enrollment.state, to: enrollment.state)
        }
        assertItHoldsTheGatesLock(vault, "it ends") { try vault.endSyncEnrollment(enrollment.transcript, from: enrollment.state) }
        XCTAssertNil(try vault.syncEnrollment())
    }

    /// Whatever begins a binding begins its enrollment with it, and neither alone.
    func testABindingBeginsWithItsEnrollment() throws {
        let library = try makeLibrary(), vault = library.vault, libraryID = library.libraryID
        let own = try enrollment(libraryID), founder = try founder()
        assertRowRefused(try vault.beginSyncEnrollment(own), "without a binding")
        assertRowRefused(try vault.beginSyncBinding(libraryID: libraryID, userRecordName: "synthetic", enrollment: enrollment(.random())))
        XCTAssertNil(try vault.syncBinding(), "nor is the binding there")

        _ = try vault.beginSyncBinding(libraryID: libraryID, userRecordName: "synthetic", enrollment: own)
        XCTAssertEqual(try vault.syncEnrollment(), own)
        assertRowRefused(try vault.beginSyncEnrollment(enrollment(libraryID)), "no member yet")
        try vault.endSyncEnrollment(own.transcript, from: own.state)
        assertRowRefused(try vault.beginSyncEnrollment(own), "still no member")

        try library.store.writeSyncTables { try $0.endBinding(.left) }
        let founding = try vault.beginSyncFounding(libraryID: libraryID, as: founder, allowRemote: true, userRecordName: "synthetic",
                                                   enrollment: own)
        XCTAssertEqual(try vault.syncEnrollment(), own)
        XCTAssertTrue(try vault.endSyncFounding(XCTUnwrap(founding.id)))
        XCTAssertNil(try library.store.readSyncTables { try $0.state(.enrollment) }, "a founding that is given up takes it along")
        _ = try vault.beginSyncFounding(libraryID: libraryID, as: founder, allowRemote: true, userRecordName: "synthetic")
        XCTAssertNil(try vault.syncEnrollment(), "a founding without another Mac")
    }

    func testAnEnrollmentEndsWithItsBinding() throws {
        let library = try makeMember(), vault = library.vault, store = try library.store
        func stored() throws -> Data? { try store.readSyncTables { try $0.state(.enrollment) } }
        let first = try enrollment(library.libraryID)
        try vault.beginSyncEnrollment(first)
        let earlier = try XCTUnwrap(stored())
        try store.writeSyncTables { try $0.endBinding(.removed) }
        XCTAssertNil(try vault.syncEnrollment(), "the binding has ended")
        assertChanged(try vault.updateSyncEnrollment(first.transcript, from: first.state, to: first.state))
        _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
        XCTAssertNil(try stored(), "a new binding clears it")
        try store.writeSyncTables { try $0.setState(.enrollment, earlier) }
        XCTAssertNil(try vault.syncEnrollment(), "the same library joined again is another binding")
        try library.bind([])
        try vault.beginSyncEnrollment(enrollment(library.libraryID))
        XCTAssertNotNil(try vault.syncEnrollment(), "an earlier one is not in the way")
        try store.writeSyncTables { try $0.deleteIdentityState() }
        XCTAssertNil(try stored(), "a reset clears it")
    }

    /// Under these names and values an update finds an enrollment that this version stored.
    func testTheStoredEnrollmentKeepsItsNames() throws {
        let library = try makeMember(), vault = library.vault, store = try library.store
        let enrollment = try enrollment(library.libraryID)
        guard case .appending(let state) = enrollment.state else { return XCTFail("made so above") }
        try vault.beginSyncEnrollment(enrollment)
        let appending: [String: Any] = ["confirmation": state.confirmation, "headID": state.headID.rawValue, "isClosed": false]
        let plist: [String: Any] = [
            "version": 1, "binding": try XCTUnwrap(vault.syncBinding()?.id), "kind": "appending", "libraryID": library.libraryID.rawValue,
            "memberCard": enrollment.memberCard.bytes, "memberName": "Studio Mac", "joinerCard": enrollment.joinerCard.bytes,
            "joinerName": "Desk Mac", "transcript": enrollment.transcript.rawValue, "deadline": enrollment.deadline, "appending": appending,
        ]
        let stored = try XCTUnwrap(store.readSyncTables { try $0.state(.enrollment) })
        XCTAssertEqual(try PropertyListSerialization.propertyList(from: stored, format: nil) as? NSDictionary, plist as NSDictionary)
    }

    /// What does not open is refused, by whoever asks. It is not the same as none: under it, another enrollment would begin.
    func testAnEnrollmentThatDoesNotOpenIsNotNone() throws {
        let library = try makeMember(), vault = library.vault, store = try library.store
        let enrollment = try enrollment(library.libraryID), other = try self.enrollment(library.libraryID)
        try vault.beginSyncEnrollment(enrollment)
        let stored = try XCTUnwrap(store.readSyncTables { try $0.state(.enrollment) })
        let row = try XCTUnwrap(PropertyListSerialization.propertyList(from: stored, format: nil) as? [String: Any])
        func save(_ change: (inout [String: Any]) -> Void) throws {
            var row = row
            change(&row)
            let payload = try PropertyListSerialization.data(fromPropertyList: row, format: .binary, options: 0)
            try store.writeSyncTables { try $0.setState(.enrollment, payload) }
        }
        let changes: [(String, (inout [String: Any]) -> Void)] = [
            ("a later version, which may name everything else otherwise", { $0 = ["version": 2, "binding": $0["binding"]!] }),
            ("a later version that looks the same", { $0["version"] = 2 }),
            ("a state this version does not know", { $0["kind"] = "synthetic" }),
            ("a state without its content", { $0["appending"] = nil }),
            ("no version", { $0["version"] = nil }),
            ("no binding", { $0["binding"] = nil }),
            ("a card that does not open", { $0["joinerCard"] = Data([1]) }),
            ("a transcript of another length", { $0["transcript"] = Data([1]) }),
        ]
        for (name, change) in changes {
            try save(change)
            assertRowRefused(try vault.syncEnrollment(), name)
            assertRowRefused(try vault.beginSyncEnrollment(other), name)
            assertRowRefused(try vault.updateSyncEnrollment(enrollment.transcript, from: enrollment.state, to: enrollment.state), name)
            assertRowRefused(try vault.endSyncEnrollment(enrollment.transcript, from: enrollment.state), name)
        }
        try store.writeSyncTables { try $0.setState(.enrollment, Data("synthetic".utf8)) }
        assertRowRefused(try vault.syncEnrollment(), "no property list")
        try save { $0["binding"] = Data([1]) }
        XCTAssertNil(try vault.syncEnrollment(), "one of another binding says nothing about this one")

        try save { _ in }
        XCTAssertEqual(try vault.syncEnrollment(), enrollment)
        try store.writeSyncTables { try $0.setState(.binding, Data("synthetic".utf8)) }
        assertRowRefused(try vault.syncEnrollment(), "nobody can say whose it is")
    }

    func testTheLastHourAndTheDeadline() throws {
        let deadline = Date(timeIntervalSince1970: 1_800_086_400), enrollment = try enrollment(.random(), deadline: deadline)
        let hour: TimeInterval = 60 * 60
        XCTAssertFalse(enrollment.isInLastHour(at: deadline - hour - 1))
        XCTAssertTrue(enrollment.isInLastHour(at: deadline - hour))
        XCTAssertTrue(enrollment.isInLastHour(at: deadline + 1))
        XCTAssertFalse(enrollment.isPastDeadline(at: deadline - 1))
        XCTAssertTrue(enrollment.isPastDeadline(at: deadline))
        XCTAssertEqual(enrollment.enrollmentTag, SyncEnrollmentDerivation.enrollmentTag(transcript: enrollment.transcript))
    }

    // MARK: A joining Mac

    private static let since = Date(timeIntervalSince1970: 1_800_000_000)

    private func sealed() -> DeviceEnvelope {
        DeviceEnvelope(recordType: .quiet, recordName: "synthetic", sender: "synthetic B", recipient: "synthetic A",
                       kind: Int64(MessageKind.pairingConfirmation.rawValue), sentAt: Self.since, expiresAt: Self.since + 600,
                       body: Data("synthetic".utf8))
    }

    /// The states of a joining Mac, in the order in which a cancelled join takes them.
    private var joining: [(kind: String, SyncEnrollment.State)] {
        [("awaitingAdd", .awaitingAdd(.init(confirmation: sealed(), since: Self.since))),
         ("awaitingAdd", .awaitingAdd(.init(confirmation: nil, since: Self.since))),
         ("cancelled", .cancelled(consentEnds: Self.since + 86_400)),
         ("pendingMerge", .pendingMerge)]
    }

    /// A Mac that waits in this state. With `isAdded` its Add is on the chain here.
    private func makeJoiner(_ state: SyncEnrollment.State, isAdded: Bool = false) throws -> (SyncPermissionLibrary, SyncEnrollment) {
        let library = try makeLibrary(), waiting = SyncEnrollment(try result(library.libraryID), state: joining[0].1)
        _ = try library.vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic", enrollment: waiting)
        try library.store.writeSyncTables { tables in
            var binding = try XCTUnwrap(tables.binding())
            binding.admission = Data(count: 32)
            try tables.setState(.binding, binding.encoded())
        }
        if state != waiting.state { try library.vault.updateSyncEnrollment(waiting.transcript, from: waiting.state, to: state) }
        if !isAdded {
            try library.store.writeSyncTables { tables in
                var binding = try XCTUnwrap(tables.binding())
                binding.admission = nil
                try tables.setState(.binding, binding.encoded())
            }
        }
        var expected = waiting
        expected.state = state
        XCTAssertEqual(try library.vault.syncEnrollment(), expected)
        return (library, expected)
    }

    /// Under these names and values an update finds a join that this version stored.
    func testTheStoredJoinKeepsItsNames() throws {
        for (index, (kind, state)) in joining.enumerated() {
            let (library, enrollment) = try makeJoiner(state, isAdded: true)
            let stored = try XCTUnwrap(library.store.readSyncTables { try $0.state(.enrollment) })
            var plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: stored, format: nil) as? [String: Any])
            for name in ["version", "binding", "libraryID", "memberCard", "memberName", "joinerCard", "joinerName", "transcript", "deadline"] {
                XCTAssertNotNil(plist.removeValue(forKey: name), name)
            }
            XCTAssertEqual(plist.removeValue(forKey: "kind") as? String, kind)
            let envelope: [String: Any] = [
                "recordType": MessageRecordType.quiet.rawValue, "recordName": "synthetic", "sender": "synthetic B",
                "recipient": "synthetic A", "kind": 3, "sentAt": Self.since, "expiresAt": Self.since + 600, "body": Data("synthetic".utf8),
            ]
            let content: [[String: Any]] = [
                ["awaitingAdd": ["confirmation": envelope, "since": Self.since]], ["awaitingAdd": ["since": Self.since]],
                ["consentEnds": Self.since + 86_400], [:],
            ]
            XCTAssertEqual(plist as NSDictionary, content[index] as NSDictionary, kind)
            XCTAssertEqual(try library.vault.unfinishedSyncJoin(),
                           SyncUnfinishedJoin(enrollment: enrollment, userRecordName: "synthetic", isAdded: true))
            // Without its content the state is refused, never read as another one.
            for name in content[index].keys {
                var row = try XCTUnwrap(PropertyListSerialization.propertyList(from: stored, format: nil) as? [String: Any])
                row[name] = nil
                let damaged = try PropertyListSerialization.data(fromPropertyList: row, format: .binary, options: 0)
                try library.store.writeSyncTables { try $0.setState(.enrollment, damaged) }
                assertRowRefused(try library.vault.unfinishedSyncJoin(), name)
            }
        }
    }

    /// Only a Mac that joins has one to go on with: not a member that adds another Mac, not a founder, and not a Mac that has
    /// become a member.
    func testWhoseJoinIsUnfinished() throws {
        let member = try makeMember()
        XCTAssertNil(try member.vault.unfinishedSyncJoin())
        try member.vault.beginSyncEnrollment(enrollment(member.libraryID))
        XCTAssertNil(try member.vault.unfinishedSyncJoin())
        let founder = try makeLibrary()
        _ = try founder.vault.beginSyncFounding(libraryID: founder.libraryID, as: self.founder(), allowRemote: true,
                                                userRecordName: "synthetic", enrollment: enrollment(founder.libraryID))
        XCTAssertNil(try founder.vault.unfinishedSyncJoin())
        let (joiner, _) = try makeJoiner(.pendingMerge, isAdded: true)
        XCTAssertNotNil(try joiner.vault.unfinishedSyncJoin())
        try joiner.bind([])
        XCTAssertNil(try joiner.vault.unfinishedSyncJoin(), "it has merged")
    }

    /// Without an Add here nothing waits for a merge, and a state changes only from the one that is stored.
    func testAJoinChangesOnlyFromItsState() throws {
        for (_, state) in joining {
            for isAdded in [false, true] where isAdded || state != .pendingMerge {
                let (library, enrollment) = try makeJoiner(state, isAdded: isAdded), vault = library.vault
                for (_, other) in joining where other != state {
                    assertChanged(try vault.updateSyncEnrollment(enrollment.transcript, from: other, to: .cancelled(consentEnds: Self.since)))
                    assertChanged(try vault.endSyncEnrollment(enrollment.transcript, from: other, libraryIsGone: true))
                }
                XCTAssertEqual(try vault.syncEnrollment(), enrollment)
                guard state != .pendingMerge else { continue }
                if isAdded { try vault.updateSyncEnrollment(enrollment.transcript, from: state, to: .pendingMerge) } else {
                    assertChanged(try vault.updateSyncEnrollment(enrollment.transcript, from: state, to: .pendingMerge))
                }
            }
        }
    }

    /// A join ends with its binding and all that this Mac read of the library. An Add that is here keeps it, unless CloudKit
    /// has said that the library is gone, and what waits for a merge is never ended so.
    func testAJoinEndsWithItsBinding() throws {
        for (kind, state) in joining {
            for (isAdded, libraryIsGone) in [(false, false), (true, false), (true, true)] where isAdded || state != .pendingMerge {
                let name = "\(kind), added: \(isAdded), gone: \(libraryIsGone)"
                let (library, enrollment) = try makeJoiner(state, isAdded: isAdded), vault = library.vault, store = try library.store
                let end = { try vault.endSyncEnrollment(enrollment.transcript, from: state, libraryIsGone: libraryIsGone) }
                guard state != .pendingMerge, !isAdded || libraryIsGone else {
                    assertChanged(try end(), name)
                    XCTAssertEqual(try vault.syncEnrollment(), enrollment, name)
                    continue
                }
                try end()
                XCTAssertNil(try store.readSyncTables { try $0.state(.enrollment) }, name)
                let binding = try vault.syncBinding()
                if case .cancelled = state { XCTAssertNil(binding, name) } else {
                    XCTAssertEqual(binding?.state, .notAdded, name)
                    XCTAssertEqual(binding?.hasEnded, true, name)
                }
                // Only an end that the person did not choose is told, until they dismiss it.
                let isTold = binding != nil
                XCTAssertEqual(try vault.syncMembers().declinedBy, isTold ? enrollment.memberName : nil, name)
                XCTAssertEqual(try vault.syncMembers().isJoining, false, name)
                if isTold {
                    vault.endManagementSession()
                    XCTAssertThrowsError(try vault.dismissSyncNotice(.declined), name)
                    try vault.beginManagementSession(using: .allow)
                    XCTAssertEqual(try vault.syncMembers().declinedBy, enrollment.memberName, name)
                    try vault.dismissSyncNotice(.declined)
                    XCTAssertNil(try vault.syncMembers().declinedBy, name)
                    XCTAssertEqual(try vault.syncBinding()?.state, .notAdded, name)
                }
                // Another one can begin.
                _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
                XCTAssertEqual(try vault.syncMembers().isJoining, true, name)
            }
        }
    }

    /// What is told is about the last join alone.
    func testAnotherJoinForgetsWhoDidNotAddThisMac() throws {
        let (library, enrollment) = try makeJoiner(joining[0].1, isAdded: false), vault = library.vault
        try vault.endSyncEnrollment(enrollment.transcript, from: enrollment.state)
        XCTAssertEqual(try vault.syncMembers().declinedBy, enrollment.memberName)
        _ = try vault.beginSyncBinding(libraryID: library.libraryID, userRecordName: "synthetic")
        XCTAssertNil(try vault.syncMembers().declinedBy)
    }

    /// So does an identity reset, and with a founding too. What a member has read stays.
    func testAResetBeforeThisMacIsAMember() throws {
        let (joiner, _) = try makeJoiner(.pendingMerge, isAdded: true), founder = try makeLibrary(), member = try makeMember()
        _ = try founder.vault.beginSyncFounding(libraryID: founder.libraryID, as: self.founder(), allowRemote: true,
                                                userRecordName: "synthetic", enrollment: enrollment(founder.libraryID))
        for (library, count) in [(joiner, 0), (founder, 0), (member, 1)] {
            let vault = library.vault, store = try library.store, id = try XCTUnwrap(vault.syncBinding()?.id)
            try vault.stageSyncPage(.init(records: [], deletions: ["tip"]), binding: id)
            try store.writeSyncTables { try $0.deleteIdentityState() }
            XCTAssertEqual(try vault.syncBinding()?.state, .reset)
            XCTAssertNil(try store.readSyncTables { try $0.state(.enrollment) })
            XCTAssertEqual(try store.readSyncTables { try $0.rows(.inbound).count }, count)
        }
    }
}
