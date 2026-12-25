import AskKeyDevicesTestSupport
import CryptoKit
import os
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// Macs that share a library with a recovery key, and one more, R, in no library, that reads it with that key. Synthetic
/// values only.
@MainActor
class SyncRestoreTestCase: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// The key that the person wrote down.
    private(set) var written = BackupRecoveryKey.generate()
    private(set) var r: Mac!
    var reader: SyncRestoreReader!
    /// The deadline of each scan of R's.
    private let limits = OSAllocatedUnfairLock<[Duration]>(initialState: [])
    var scans: [Duration] { limits.withLock { $0 } }
    private let copies = OSAllocatedUnfairLock<[SyncFetchedRecord]>(initialState: [])
    /// Other copies of what the server has, which every scan of R's returns first.
    var firstCopies: [SyncFetchedRecord] {
        get { copies.withLock { $0 } }
        set { copies.withLock { $0 = newValue } }
    }

    override func startOver() async throws {
        await reader?.stop()
        (reader, r, written) = (nil, nil, .generate())
        limits.withLock { $0 = [] }
        firstCopies = []
        try await super.startOver()
    }

    var key: SyncRecoveryKey { get throws { try written.syncKey(for: Mac.libraryID) } }

    /// A library of these Macs, in which the first has set the key.
    @discardableResult
    func restorable(_ names: String...) async throws -> [Mac] {
        let macs = try names.map { try mac($0) }
        try await macs[0].found()
        for other in macs.dropFirst() {
            try await macs[0].add(other)
            try await other.join(addedBy: macs[0])
        }
        try await set(on: macs[0])
        for mac in macs { try await mac.coordinator.refresh() }
        return macs
    }

    // MARK: Statements

    @discardableResult
    func set(on mac: Mac, _ text: BackupRecoveryKey? = nil) async throws -> SyncStatement {
        let key = try (text ?? written).syncKey(for: Mac.libraryID)
        return try await mac.coordinator.append(approvedBy: try await mac.grant(.setRecoveryKey(key.publicKeys))) { pass in
            SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: pass.keyring.epochKeys, recoveryKey: key)
        }
    }

    /// Sets another one than the person has.
    @discardableResult
    func replace(on mac: Mac) async throws -> SyncStatement {
        let key = try BackupRecoveryKey.generate().syncKey(for: Mac.libraryID)
        return try await mac.coordinator.append(approvedBy: try await mac.grant(.replaceRecoveryKey(key.publicKeys))) { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .recovery(.replace(key.publicKeys, newEpoch: epoch)), epochKeys: Self.keys(pass, adding: epoch),
                                  recoveryKey: key)
        }
    }

    @discardableResult
    func removeKey(on mac: Mac) async throws -> SyncStatement {
        try await mac.coordinator.append(approvedBy: try await mac.grant(.removeRecoveryKey)) { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .recovery(.remove(newEpoch: epoch)), epochKeys: Self.keys(pass, adding: epoch))
        }
    }

    /// Removes `target` and sets the key in its place, as after the loss of a Mac.
    @discardableResult
    func remove(_ target: Mac, by mac: Mac) async throws -> SyncStatement {
        let key = try key, admission = try target.admission
        let grant = try await mac.grant(.remove(admission, .lostOrOutOfControl, replacingRecoveryKeyWith: key.publicKeys))
        return try await mac.coordinator.append(approvedBy: grant) { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            return SyncChainDraft(body: .remove(target: admission, exposure: .lostOrOutOfControl, newEpoch: epoch, departed: [],
                                                recoveryKey: .replace(key.publicKeys)),
                                  epochKeys: Self.keys(pass, adding: epoch), recoveryKey: key)
        }
    }

    private nonisolated static func keys(_ pass: SyncChainPass, adding epoch: UInt32) -> [UInt32: SymmetricKey] {
        pass.keyring.epochKeys.merging([epoch: SymmetricKey(size: .bits256)]) { $1 }
    }

    /// Both statements reach the server though each names the same predecessor.
    @discardableResult
    func fork(_ mac: Mac, _ first: @escaping @MainActor () async throws -> SyncStatement,
              _ second: () async throws -> SyncStatement) async throws -> (SyncStatement, SyncStatement) {
        server.ignoresChangeTags = true
        defer { server.ignoresChangeTags = false }
        let hold = mac.transport.holdNext(.send, at: .request)
        let task = Task { try await first() }
        await hold.reached()
        let other = try await second()
        await hold.release()
        return (try await task.value, other)
    }

    /// A statement that no coordinator made, as whoever has the membership key of `mac` can save it.
    func record(_ statement: SyncStatement, of mac: Mac) async throws -> SyncFetchedRecord {
        let key = SyncKeys.membershipRecordKey(membershipKey: try await mac.pass.keyring.membershipKey, libraryID: Mac.libraryID)
        return SyncFetchedRecord(type: .member, name: statement.recordName.text, formatVersion: 1, epoch: 0,
                                 body: try statement.sealed(membershipRecordKey: key), systemFields: Data())
    }

    /// An envelope to the key that no statement issued, with these library keys.
    func forgedEnvelope(membershipKey: SymmetricKey = SymmetricKey(size: .bits256), epochs: [UInt32] = [1]) throws -> SyncFetchedRecord {
        let keys = try SyncLibraryKeys(membershipKey: membershipKey,
                                       epochKeys: Dictionary(uniqueKeysWithValues: epochs.map { ($0, SymmetricKey(size: .bits256)) }))
        let envelope = try SyncEnvelope.seal(keys, position: 3, predecessor: Mac.digest("any"), libraryID: Mac.libraryID,
                                             to: .recovery(key.publicKeys))
        return SyncFetchedRecord(type: .member, name: envelope.recoveryRecordName.text, formatVersion: 1, epoch: 0, body: envelope.bytes,
                                 systemFields: Data())
    }

    // MARK: The restoring Mac

    /// R, or `mac` in its place, with a reader.
    func restore(as mac: Mac? = nil, ownDevice: DeviceID? = nil) async throws {
        await reader?.stop()
        await mac?.coordinator?.stop()
        r = if let mac { mac } else { try self.mac("R") }
        try await openReader(ownDevice: ownDevice)
    }

    /// A new reader, as after a relaunch of the App.
    func openReader(ownDevice: DeviceID? = nil) async throws {
        await reader?.stop()
        let make = r.backend.syncTransport!
        r.backend.syncTransport = { [limits, copies] state in
            XCTAssertNil(state)
            return SyncObservedReads(base: make(state), starting: { limit in limits.withLock { $0.append(limit) } }, handing: { sink in
                let first = copies.withLock { $0 }
                guard !first.isEmpty else { return }
                do { try sink.stage(SyncInboundPage(records: first)) } catch { XCTFail("\(error)") }
            })
        }
        defer { r.backend.syncTransport = make }
        reader = try XCTUnwrap(SyncRestoreReader(vault: r.vault, backend: r.backend, userRecordName: Mac.account,
                                                 ownDevice: ownDevice ?? r.card.deviceID))
    }

    /// What the person sees after typing the key.
    func find(_ text: String? = nil) async throws -> SyncRestoreAnswer {
        if reader == nil { try await restore() }
        return try await reader.find(text ?? written.groupedText)
    }

    func preview(file: StaticString = #filePath, line: UInt = #line) async throws -> SyncRestorePreview {
        try preview(try await find(), file: file, line: line)
    }

    func preview(_ answer: SyncRestoreAnswer, file: StaticString = #filePath, line: UInt = #line) throws -> SyncRestorePreview {
        guard case .preview(let preview, _) = answer else {
            XCTFail("\(answer)", file: file, line: line)
            throw CancellationError()
        }
        return preview
    }

    func openFork(_ answer: SyncRestoreAnswer, file: StaticString = #filePath, line: UInt = #line) throws -> SyncOpenFork {
        guard case .fork(let fork) = answer else {
            XCTFail("\(answer)", file: file, line: line)
            throw CancellationError()
        }
        return fork
    }

    /// The person picks the side that starts with `statement`.
    func choose(_ statement: SyncStatement, of answer: SyncRestoreAnswer, file: StaticString = #filePath,
                line: UInt = #line) async throws -> SyncRestoreAnswer {
        let fork = try openFork(answer, file: file, line: line)
        return try await reader.choose(try XCTUnwrap(fork.branches.first { $0.child == statement.digest }, file: file, line: line))
    }

    /// `missing` and `needsUpdate` of what the server has now.
    func assertLacks(_ missing: Int, needsUpdate: Int = 0, credentials: Int? = nil, conflicts: Int? = nil, _ message: String = "",
                     file: StaticString = #filePath, line: UInt = #line) async throws {
        let preview = try await preview(file: file, line: line)
        XCTAssertEqual(preview.missing, missing, "missing \(message)", file: file, line: line)
        XCTAssertEqual(preview.needsUpdate, needsUpdate, "needs an update \(message)", file: file, line: line)
        if let credentials { XCTAssertEqual(preview.credentials, credentials, "credentials \(message)", file: file, line: line) }
        if let conflicts { XCTAssertEqual(preview.openConflicts, conflicts, "conflicts \(message)", file: file, line: line) }
    }
}
