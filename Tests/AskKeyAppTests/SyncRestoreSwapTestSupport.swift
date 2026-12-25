import AskKeyDevicesTestSupport
import AskKeyTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// R restores with the App's device services what the other Macs, with coordinators of their own, have in their library.
/// Synthetic values only.
@MainActor
class SyncRestoreSwapTestCase: SyncRestoreTestCase {
    static let replacing = "replace this Mac's credentials with the synced library"
    static let founding = "start a new synced library", deleting = "delete the synced library from iCloud"
    /// What R has before a restore.
    static let mine = ["SYNTHETIC-MINE = synthetic-mine, ask"]

    private(set) var app: SyncServicesMac!

    override func startOver() async throws {
        try await super.startOver()
        app = nil
    }

    /// R with the App, in no library, usually with a credential of its own.
    @discardableResult
    func openApp(empty: Bool = false) async throws -> SyncServicesMac {
        let mac = try mac("R")
        try mac.storeIdentity()
        if !empty { try create("SYNTHETIC-MINE", "synthetic-mine", on: mac) }
        app = services(on: mac)
        await app.launch()
        return app
    }

    /// On a Mac that is in no library.
    func create(_ name: String, _ value: String, on mac: Mac) throws {
        _ = try mac.vault.createTextCredential(.init(name: name, value: value), using: .allow)
    }

    func begin() throws -> SyncRestoreFlow {
        try app.devices.beginSyncRestore { $1 == 1 ? "(from \($0))" : "(from \($0) \($1))" }
    }

    /// Types the key that was written down, and has the library found.
    func find(in flow: SyncRestoreFlow) async {
        flow.key = written.groupedText
        await flow.find()
    }

    /// The person has seen what a restore would do.
    func previewed(_ flow: SyncRestoreFlow, file: StaticString = #filePath, line: UInt = #line) async throws -> SyncRestorePreview {
        await find(in: flow)
        guard case .library(let preview) = flow.phase else {
            XCTFail("\(flow.phase), \(String(describing: flow.failure))", file: file, line: line)
            throw CancellationError()
        }
        flow.showPreview()
        XCTAssertEqual(flow.phase, .preview(preview, hasChanged: false), file: file, line: line)
        return preview
    }

    func assertIsRestored(_ flow: SyncRestoreFlow, _ name: String = "", file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(flow.phase, .restored, "\(name), \(String(describing: flow.failure))", file: file, line: line)
        XCTAssertNil(flow.failure, name, file: file, line: line)
        XCTAssertEqual(flow.key, "", name, file: file, line: line)
        XCTAssertNil(app.devices.syncRestore, name, file: file, line: line)
        XCTAssertFalse(SessionPolicy.isIdleExpiryHeld, name, file: file, line: line)
    }

    /// R has what it had, is in no library, and nobody has founded one.
    func assertNothingIsReplaced(_ name: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertEqual(try app.mac.credentials, Self.mine, name, file: file, line: line)
        XCTAssertNil(try app.mac.vault.syncBinding(), name, file: file, line: line)
        XCTAssertEqual(server.libraries, [Mac.libraryID], name, file: file, line: line)
    }

    /// R has `credentials` and is the only member of a new library, which has all of them. Returns that one.
    @discardableResult
    func assertItIsFounded(with credentials: [String], _ name: String = "", line: UInt = #line) async throws -> SyncID {
        try await rest(app, "everything is uploaded: \(name)", made: app.log.count(.made), line: line)
        XCTAssertEqual(try app.mac.credentials, credentials, name, line: line)
        let binding = try XCTUnwrap(app.mac.vault.syncBinding(), name, line: line)
        let library = try XCTUnwrap(SyncID(rawValue: binding.libraryID), line: line)
        XCTAssertTrue(binding.isMember, name, line: line)
        XCTAssertNil(binding.founder, name, line: line)
        XCTAssertEqual(Set(server.libraries), [Mac.libraryID, library], "one new library: \(name)", line: line)
        let records = server.records(in: library).map(\.name)
        XCTAssertEqual(records.count { $0.hasPrefix("s_") }, 1, name, line: line)
        XCTAssertEqual(records.count { $0.hasPrefix("i_") }, credentials.count, name, line: line)
        let members = try app.mac.vault.syncMembers()
        XCTAssertEqual(members.libraryID, library, name, line: line)
        XCTAssertEqual(members.entries.map(\.admission), [try app.mac.admission], name, line: line)
        XCTAssertNil(app.sync.reader, name, line: line)
        return library
    }

    /// The person decides about the recovery key of the new library later.
    func declineRecoveryKey() throws {
        try app.mac.vault.endSyncRecoveryKeyOffer()
        app.sync.readStatusAgain()
    }

    // MARK: What comes between two steps

    enum Interruption: String, CaseIterable {
        case relaunch, account = "another account", gate = "a closed gate", lock = "locked management"

        /// What it makes of the flow; nil if that stays.
        var end: SyncRestoreFlow.End? {
            switch self {
            case .relaunch: .closed
            case .account: .accountChanged
            case .gate: nil
            case .lock: .managementSessionEnded
            }
        }
    }

    func interrupt(_ interruption: Interruption) async throws {
        switch interruption {
        case .relaunch: await app.quit()
        case .account:
            app.mac.backend.accountState = .available(userRecordName: "synthetic-other")
            app.mac.backend.signalAccountChange()
            try await until("the other account is verified") { app.sync.accountName == "synthetic-other" }
        case .gate:
            app.mac.vault.deviceAccess.invalidateAccount()
            app.devices.updateSync()
        case .lock:
            app.mac.vault.endManagementSession()
            await app.devices.managementSessionEnded()
        }
    }

    /// What it was is over, and the person is back.
    func goOn(after interruption: Interruption) async throws {
        switch interruption {
        case .relaunch:
            app.mac.vault.endManagementSession()
            try app.mac.vault.beginManagementSession(using: .allow)
            await app.launch()
        case .account:
            app.mac.backend.accountState = .available(userRecordName: Mac.account)
            await app.devices.accountMayHaveChanged()
            try await until("the account is back") { app.sync.accountName == Mac.account }
        case .gate:
            app.mac.openGate()
            app.devices.updateSync()
        case .lock: try app.mac.vault.beginManagementSession(using: .allow)
        }
    }
}
