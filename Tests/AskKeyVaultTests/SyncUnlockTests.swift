import AskKeyDevices
import Foundation
import os
import XCTest
@testable import AskKeyVault

/// Opening the library for management while credential sync writes to it: the copy that is verified first refuses a database
/// that changes meanwhile, and a refusal would end the management session and leave agent access paused. Synthetic values only.
final class SyncUnlockTests: XCTestCase {
    /// Runs `body` again and again on a thread of its own, with a short pause, as a sync that goes on.
    private final class Loop: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (count: 0, ends: false))
        private let done = DispatchSemaphore(value: 0)
        var count: Int { state.withLock { $0.count } }

        init(_ body: @escaping @Sendable (Int) throws -> Void) {
            Thread.detachNewThread { [state, done] in
                var turn = 0
                while !state.withLock({ $0.ends }) {
                    turn += 1
                    if (try? body(turn)) != nil { state.withLock { $0.count += 1 } }
                    usleep(100)
                }
                done.signal()
            }
        }

        /// Waits until `body` has succeeded again.
        func goesOn() -> Bool {
            let start = count, deadline = Date().addingTimeInterval(5)
            while count == start {
                guard Date() < deadline else { return false }
                usleep(100)
            }
            return true
        }

        func end() {
            state.withLock { $0.ends = true }
            done.wait()
        }
    }

    func testUnlocksSucceedWhileSyncWrites() throws {
        let libraryID = SyncID(rawValue: Data(repeating: 7, count: 16))!, account = "synthetic-account"
        let writes: [(String, @Sendable (Vault, Data, Int) throws -> Void)] = [
            ("a fetched page", { vault, binding, turn in
                try vault.stageSyncPage(SyncInboundPage(records: [SyncFetchedRecord(
                    type: .item, name: "synthetic-\(turn % 8)", formatVersion: 1, epoch: 1, body: Data(repeating: 1, count: 4_096),
                    systemFields: Data())]), binding: binding)
            }),
            ("the transport's state", { vault, binding, turn in
                try vault.saveSyncTransportState(Data("synthetic \(turn)".utf8), binding: binding)
            }),
            ("reserved counters", { vault, _, turn in try vault.saveSyncCounterMark(UInt64(turn)) })
        ]
        for (name, write) in writes {
            let library = try AgentAccessPolicyLibrary(), vault = library.vault
            defer { try? library.close() }
            try vault.beginManagementSession(using: .allow)
            let binding = try XCTUnwrap(vault.beginSyncBinding(libraryID: libraryID, userRecordName: account).id)
            vault.deviceAccess.finishRecheck(vault.deviceAccess.beginRecheck(), account: account) { true }
            let permit = SyncPermit(try vault.deviceAccess.permit(), libraryID: libraryID, userRecordName: account)
            // A reservation is the one write that no permit covers.
            let isCounter = name == "reserved counters"
            let writer = Loop { turn in
                if isCounter { try write(vault, binding, turn) } else { try permit.checked { try write(vault, binding, turn) } }
            }
            defer { writer.end() }
            for turn in 0..<30 {
                XCTAssertTrue(writer.goesOn(), name)
                // The App opens the library again whenever management is unlocked. Nothing can write while the vault itself is locked.
                if turn % 5 == 4 { vault.lock() }
                XCTAssertNoThrow(try vault.unlock(), "\(name), time \(turn)")
                XCTAssertFalse(try vault.agentAccessPolicyState().isPaused, name)
            }
            // One write may have met the end of the last connection. The next is over the new one.
            XCTAssertTrue(writer.goesOn(), name)
        }
    }

    func testAFoundingWritesUnderTheGatesLock() throws {
        let library = try AgentAccessPolicyLibrary(), vault = library.vault
        defer { try? library.close() }
        try vault.beginManagementSession(using: .allow)
        assertItHoldsTheGatesLock(vault, "a binding begins") {
            _ = try vault.beginSyncBinding(libraryID: .random(), userRecordName: "synthetic")
        }
        assertItHoldsTheGatesLock(vault, "a founding ends") { _ = try vault.endSyncFounding(Data()) }
    }
}

extension XCTestCase {
    /// `write` comes from outside a turn of sync, and waits all the same while the library is opened again.
    func assertItHoldsTheGatesLock(_ vault: Vault, _ name: String, file: StaticString = #filePath, line: UInt = #line,
                                   _ write: @escaping @Sendable () throws -> Void) {
        let hasBegun = DispatchSemaphore(value: 0), hasEnded = DispatchSemaphore(value: 0)
        vault.deviceAccess.serialized {
            Thread.detachNewThread {
                hasBegun.signal()
                try? write()
                hasEnded.signal()
            }
            hasBegun.wait()
            XCTAssertEqual(hasEnded.wait(timeout: .now() + 0.2), .timedOut, name, file: file, line: line)
        }
        XCTAssertEqual(hasEnded.wait(timeout: .now() + 10), .success, name, file: file, line: line)
    }
}
