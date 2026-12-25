import AskKeyDevicesTestSupport
import CryptoKit
import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

extension SyncTestMac {
    /// Its library as sync left it, without what sync knows about the chain and CloudKit.
    var keptRows: [String] {
        get throws {
            let tables = ["sync_records", "sync_outbound", "sync_held", "credential"]
            return try rows().filter { row in tables.contains { row.hasPrefix($0) } }
        }
    }

    /// Sets the library's recovery key, replaces it, or removes it.
    @discardableResult
    func changeKey(_ change: KeyChange, seed: UInt8 = 5) async throws -> SyncStatement {
        let key = try SyncRecoveryKey(secret: Data(repeating: seed, count: 16), libraryID: Self.libraryID)
        let operation: SyncApprovedOperation = switch change {
        case .set: .setRecoveryKey(key.publicKeys)
        case .replace: .replaceRecoveryKey(key.publicKeys)
        case .remove: .removeRecoveryKey
        }
        let grant = try await grant(operation)
        return try await coordinator.append(approvedBy: grant) { pass in
            let epoch = pass.chain.state.newestEpoch + 1
            let keys = pass.keyring.epochKeys.merging(change == .set ? [:] : [epoch: SymmetricKey(size: .bits256)]) { $1 }
            return switch change {
            case .set: SyncChainDraft(body: .recovery(.set(key.publicKeys)), epochKeys: keys, recoveryKey: key)
            case .replace: SyncChainDraft(body: .recovery(.replace(key.publicKeys, newEpoch: epoch)), epochKeys: keys, recoveryKey: key)
            case .remove: SyncChainDraft(body: .recovery(.remove(newEpoch: epoch)), epochKeys: keys)
            }
        }
    }

    enum KeyChange { case set, replace, remove }

    /// Removes another Mac as the App does, after the person has confirmed it.
    func remove(_ order: SyncRemovalOrder) async throws {
        try vault.orderSyncRemoval(order, binding: XCTUnwrap(vault.syncBinding()?.id))
        try await coordinator.remove(order.target)
    }
}

extension SyncServicesTestCase {
    /// A library that the first of these Macs founds, in which each has a credential of its own, and all have all of them.
    func synced(_ names: [String]) async throws -> [Mac] {
        let macs = try names.map { try mac($0) }
        for mac in macs { try mac.storeIdentity() }
        try await macs[0].found()
        for other in macs.dropFirst() {
            try await macs[0].add(other)
            try await other.join(addedBy: macs[0])
        }
        for mac in macs { try mac.create("SYNTHETIC-\(mac.name)") }
        try await assertSame(macs)
        return macs
    }

    /// The App's services on one of them, which have synced after a launch.
    func launch(on mac: Mac) async throws -> SyncServicesMac {
        let services = services(on: mac)
        await services.launch()
        try await rest(services, "it has synced")
        try await until("it says so") { services.status?.hasFetched == true }
        return services
    }

    /// The process ends, and with it the management session. The person opens the App again.
    func launchAgain(_ services: SyncServicesMac) async throws {
        await services.quit()
        services.mac.vault.endManagementSession()
        try services.mac.vault.beginManagementSession(using: .accepted)
        await services.launch()
    }

    /// The chain that a Mac's services follow, once they have read it.
    func chain(_ services: SyncServicesMac) async throws -> SyncChain {
        var chain: SyncChain?
        try await until("\(services.mac.name) follows a chain") {
            chain = await services.sync.running?.coordinator.pass?.chain
            return chain != nil
        }
        return try XCTUnwrap(chain)
    }

    /// The names of the statements on the server.
    var statements: Set<String> { Set(server.records(in: Mac.libraryID).map(\.name).filter { $0.hasPrefix("s_") }) }
}

extension SyncOutboundBatch {
    var hasStatement: Bool { saves.contains { if case .statement = $0.name { true } else { false } } }
    var hasHead: Bool { saves.contains { $0.name.recordType == .head } }
    var hasItem: Bool { saves.contains { $0.name.recordType == .item } }
}
