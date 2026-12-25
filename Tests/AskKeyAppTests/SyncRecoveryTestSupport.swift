import AskKeyDevicesTestSupport
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// The person at one Mac and its management window, as the flows for the recovery key use them.
@MainActor
final class SyncRecoveryPerson {
    let mac: SyncTestMac
    /// Nil while the Mac's own coordinator runs.
    private let services: SyncServicesMac?
    /// What the system authentication answers, and what happens while it is on screen.
    var answer = ManagementAuthenticationResult.authenticated(.allow)
    var whileAsked: @MainActor () async -> Void = {}
    private(set) var reasons: [String] = [], copied: [String] = []
    private(set) var activity = 0
    private(set) var flows: SyncRecoveryKeyFlows!
    /// Takes every key that is shown.
    private let write: (String) -> Void

    init(at mac: SyncTestMac, services: SyncServicesMac? = nil, writing write: @escaping (String) -> Void) {
        (self.mac, self.services, self.write) = (mac, services, write)
        openApp()
    }

    /// The App runs anew: what a flow had in memory is gone.
    func openApp() {
        let window = SyncRecoveryKeyFlows.Window(authenticate: { [weak self] reason, arguments in
            guard let self else { return .cancelled }
            reasons.append(reason)
            XCTAssertEqual(arguments, [])
            await whileAsked()
            return answer
        }, noteActivity: { [weak self] in self?.activity += 1 }, copy: { [weak self] in self?.copied.append($0) })
        flows = if let services {
            SyncRecoveryKeyFlows(services.sync, window: window)
        } else {
            SyncRecoveryKeyFlows(vault: mac.vault, window: window, coordinator: { [mac] in mac.coordinator },
                                 withCoordinator: { [mac] step in try await step(mac.coordinator) })
        }
    }

    func relaunch() async throws {
        try await mac.relaunch()
        openApp()
    }

    func begin(_ change: SyncRecoveryKeyChange) throws -> SyncRecoveryKeyFlow { try XCTUnwrap(flows.begin(change), "one is open") }

    func proceed(_ flow: SyncRecoveryKeyFlow) async {
        await flow.proceed()
        if let key = flow.recoveryKey { write(key) }
    }

    /// Types the last group of the key on screen.
    func confirm(_ flow: SyncRecoveryKeyFlow) async {
        flow.confirmation = String(flow.recoveryKey?.suffix(4) ?? "")
        await flow.confirm()
    }

    /// All of it, up to the end.
    func carryOut(_ change: SyncRecoveryKeyChange, file: StaticString = #filePath, line: UInt = #line) async throws {
        let flow = try begin(change)
        await proceed(flow)
        if case .setting = change.kind {
            XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))", file: file, line: line)
            await confirm(flow)
        }
        XCTAssertEqual(flow.phase, .ended(.done), "\(String(describing: flow.failure))", file: file, line: line)
    }

    /// Shows the key, and leaves it unsaved.
    func leaveUnsaved(_ change: SyncRecoveryKeyChange, file: StaticString = #filePath, line: UInt = #line) async throws {
        let flow = try begin(change)
        await proceed(flow)
        XCTAssertEqual(flow.phase, .showing, "\(String(describing: flow.failure))", file: file, line: line)
        flow.end()
    }

    // MARK: What there is to begin

    var creation: SyncRecoveryKeyChange { .create(in: mac.vault) }
    /// The key that this Mac shows now is the one that goes.
    var replacement: SyncRecoveryKeyChange { get async throws { .replace(try await key().statement, in: mac.vault) } }
    var removal: SyncRecoveryKeyChange { get async throws { .remove(try await key().statement, in: mac.vault) } }

    /// The Remove of `other` that replaces the key, without what `SyncRemoval` adds to it: it asks nothing of the chain
    /// beforehand, and does not go on without the key.
    func removal(of other: SyncTestMac) throws -> SyncRecoveryKeyChange {
        let vault = mac.vault, target = try other.admission
        return SyncRecoveryKeyChange(
            action: .replaceRecoveryKey,
            kind: .setting(operation: { .remove(target, .lostOrOutOfControl, replacingRecoveryKeyWith: $0) },
                           draft: { try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: .replace($1)), in: vault) }),
            check: { _ in })
    }

    /// The key that is set, as this Mac says it.
    func key(file: StaticString = #filePath, line: UInt = #line) async throws -> SyncRecoveryKeyStatus {
        let key = try await mac.status.recoveryKey
        return try XCTUnwrap(key, "no key is set", file: file, line: line)
    }
}

extension SyncTestMac {
    /// The current recovery envelope that this Mac keeps.
    var keptEnvelope: Data? { get throws { try vault.store.readSyncTables { try $0.state(.recoveryEnvelope) } } }
    /// The names of the staged rows of recovery envelopes.
    var stagedEnvelopes: [String] {
        get throws { try vault.syncStagedRows(binding: XCTUnwrap(vault.syncBinding()?.id)).map(\.name).filter { $0.hasPrefix("r_") } }
    }
    var stateKeys: Set<SyncStateKey> { get throws { try vault.store.readSyncTables { Set(SyncStateKey.allCases.filter($0.hasState)) } } }

    /// Hands a batch over that a request of this Mac's still held, whatever became of its flow.
    func arrive(_ batch: SyncOutboundBatch) async throws {
        let late = InMemorySyncTransport(server: server, device: name)
        let permit = SyncPermit(try vault.deviceAccess.permit(), libraryID: Self.libraryID, userRecordName: Self.account)
        let outcomes = await late.send(batch, permit: permit)
        for outcome in outcomes.values {
            guard case .saved = outcome else { return XCTFail("\(outcome)") }
        }
    }
}

private extension SyncTables {
    func hasState(_ key: SyncStateKey) -> Bool { (try? state(key)) != .some(nil) }
}

/// Macs that set, replace and remove the recovery key, and the one check of all of it.
@MainActor
class SyncRecoveryTestCase: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// The key that was shown last, on any Mac.
    var written: String?
    private var people: [String: SyncRecoveryPerson] = [:]

    override func startOver() async throws {
        (written, people) = (nil, [:])
        try await super.startOver()
    }

    func person(_ mac: Mac) -> SyncRecoveryPerson {
        if let person = people[mac.name] { return person }
        let person = SyncRecoveryPerson(at: mac) { [weak self] in self?.written = $0 }
        people[mac.name] = person
        return person
    }

    /// Removes `target`, without what `SyncRemoval` adds to it.
    @discardableResult
    func remove(_ target: Mac, by mac: Mac, recoveryKey: SyncRotation.RecoveryKey = .keep) async throws -> SyncStatement {
        let vault = mac.vault, target = try target.admission
        return try await mac.coordinator.append {
            try $0.draft(for: .remove(target, exposure: .lostOrOutOfControl, recoveryKey: recoveryKey), in: vault)
        }
    }

    /// The names of the recovery envelopes on the server.
    var envelopes: [String] { server.records(in: Mac.libraryID).map(\.name).filter { $0.hasPrefix("r_") } }

    /// The record of the envelope that `statement` issued.
    func envelope(of statement: SyncStatement) throws -> SyncFetchedRecord {
        try record(.recoveryEnvelope(XCTUnwrap(statement.recoveryEnvelope)))
    }

    /// What holds after every test here, for the Macs that are members, once all of them have synced: if a key is set and no
    /// Mac says that it is unsaved, the text shown last opens everything in the zone, and if none is set, no envelope that the
    /// path names is left there. `text` is another one that has to open it, where a choice at a fork has brought its key back.
    func assertRecovery(_ macs: [Mac], _ message: String = "", opening text: String? = nil, file: StaticString = #filePath,
                        line: UInt = #line) async throws {
        try await assertSame(macs, nil, message, file: file, line: line)
        let chain = try await macs[0].pass.chain, key = chain.state.recoveryKey
        let named = chain.path.compactMap(\.recoveryEnvelope).map { SyncRecordName.recoveryEnvelope($0).text }
        let expected = key == nil ? nil : named.last
        XCTAssertEqual(envelopes.filter(named.contains), [expected].compactMap { $0 }, message, file: file, line: line)
        var isUnsaved = false
        for mac in macs {
            let tip = try await mac.pass.chain.tip, said = try await mac.status.recoveryKey
            XCTAssertEqual(tip, chain.tip, "\(mac.name) \(message)", file: file, line: line)
            XCTAssertEqual(said?.statement, key?.statement, "\(mac.name) \(message)", file: file, line: line)
            XCTAssertEqual(said?.setter, key?.setter, "\(mac.name) \(message)", file: file, line: line)
            XCTAssertNotEqual(said?.isInCloud, false, "\(mac.name) \(message)", file: file, line: line)
            isUnsaved = isUnsaved || said?.isUnsaved == true
        }
        if key != nil, !isUnsaved {
            let text = try XCTUnwrap(text ?? written, message, file: file, line: line)
            try assertOpensEverything(text, upTo: chain.tip.digest, message, file: file, line: line)
        }
    }

    /// The newest envelope in the zone that `text` opens.
    func opened(by text: String) throws -> SyncOpenedEnvelope? {
        let key = try BackupRecoveryKey(parsing: text).syncKey(for: Mac.libraryID)
        return server.records(in: Mac.libraryID).compactMap { record -> SyncOpenedEnvelope? in
            guard let name = record.recordName, case .recoveryEnvelope = name, let body = record.body else { return nil }
            return try? SyncEnvelope(record: body, name: name).open(recoveryKey: key)
        }.max { $0.position < $1.position }
    }

    /// What a Mac with nothing but the text can read of the zone (credential-sync spec → Recovery key, rotation and restore →
    /// Restore), when it follows the chain up to `tip`: the envelope that the newest statement with one issued, and with it
    /// every statement and every item.
    private func assertOpensEverything(_ text: String, upTo tip: SyncDigest, _ message: String, file: StaticString, line: UInt) throws {
        let records = server.records(in: Mac.libraryID), key = try BackupRecoveryKey(parsing: text).syncKey(for: Mac.libraryID)
        let opened = try XCTUnwrap(opened(by: text), "opens no envelope \(message)", file: file, line: line)
        var statements: [SyncStatement] = []
        for record in records {
            guard let name = record.recordName, case .statement = name else { continue }
            guard case .current(let statement) = try SyncStatement.open(
                record: XCTUnwrap(record.body), name: name, libraryID: Mac.libraryID, formatVersion: record.formatVersion,
                epoch: record.epoch, enrollmentTag: record.enrollmentTag, membershipRecordKey: opened.membershipRecordKey) else {
                XCTFail("\(name) \(message)", file: file, line: line)
                continue
            }
            statements.append(statement)
        }
        let found = try XCTUnwrap(statements.first { $0.kind == .found })
        let chain = try SyncChain(statements: statements, found: found.digest, chosen: [tip], following: tip)
        let issuing = try XCTUnwrap(chain.path.last { $0.recoveryEnvelope != nil }, message, file: file, line: line)
        XCTAssertEqual(issuing.recoveryEnvelope, opened.envelopeDigest, message, file: file, line: line)
        let setting = try XCTUnwrap(chain.path.last { $0.body.recoveryKeysSet != nil })
        XCTAssertTrue(key.anchors(setting, foundDigest: found.digest), message, file: file, line: line)
        let keys = try opened.accept(issuing, signerCard: XCTUnwrap(chain.admitted[issuing.signer]?.body.admitted?.card)).epochKeys
        for record in records {
            guard let name = record.recordName, case .item = name else { continue }
            let epoch = UInt32(record.epoch), key = try XCTUnwrap(keys[epoch], "epoch \(epoch) \(message)", file: file, line: line)
            let version = try SyncItemVersion.open(
                record: XCTUnwrap(record.body), name: name, libraryID: Mac.libraryID, formatVersion: record.formatVersion,
                epoch: record.epoch, contentKey: SyncKeys.contentKey(epochKey: key, libraryID: Mac.libraryID, epoch: epoch))
            guard case .current = version else {
                XCTFail("\(name) \(message)", file: file, line: line)
                continue
            }
        }
    }
}
