import AskKeyDevices
import Foundation

/// A Remove that the person has confirmed (credential-sync spec → Membership statements → Appending): what they chose, and
/// what has become of it. It is kept from the authentication until its target is no member any more, or until they have read
/// why it was not removed, so that neither a quit nor another statement loses it.
package struct SyncRemovalOrder: Equatable, Sendable {
    package enum Phase: Codable, Equatable, Sendable {
        /// Each complete fetch goes on with it.
        case running
        /// It goes with the new recovery key, in the flow that shows that one, and nothing else goes on with it.
        case replacingKey
        /// Only the person can try again, with a new order.
        case failed(Failure)
        /// It is removed, but the new recovery key that was to come with it is not set.
        case removedWithoutNewKey(isKeySet: Bool)
    }

    package enum Failure: Codable, Equatable, Sendable {
        case forkOpen, needsNewerVersion
        case transport(SyncTransportError)
    }

    /// The target's admission: a Mac that comes back has another one.
    package let target: SyncDigest
    package let exposure: SyncStatement.Exposure
    /// The person chose to clear the recovery key that this statement had set. One set since stays.
    package let clears: SyncDigest?
    package var phase: Phase
    /// It was to replace the recovery key, and that is not possible any more.
    package var hasLostNewKey = false
    /// The last statement that was signed for it. No other Remove is sent again.
    package internal(set) var statement: SyncDigest?

    package init(target: SyncDigest, exposure: SyncStatement.Exposure, clears: SyncDigest? = nil, phase: Phase = .running) {
        (self.target, self.exposure, self.clears, self.phase) = (target, exposure, clears, phase)
    }
}

extension Vault {
    package func syncRemovalOrders() throws -> [SyncRemovalOrder] { try store.readSyncTables { try $0.removalOrders() } }

    /// Keeps what the person has just confirmed, before anything is done about it. It takes the place of an earlier one for the
    /// same Mac, but not of one that still runs.
    package func orderSyncRemoval(_ order: SyncRemovalOrder, binding: Data) throws {
        try requireManagementSession()
        try changeSyncRemovals(binding: binding) { orders in
            guard !orders.contains(where: { $0.target == order.target && $0.phase == .running }) else { return }
            orders.removeAll { $0.target == order.target }
            orders.append(order)
        }
    }

    /// It holds the gate's lock, as every write of a pass does, so that the library is not reopened over it.
    package func changeSyncRemovals(binding: Data, _ change: (inout [SyncRemovalOrder]) -> Void) throws {
        try deviceState.withLock {
            try writeSync(binding) { tables, _ in
                let stored = try tables.removalOrders()
                var orders = stored
                change(&orders)
                if orders != stored { try tables.saveRemovalOrders(orders) }
            }
        }
    }
}

extension SyncTables {
    /// A row that does not open, or that this reader does not know, orders nothing: nothing may go on by itself with it.
    fileprivate func removalOrders() throws -> [SyncRemovalOrder] {
        guard let stored = try ifReadable({ try state(.removals) }) ?? nil,
              let payload = try? PropertyListDecoder().decode(SyncRemovalsPayload.self, from: stored) else { return [] }
        return payload.orders.compactMap(\.order)
    }

    fileprivate func saveRemovalOrders(_ orders: [SyncRemovalOrder]) throws {
        guard !orders.isEmpty else { return try deleteState(.removals) }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try setState(.removals, encoder.encode(SyncRemovalsPayload(orders: orders.map(SyncRemovalsPayload.Order.init))))
    }

    /// Joins the transaction that stores `statement`, if that is a Remove which goes on without the person.
    func noteRemoval(_ statement: SyncStatement) throws {
        guard case .remove(let target, _, _, _, _) = statement.body, statement.body.recoveryKeysSet == nil else { return }
        var orders = try removalOrders()
        guard let index = orders.firstIndex(where: { $0.target == target && $0.phase == .running }) else { return }
        orders[index].statement = statement.digest
        try saveRemovalOrders(orders)
    }
}

private struct SyncRemovalsPayload: Codable {
    struct Order: Codable {
        let target: Data
        let exposure: UInt8
        let clears: Data?
        let phase: SyncRemovalOrder.Phase
        let hasLostNewKey: Bool
        let statement: Data?

        init(_ order: SyncRemovalOrder) {
            (target, exposure, clears) = (order.target.rawValue, order.exposure.rawValue, order.clears?.rawValue)
            (phase, hasLostNewKey, statement) = (order.phase, order.hasLostNewKey, order.statement?.rawValue)
        }

        var order: SyncRemovalOrder? {
            guard let target = SyncDigest(rawValue: target), let exposure = SyncStatement.Exposure(rawValue: exposure) else { return nil }
            var order = SyncRemovalOrder(target: target, exposure: exposure, clears: clears.flatMap(SyncDigest.init(rawValue:)), phase: phase)
            (order.hasLostNewKey, order.statement) = (hasLostNewKey, statement.flatMap(SyncDigest.init(rawValue:)))
            return order
        }
    }

    let orders: [Order]
}
