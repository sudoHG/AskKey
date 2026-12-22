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
/// and 3): what this Mac now follows, and the update that makes it so. It writes nothing itself, so a crash
/// before the update leaves the same pass to be made again. Staged statements that do not all fit into the
/// budget are read in `windows`, one pass each; the verified chain itself is always whole in memory.
struct SyncChainPass: Sendable {
    let chain: SyncChain
    let keyring: SyncKeyring
    /// By admission: what the other members' last heads say against this chain.
    let evidence: [SyncDigest: SyncHeadEvidence]
    /// A statement in a format this version cannot read: the chain may go on past its end.
    private(set) var needsNewerVersion: Bool
    /// A staged statement is not on the chain and could still join it, once its predecessor or a good copy of
    /// that one arrives. One below a second Found or on a rejected branch never will.
    private(set) var mayStillGrow = false
    /// Statements on the path that owe this Mac an envelope it has not received or could not accept, so
    /// it lacks an epoch key.
    let missingEnvelopes: Set<SyncDigest>
    /// This Mac's envelopes as opened, by digest, so that the next pass need not use its keys again.
    private let opened: [SyncDigest: SyncOpenedEnvelope]
    var update: SyncChainUpdate

    typealias Load = (SyncStagedRow) throws -> SyncStagedRecord

    /// `window` is what it reads of the staged statements, and `load` reads one staged row. `admission` is this
    /// Mac's own. `arriving` is a record that is not staged: an own statement the server just took, or has under
    /// its name. One that does not open does not count. `own` is the envelope of this Mac's Found or Add while it
    /// is not stored yet.
    init(_ rows: SyncChainRows, window: [SyncStagedRow], load: Load, admission: SyncDigest, arriving: SyncFetchedRecord? = nil,
         opening own: SyncOwnEnvelope? = nil, after last: SyncChainPass? = nil, identity: any DeviceIdentity) throws {
        let (held, opened, open) = try Self.reader(of: rows, opening: own, after: last, identity: identity)

        // Every readable copy of each statement, with the row that carried it.
        var copies = [(statement: SyncStatement, record: SyncFetchedRecord, sequence: Int64?)]()
        // The tip is only a hint, read when appending.
        var processed = rows.staged.filter { $0.name == SyncRecordName.tip.text }.map(\.sequence)
        var setAside = [SyncSetAsideRecord](), newer = false
        for row in window {
            // A deletion never forgets a statement.
            guard let record = try load(row).record else {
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
        var waiting = [SyncStatement]()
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
                if sequence != nil { waiting.append(statement) }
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
        evidence = try Self.readHeads(rows, load: load, chain: chain, keyring: keyring, own: admission,
                                      device: DeviceID(messagePublicKey: identity.messagePublicKey), storing: &update)
        needsNewerVersion = newer
        mayStillGrow = Self.mayStillJoin(waiting, chain)
        (update.processed, update.setAside) = (processed, setAside)
        switch chain.state.admission(admission)?.departure?.cause {
        case .left: update.ended = .left
        case .removed: update.ended = .removed
        case nil: break
        }
    }

    /// *Current* (credential-sync spec → Receiving, step 4.1), defined here alone: whether this Mac knows the chain as
    /// far as a record under `epoch` needs it, so that one which does not open, or whose writer it does not know, will
    /// not later either. An open fork counts against it, because the branch chosen may name other members.
    func isCurrent(afterCompleteFetch isComplete: Bool, for epoch: Int64) -> Bool {
        isComplete && !needsNewerVersion && missingEnvelopes.isEmpty && !mayStillGrow && !chain.hasOpenFork
            && epoch <= Int64(chain.state.newestEpoch)
    }

    /// Whether this Mac may write versions under its newest epoch: it has that epoch's key, no pending Leave waits for
    /// its Rotate, and nothing says that the chain goes on beyond what it knows (credential-sync spec → Sending).
    var allowsBuilding: Bool {
        !needsNewerVersion && missingEnvelopes.isEmpty && chain.state.pendingLeaves.isEmpty && evidence.isEmpty
    }

    /// Takes over what the windows before this one found in the same pass.
    mutating func follow(_ earlier: SyncChainPass) {
        needsNewerVersion = needsNewerVersion || earlier.needsNewerVersion
        mayStillGrow = mayStillGrow || earlier.mayStillGrow
        update.appended = update.appended ?? earlier.update.appended
    }

    private static func mayStillJoin(_ waiting: [SyncStatement], _ chain: SyncChain) -> Bool {
        var foreign = Set<SyncDigest>()
        return waiting.sorted { $0.position < $1.position }.contains { statement in
            if statement.kind == .found || foreign.contains(statement.predecessor) {
                foreign.insert(statement.digest)
                return false
            }
            return chain.branch(of: statement.digest) != .rejected
        }
    }

    /// The staged statements, in windows of at most `limit` sealed bytes that are read one after another, so that
    /// statements which never link neither fill the memory nor keep a later one from being read. They all fit into one
    /// as a rule. Otherwise each comes after the statement it names, which takes reading every one of them once, alone:
    /// first, while it is not stored yet, the ancestry of this Mac's own Found or Add, in a window of its own whatever
    /// its size, because no chain can be built without it; then what links to a known statement; last the rest.
    static func windows(_ rows: SyncChainRows, limit: Int, load: Load, admission: SyncDigest, opening own: SyncOwnEnvelope?,
                        after last: SyncChainPass?, identity: any DeviceIdentity) throws -> [[SyncStagedRow]] {
        let staged = rows.staged.filter { $0.name.hasPrefix("s_") }
        guard staged.reduce(0, { $0 + $1.byteCount }) > limit else { return [staged] }
        let open = try reader(of: rows, opening: own, after: last, identity: identity).open
        var links = [SyncDigest: [SyncStagedRow]](), predecessors = [SyncDigest: SyncDigest]()
        for row in staged {
            guard let record = try load(row).record, case .current(let statement)? = try? open(record) else { continue }
            links[statement.digest, default: []].append(row)
            predecessors[statement.digest] = statement.predecessor
        }
        let children = Dictionary(grouping: predecessors.keys) { predecessors[$0] }
        let stored = rows.chain.compactMap { record -> SyncDigest? in
            if case .statement(let digest)? = record.recordName { digest } else { nil }
        }
        var ancestry = [SyncDigest](), next = admission
        while !stored.contains(next), let predecessor = predecessors[next] {
            ancestry.append(next)
            next = predecessor
        }
        var line = stored + ancestry, reached = Set(line), linked = [SyncStagedRow](), index = 0
        while index < line.count {
            for child in children[line[index]] ?? [] where reached.insert(child).inserted {
                line.append(child)
                linked += links[child] ?? []
            }
            index += 1
        }
        let own = ancestry.reversed().flatMap { links[$0] ?? [] }
        let placed = Set((own + linked).map(\.sequence))
        return ([own] + SyncStagedRow.batches(linked + staged.filter { !placed.contains($0.sequence) }, limit: limit))
            .filter { !$0.isEmpty }
    }

    private typealias Held = (own: SyncOwnEnvelope, opened: SyncOpenedEnvelope)
    private typealias Reader = (held: [SyncOwnEnvelope], opened: [SyncOpenedEnvelope],
                                open: (SyncFetchedRecord) throws -> SyncOpened<SyncStatement>)

    /// This Mac's envelopes, and what opens the library's statements with the key they carry.
    private static func reader(of rows: SyncChainRows, opening own: SyncOwnEnvelope?, after last: SyncChainPass?,
                               identity: any DeviceIdentity) throws -> Reader {
        guard let libraryID = SyncID(rawValue: rows.binding.libraryID) else { throw SyncRecordError.malformed }
        let held = rows.envelopes + [own].compactMap { $0 }
        let opened = try held.map { own in
            let envelope = try SyncEnvelope(bytes: own.bytes)
            return try last?.opened[envelope.digest]
                ?? envelope.open(identity: identity, purpose: .member, transcript: own.transcript.flatMap(SyncDigest.init(rawValue:)),
                                 libraryID: libraryID)
        }
        guard let recordKey = opened.first?.membershipRecordKey else { throw SyncRecordError.doesNotOpen }
        return (held, opened, { record in
            // First, because a newer format may name a type or lay out a body that only an update reads.
            guard record.formatVersion <= Int64(SyncLabel.formatVersion) else { return .newer }
            guard let name = record.recordName else { throw SyncRecordError.malformed }
            return try SyncStatement.open(record: record.body ?? Data(), name: name, libraryID: libraryID, formatVersion: record.formatVersion,
                                          epoch: record.epoch, enrollmentTag: record.enrollmentTag, membershipRecordKey: recordKey)
        })
    }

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

    /// The last verified head of each member, and what it says against the chain. Staged heads are read one at a time,
    /// and only those whose ID the chain assigned to somebody: a flood under other names is never loaded. They stay for
    /// the head pass, which reads their version lists and lets them go; what they say outlives them in `sync_heads`.
    private static func readHeads(_ rows: SyncChainRows, load: Load, chain: SyncChain, keyring: SyncKeyring, own: SyncDigest,
                                  device: DeviceID, storing update: inout SyncChainUpdate) throws -> [SyncDigest: SyncHeadEvidence] {
        let known = Dictionary(uniqueKeysWithValues: chain.state.admissions.map { (SyncRecordName.head($0.member.headID).text, $0) })
        let others = Set(chain.state.members.map(\.digest)).subtracting([own])
        var heads = rows.heads.filter { others.contains($0.key) }, seen: UInt64 = 0
        for row in rows.staged {
            guard let member = known[row.name] else { continue }
            try autoreleasepool {
                let staged: SyncFetchedRecord?
                do { staged = try load(row).record } catch SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue) { return }
                guard let record = staged, let name = record.recordName else { return }
                if others.contains(member.digest) {
                    heads[member.digest, default: .init()].unopened = record.epoch > chain.state.newestEpoch ? record.epoch : nil
                }
                guard let body = record.body, let epoch = UInt32(exactly: record.epoch), let key = keyring.epochKeys[epoch],
                      case .current(let head)? = try? SyncHead.open(
                          record: body, name: name, libraryID: chain.libraryID, formatVersion: record.formatVersion, epoch: record.epoch,
                          contentKey: SyncKeys.contentKey(epochKey: key, libraryID: chain.libraryID, epoch: epoch)) else { return }
                if head.memberDevice == device { seen = max(seen, SyncCounterSource.floor(head.counter)) }
                for version in head.versions { seen = max(seen, SyncCounterSource.floor(version.vector.counter(for: device))) }
                guard others.contains(member.digest), head.memberAdmission == member.digest,
                      chain.branch(of: head.chainDigest) != .rejected,
                      head.counter > heads[member.digest]?.claim?.counter ?? 0, head.hasValidSignature(from: member.card) else { return }
                heads[member.digest]?.claim = SyncHeadClaim(head)
            }
        }
        for (member, head) in heads where head.unopened.map({ $0 <= chain.state.newestEpoch }) == true { heads[member]?.unopened = nil }
        update.heads = heads.filter { $0.value != rows.heads[$0.key] ?? .init() }
        update.ownCounter = seen
        return heads.compactMapValues { $0.claim.flatMap(chain.evidence(in:)) ?? ($0.unopened == nil ? nil : .unopened) }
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
