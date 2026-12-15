import AskKeyDevices
import Foundation

/// An arrival that would write its credential's content, and so claims the name it carries
/// (credential-sync spec → Receiving, step 5).
struct SyncNameClaim: Equatable {
    /// Who holds the claimed name here before the fetch applies: the name index covers recycled
    /// credentials.
    enum Holder: Equatable {
        /// No credential.
        case none
        /// The claim's own item's credential, which keeps its name.
        case own
        /// The credential bound to another item.
        case item(SyncID)
        /// A credential bound to no item, such as one that stays local.
        case unbound
    }

    /// The arrival's position in the batch.
    let position: Int
    let itemID: SyncID
    let nameIndex: Data
    let holder: Holder

    /// Arrivals sharing a free name go to the lower record name in ASCII order, which differs
    /// from the item IDs' byte order.
    var recordName: String { SyncRecordName.item(itemID).text }
}

/// Name ownership for one fetch, decided before any row is inserted (credential-sync spec →
/// Receiving, step 5). A claim whose name another credential holds is lost, unless that
/// credential's own item wins a claim to another name in this fetch, which frees it; among
/// claims sharing a free name, the lower record name wins, and a credential's own item keeps
/// the name it holds. Winners whose names others free apply after them, one transaction each;
/// renames that free each other's names form a cycle and apply in one transaction.
struct SyncNamePlan: Equatable {
    enum Step: Equatable {
        case one(Int)
        /// A rename cycle, by batch position.
        case cycle([Int])
    }

    /// Positions held as collisions.
    let lost: Set<Int>
    /// For each winning position whose name another winner's credential frees, that winner.
    let after: [Int: Int]

    /// Plans `claims`. When one item claims names more than once in a batch, its last claim
    /// stands for it and the earlier ones are left to the check each apply makes.
    init(claims: [SyncNameClaim]) {
        var latest: [SyncID: SyncNameClaim] = [:]
        for claim in claims { latest[claim.itemID] = claim }
        var alive = Dictionary(uniqueKeysWithValues: latest.values.map { ($0.position, $0) })
        var after: [Int: Int] = [:]
        var changed = true
        while changed {
            changed = false
            after = [:]
            let byItem = Dictionary(uniqueKeysWithValues: alive.values.map { ($0.itemID, $0) })
            for (_, group) in Dictionary(grouping: alive.values, by: \.nameIndex) {
                let keeper = group.first { $0.holder == .own }
                let winner = keeper ?? group.min { $0.recordName < $1.recordName }!
                var losers = group.filter { $0.position != winner.position }
                if keeper == nil {
                    switch winner.holder {
                    case .none, .own: break
                    case .unbound: losers.append(winner)
                    case .item(let holder):
                        if let freeing = byItem[holder] { after[winner.position] = freeing.position } else { losers.append(winner) }
                    }
                }
                for loser in losers {
                    alive[loser.position] = nil
                    changed = true
                }
            }
        }
        lost = Set(latest.values.map(\.position)).subtracting(alive.keys)
        self.after = after
    }

    /// The order of a batch of `count` arrivals: each in batch order, except that a winner
    /// comes after the winner that frees its name, and a cycle is one step.
    func steps(count: Int) -> [Step] {
        var scheduled = Set<Int>()
        var steps: [Step] = []
        for position in 0..<count where !scheduled.contains(position) {
            var path = [position]
            while let next = after[path[path.count - 1]], !scheduled.contains(next) {
                if let start = path.firstIndex(of: next) {
                    let cycle = path[start...].sorted()
                    steps.append(.cycle(cycle))
                    scheduled.formUnion(cycle)
                    path.removeSubrange(start...)
                    break
                }
                path.append(next)
            }
            for member in path.reversed() where scheduled.insert(member).inserted { steps.append(.one(member)) }
        }
        return steps
    }
}
