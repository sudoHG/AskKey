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
    let vector: SyncVersionVector

    /// Arrivals sharing a free name go to the lower record name in ASCII order, which differs
    /// from the item IDs' byte order.
    var recordName: String { SyncRecordName.item(itemID).text }

    /// The item and the name it claims, which every claim of one item for one name shares.
    var target: Target { Target(itemID: itemID, nameIndex: nameIndex) }

    struct Target: Hashable {
        let itemID: SyncID
        let nameIndex: Data
    }
}

/// Name ownership for one fetch, decided before any row is inserted (credential-sync spec →
/// Receiving, step 5). A claim whose name another credential holds is lost, unless that
/// credential's own item wins a claim to another name in this fetch, which frees it; among
/// claims sharing a free name, the lower record name wins, and a credential's own item keeps
/// the name it holds. Winners whose names others free apply after them, one transaction each;
/// renames that free each other's names form a cycle and apply in one transaction. A cycle
/// always can, so it is reserved first and wins its names over any claimant outside it.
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

    /// Plans `claims`. When one item claims more than once in a batch, its newest claim stands
    /// for it: the one whose vector dominates, else the later. The decision then holds for every
    /// claim: each claim of a losing item for the name it lost is lost too, and so is any claim
    /// to a name another item won, unless its own credential holds that name. Other claims are
    /// left to the check each apply makes.
    init(claims: [SyncNameClaim]) {
        var latest: [SyncID: SyncNameClaim] = [:]
        for claim in claims {
            if let known = latest[claim.itemID], known.vector.compare(claim.vector) == .dominates { continue }
            latest[claim.itemID] = claim
        }
        // Renames that free each other's names in a cycle can always apply, in one transaction: they are reserved
        // first, so a claimant outside the cycle with a lower record name for one of its names never holds all of
        // them (#457 Astra R1-4).
        let reserved = Self.cycles(in: Array(latest.values))
        var alive = Dictionary(uniqueKeysWithValues: latest.values.map { ($0.position, $0) })
        var after: [Int: Int] = [:]
        var changed = true
        while changed {
            changed = false
            after = [:]
            let byItem = Dictionary(uniqueKeysWithValues: alive.values.map { ($0.itemID, $0) })
            for (_, group) in Dictionary(grouping: alive.values, by: \.nameIndex) {
                let keeper = group.first { $0.holder == .own }
                let winner = keeper ?? group.first { reserved.contains($0.position) }
                    ?? group.min { $0.recordName < $1.recordName }!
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
        let losing = Set(latest.values.filter { alive[$0.position] == nil }.map(\.target))
        let owners = Dictionary(alive.values.map { ($0.nameIndex, $0.itemID) }, uniquingKeysWith: { first, _ in first })
        lost = Set(claims.filter { claim in
            if losing.contains(claim.target) { return true }
            guard claim.holder != .own, let owner = owners[claim.nameIndex] else { return false }
            return owner != claim.itemID
        }.map(\.position))
        self.after = after
    }

    /// The positions of claims that form rename cycles: each claims the name the next one's credential holds, and
    /// the last the first's.
    private static func cycles(in claims: [SyncNameClaim]) -> Set<Int> {
        let byItem = Dictionary(claims.map { ($0.itemID, $0) }, uniquingKeysWith: { first, _ in first })
        var reserved = Set<Int>()
        for start in claims where !reserved.contains(start.position) {
            var path = [start]
            var seen: Set<SyncID> = [start.itemID]
            while case .item(let holder) = path[path.count - 1].holder, let next = byItem[holder] {
                if next.itemID == start.itemID {
                    reserved.formUnion(path.map(\.position))
                    break
                }
                guard seen.insert(next.itemID).inserted else { break }
                path.append(next)
            }
        }
        return reserved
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
