import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The library keys this Mac holds: the membership key, which never changes, and every epoch key that
/// an accepted envelope released.
struct SyncKeyring: Sendable {
    let membershipKey: SymmetricKey
    private(set) var epochKeys: [UInt32: SymmetricKey]

    init(_ keys: SyncLibraryKeys) { (membershipKey, epochKeys) = (keys.membershipKey, keys.epochKeys) }

    /// False for keys with another membership key, which no envelope of this library holds.
    mutating func add(_ keys: SyncLibraryKeys) -> Bool {
        guard keys.membershipKey == membershipKey else { return false }
        epochKeys.merge(keys.epochKeys) { kept, _ in kept }
        return true
    }
}

/// What a member's last head says that this Mac's chain does not (credential-sync spec → Freeze and
/// branch choice, Triggers). T9c decides when it freezes the Mac.
enum SyncHeadEvidence: Hashable, Sendable {
    /// Another statement at a position this Mac has.
    case differs
    /// A position beyond this Mac's. It counts only once a complete fetch cannot reach it.
    case ahead
    /// The head's record names an epoch beyond this Mac's, so it does not open: the server's word alone,
    /// but also all that a Mac sees whose removal is withheld.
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

/// One pass over everything stored and staged about the chain (credential-sync spec → Receiving, steps 2
/// and 3): what this Mac now follows, and the update that makes it so. It reads and writes nothing itself,
/// so a crash before the update leaves the same pass to be made again.
struct SyncChainPass: Sendable {
    let chain: SyncChain
    let keyring: SyncKeyring
    /// By admission: what the other members' last heads say against this chain.
    let evidence: [SyncDigest: SyncHeadEvidence]
    /// A statement in a format this version cannot read: the chain may go on past its end.
    let needsNewerVersion: Bool
    /// Statements on the path that owe this Mac an envelope it has not received or could not accept, so
    /// it lacks an epoch key.
    let missingEnvelopes: Set<SyncDigest>
    /// This Mac's envelopes as opened, by digest, so that the next pass need not use its keys again.
    private let opened: [SyncDigest: SyncOpenedEnvelope]
    var update: SyncChainUpdate

    /// `admission` is this Mac's own. `arriving` is a record that is not staged: an own statement the server
    /// just took, or has under its name. One that does not open does not count. `own` is the envelope of this
    /// Mac's Found or Add while it is not stored yet.
    init(_ rows: SyncChainRows, admission: SyncDigest, arriving: SyncFetchedRecord? = nil, opening own: SyncOwnEnvelope? = nil,
         after last: SyncChainPass? = nil, identity: any DeviceIdentity) throws {
        guard let libraryID = SyncID(rawValue: rows.binding.libraryID) else { throw SyncRecordError.malformed }
        let held = rows.envelopes + [own].compactMap { $0 }
        let opened = try held.map { own in
            let envelope = try SyncEnvelope(bytes: own.bytes)
            return try last?.opened[envelope.digest]
                ?? envelope.open(identity: identity, purpose: .member, transcript: own.transcript.flatMap(SyncDigest.init(rawValue:)),
                                 libraryID: libraryID)
        }
        guard let recordKey = opened.first?.membershipRecordKey else { throw SyncRecordError.doesNotOpen }
        func open(_ record: SyncFetchedRecord) throws -> SyncOpened<SyncStatement> {
            guard let name = record.recordName else { throw SyncRecordError.malformed }
            return try SyncStatement.open(record: record.body ?? Data(), name: name, libraryID: libraryID, formatVersion: record.formatVersion,
                                          epoch: record.epoch, enrollmentTag: record.enrollmentTag, membershipRecordKey: recordKey)
        }

        // Every readable copy of each statement, with the row that carried it.
        var copies = [(statement: SyncStatement, record: SyncFetchedRecord, sequence: Int64?)]()
        var processed = [Int64](), setAside = [SyncSetAsideRecord](), newer = false
        for row in rows.staged where row.name.hasPrefix("s_") || row.name == SyncRecordName.tip.text {
            // A deletion never forgets a statement, and the tip is only a hint, read when appending.
            guard let record = row.record, row.name.hasPrefix("s_") else {
                processed.append(row.sequence)
                continue
            }
            do {
                switch try open(record) {
                case .current(let statement): copies.append((statement, record, row.sequence))
                case .newer: newer = true
                }
            } catch {
                processed.append(row.sequence)
                setAside.append(.init(recordName: row.name, systemFields: record.systemFields))
            }
        }
        if let arriving, case .current(let statement)? = try? open(arriving) { copies.append((statement, arriving, nil)) }
        let stored = try rows.chain.map { record in
            guard case .current(let statement) = try open(record) else { throw SyncRecordError.malformed }
            return (statement: statement, record: record)
        }

        let statements = stored.map(\.statement) + copies.map(\.statement)
        // This Mac's own Found or Add chose the branch it lies on at every earlier fork.
        guard let ancestry = SyncChain.ancestry(of: admission, in: statements) else { throw SyncChainViolation.unknownStatement }
        chain = try SyncChain(statements: copies.map(\.statement), verified: stored.map(\.statement), found: ancestry[0],
                              chosen: Set(ancestry), following: rows.binding.following.flatMap(SyncDigest.init(rawValue:)) ?? admission)
        update = SyncChainUpdate(admission: admission, following: chain.tip.digest)

        // Keep the admitted statements, with a record that carries all their envelopes once there is one.
        var kept = Dictionary(uniqueKeysWithValues: stored.map { ($0.statement.digest, $0.record) })
        for (statement, record, sequence) in copies {
            let digest = statement.digest
            if chain.admitted[digest]?.bytes == statement.bytes {
                if kept[digest].map({ !statement.isWhole($0) && statement.isWhole(record) }) ?? true {
                    kept[digest] = record
                    update.statements.append((statement, record))
                }
            } else if chain.admitted[digest] == nil, [nil, .invalidPredecessor].contains(chain.refusals[digest]) {
                // Its predecessor is missing, or the path does not take its branch: it stays staged. So does
                // one below a refused statement, because a good copy of that one may still come.
                continue
            } else if chain.admitted[digest] == nil {
                setAside.append(.init(recordName: record.name, systemFields: record.systemFields))
            }
            if let sequence { processed.append(sequence) }
        }
        if let append = rows.append {
            let own = try SyncStatement(bytes: append.statement)
            update.appended = chain.path.first { $0.digest == own.digest }
            // The append goes with this update, and may hold the only envelopes left.
            if update.appended != nil, var record = kept[own.digest], !own.isWhole(record) {
                record.envelopes = append.envelopes
                kept[own.digest] = record
                update.statements.append((own, record))
            }
        }

        self.opened = Dictionary(opened.map { ($0.envelopeDigest, $0) }, uniquingKeysWith: { first, _ in first })
        (keyring, missingEnvelopes) = try Self.accept(zip(held, opened).map { ($0, $1) }, on: chain, records: kept, admission: admission,
                                                      identity: identity, storing: &update, isNew: { !rows.envelopes.contains($0) })
        (evidence, update.claims) = Self.readHeads(rows, chain: chain, keyring: keyring, own: admission)
        needsNewerVersion = newer
        (update.processed, update.setAside) = (processed, setAside)
        switch chain.state.admission(admission)?.departure?.cause {
        case .left: update.ended = .left
        case .removed: update.ended = .removed
        case nil: break
        }
    }

    private typealias Held = (own: SyncOwnEnvelope, opened: SyncOpenedEnvelope)

    /// Accepts every envelope the path issued to this Mac: those it holds, then those its records carry.
    private static func accept(_ held: [Held], on chain: SyncChain, records: [SyncDigest: SyncFetchedRecord], admission: SyncDigest,
                               identity: any DeviceIdentity, storing update: inout SyncChainUpdate,
                               isNew: (SyncOwnEnvelope) -> Bool) throws -> (SyncKeyring, Set<SyncDigest>) {
        var keyring: SyncKeyring?
        var missing = Set<SyncDigest>()
        let byDigest = Dictionary(held.map { ($0.opened.envelopeDigest, $0) }, uniquingKeysWith: { first, _ in first })
        for statement in chain.path.drop(while: { $0.digest != admission }) {
            let recipient = statement.digest == admission ? SyncDigest.zero : admission
            guard let entry = statement.envelopes.first(where: { $0.recipient == recipient }) else { continue }
            let signer = statement.kind == .found ? statement.body.admitted?.card : chain.state.admission(statement.signer)?.card
            guard let (own, opened) = byDigest[entry.digest]
                    ?? records[statement.digest].flatMap({ statement.envelope(entry.digest, in: $0, for: identity) }),
                  let signer, let keys = try? opened.accept(statement, signerCard: signer),
                  chain.acceptsEnvelopeEpochs(keys.epochKeys.keys, listedBy: statement.digest),
                  keyring?.add(keys) ?? true else {
                missing.insert(statement.digest)
                continue
            }
            if keyring == nil { keyring = SyncKeyring(keys) }
            if isNew(own) { update.envelopes.append(own) }
        }
        guard let keyring else { throw SyncRecordError.doesNotOpen }
        return (keyring, missing)
    }

    /// The last verified head of each member, and what it says against the chain. Staged heads stay for the
    /// item pipeline, which reads their version lists.
    private static func readHeads(_ rows: SyncChainRows, chain: SyncChain, keyring: SyncKeyring, own: SyncDigest)
        -> ([SyncDigest: SyncHeadEvidence], [SyncDigest: SyncHeadClaim]) {
        let others = chain.state.members.filter { $0.digest != own }
        var claims = [SyncDigest: SyncHeadClaim](), unopened = Set<SyncDigest>()
        for record in rows.staged.compactMap(\.record) {
            guard let name = record.recordName, let member = others.first(where: { name == .head($0.member.headID) }) else { continue }
            unopened.remove(member.digest)
            if record.epoch > chain.state.newestEpoch { unopened.insert(member.digest) }
            guard let body = record.body, let epoch = UInt32(exactly: record.epoch), let key = keyring.epochKeys[epoch],
                  case .current(let head)? = try? SyncHead.open(
                      record: body, name: name, libraryID: chain.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                      contentKey: SyncKeys.contentKey(epochKey: key, libraryID: chain.libraryID, epoch: epoch)),
                  head.memberAdmission == member.digest, chain.branch(of: head.chainDigest) != .rejected,
                  head.counter > (claims[member.digest] ?? rows.claims[member.digest])?.counter ?? 0,
                  head.hasValidSignature(from: member.card) else { continue }
            claims[member.digest] = SyncHeadClaim(head)
        }
        let last = rows.claims.merging(claims) { _, new in new }
        let evidence = others.compactMap { member in
            (last[member.digest].flatMap(chain.evidence(in:)) ?? (unopened.contains(member.digest) ? .unopened : nil)).map { (member.digest, $0) }
        }
        return (Dictionary(uniqueKeysWithValues: evidence), claims)
    }
}

private extension SyncStatement {
    /// The record carries every envelope the statement lists.
    func isWhole(_ record: SyncFetchedRecord) -> Bool {
        envelopes.isEmpty || record.envelopes.map { (try? envelopes(fromField: $0)) != nil } ?? false
    }

    func envelope(_ digest: SyncDigest, in record: SyncFetchedRecord, for identity: any DeviceIdentity)
        -> (SyncOwnEnvelope, SyncOpenedEnvelope)? {
        guard let field = record.envelopes, let envelope = (try? envelopes(fromField: field))?.first(where: { $0.digest == digest }),
              let opened = try? envelope.open(identity: identity, purpose: .member, transcript: nil, libraryID: libraryID) else {
            return nil
        }
        return (SyncOwnEnvelope(envelope), opened)
    }
}
