import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// What a member's last head says that this Mac's chain does not (credential-sync spec → Freeze and branch choice,
/// Triggers). `SyncFreeze` decides when it freezes the Mac.
enum SyncHeadEvidence: Hashable, Sendable {
    /// Another statement at a position this Mac has.
    case differs
    /// A position beyond this Mac's. It counts only once a complete fetch cannot reach it.
    case ahead
    /// The head's record names an epoch beyond this Mac's, or one that a statement kept from it, so it does not open:
    /// the server's word alone, but also all that a Mac sees whose removal is withheld.
    case unopened
}

extension SyncChain {
    /// The path ends at a fork this Mac follows neither child of.
    var stopsAtFork: Bool { forks.last?.predecessor == tip.digest }

    /// Nil when the claim fits this chain, or comes from a branch this Mac rejected.
    func evidence(in claim: SyncHeadClaim) -> SyncHeadEvidence? {
        guard let digest = SyncDigest(rawValue: claim.digest), branch(of: digest) != .rejected else { return nil }
        guard let own = statement(at: claim.position) else { return .ahead }
        return own.digest == digest ? nil : .differs
    }
}

/// The statements that this Mac never follows. Those that wait for good are never stored, so what a window finds out
/// about them is kept for the ones after it, whose statements may only link to them.
struct SyncRejectedStatements: Sendable {
    /// A second Found and what follows it.
    private var foreign = Set<SyncDigest>()
    /// The waiting ones on a branch this Mac rejected.
    private var waiting = Set<SyncDigest>()
    /// By admission, the epochs that a statement on a rejected branch gave to it.
    private var epochs = [SyncDigest: Set<UInt32>]()

    /// Takes in the statements of one window, and returns whether one of those that wait could still join the chain.
    mutating func add(_ statements: [SyncStatement], waiting unlinked: [SyncStatement], on chain: SyncChain) -> Bool {
        var mayStillJoin = false
        for statement in unlinked.sorted(by: { $0.position < $1.position }) {
            if statement.kind == .found || foreign.contains(statement.predecessor) {
                foreign.insert(statement.digest)
            } else if waiting.contains(statement.predecessor) || chain.branch(of: statement.digest) == .rejected {
                waiting.insert(statement.digest)
            } else {
                mayStillJoin = true
            }
        }
        let followed = Set(chain.path.map(\.digest))
        for statement in statements where !followed.contains(statement.digest) {
            guard let epoch = statement.body.newEpoch, contains(statement.digest, on: chain) else { continue }
            for envelope in statement.envelopes { epochs[envelope.recipient, default: []].insert(epoch) }
        }
        return mayStillJoin
    }

    func contains(_ digest: SyncDigest, on chain: SyncChain) -> Bool {
        waiting.contains(digest) || chain.branch(of: digest) == .rejected
    }

    /// Whether a member that writes under this epoch does so because it follows a branch this Mac rejected. Nothing
    /// below such a branch is verified, so a Mac that was removed could have written the statement, but only the
    /// server could use that to hide the next epoch of this Mac's own branch.
    func gave(_ epoch: Int64, to member: SyncDigest) -> Bool {
        UInt32(exactly: epoch).flatMap { epochs[member]?.contains($0) } == true
    }
}

extension SyncChainPass {
    /// The last verified head of each member, and what it says against the chain. Staged heads are read one at a time,
    /// and only those whose ID the chain assigned to somebody: a flood under other names is never loaded. They stay for
    /// the head pass, which reads their version lists and lets them go; what they say outlives them in `sync_heads`.
    ///
    /// A copy under an epoch beyond this Mac's, or under one that a statement of the chain brought without the envelope
    /// for this Mac, says that there is more, until a copy newer than the last head read opens after all. That the chain
    /// has reached the epoch does not end it: an epoch is only a number, and a Mac whose removal is withheld could rotate
    /// to the same one. The statement that explains the head brings the key that opens it, in the same pass, since it is
    /// still staged. Each copy takes the place of the one before, whose row goes, so that a pass which reads the stage
    /// again does not find what was over already. Only a copy that could be such a head counts: not one without a body,
    /// in a newer format, or under an epoch that no chain reaches.
    static func readHeads(_ rows: SyncChainRows, load: Load, chain: SyncChain, rejected: SyncRejectedStatements, keyring: SyncKeyring,
                          missing: Set<SyncDigest>, own: SyncDigest, device: DeviceID,
                          storing update: inout SyncChainUpdate) throws -> [SyncDigest: SyncHeadEvidence] {
        let known = Dictionary(uniqueKeysWithValues: chain.state.admissions.map { (SyncRecordName.head($0.member.headID).text, $0) })
        let others = Set(chain.state.members.map(\.digest)).subtracting([own]), newest = chain.state.newestEpoch
        let lacking = Set(chain.path.filter { missing.contains($0.digest) }.compactMap(\.body.newEpoch)).subtracting(keyring.epochKeys.keys)
        var heads = rows.heads.filter { others.contains($0.key) }, seen: UInt64 = 0, beyond = [SyncDigest: Int64]()
        for row in rows.staged {
            guard let member = known[row.name] else { continue }
            try autoreleasepool {
                guard let record = try readable(row, load)?.record, let name = record.recordName, let body = record.body,
                      record.formatVersion == Int64(SyncLabel.formatVersion), let epoch = UInt32(exactly: record.epoch) else { return }
                if epoch > newest || lacking.contains(epoch), others.contains(member.digest) {
                    heads[member.digest, default: .init()].unopened = record.epoch
                    if let earlier = beyond.updateValue(row.sequence, forKey: member.digest) { update.processed.append(earlier) }
                }
                guard let key = keyring.epochKeys[epoch],
                      case .current(let head)? = try? SyncHead.open(
                          record: body, name: name, libraryID: chain.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                          contentKey: SyncKeys.contentKey(epochKey: key, libraryID: chain.libraryID, epoch: epoch)) else { return }
                if head.memberDevice == device { seen = max(seen, SyncCounterSource.floor(head.counter)) }
                for version in head.versions { seen = max(seen, SyncCounterSource.floor(version.vector.counter(for: device))) }
                // One on a rejected branch is never read, so a replay of it would look new each time.
                guard others.contains(member.digest), head.memberAdmission == member.digest,
                      !rejected.contains(head.chainDigest, on: chain),
                      head.counter > heads[member.digest]?.claim?.counter ?? 0, head.hasValidSignature(from: member.card) else { return }
                var read = heads[member.digest] ?? .init()
                (read.claim, read.unopened) = (SyncHeadClaim(head), nil)
                heads[member.digest] = read
                if let earlier = beyond.removeValue(forKey: member.digest) { update.processed.append(earlier) }
            }
        }
        for (member, head) in heads where head.unopened.map({ rejected.gave($0, to: member) }) == true { heads[member]?.unopened = nil }
        update.heads = heads.filter { $0.value != rows.heads[$0.key] ?? .init() }
        // This Mac's Add names a counter that its next head must reach.
        for statement in chain.path where statement.signer == own {
            if case .add(_, _, let counter) = statement.body { seen = max(seen, SyncCounterSource.floor(counter)) }
        }
        update.ownCounter = seen
        return heads.reduce(into: [:]) { evidence, entry in
            let (member, head) = entry
            if let claim = head.claim, let says = chain.evidence(in: claim),
               SyncDigest(rawValue: claim.digest).map({ rejected.contains($0, on: chain) }) != true {
                evidence[member] = says
            } else if head.unopened != nil {
                evidence[member] = .unopened
            }
        }
    }
}
