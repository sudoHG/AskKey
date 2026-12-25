import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The library keys this Mac holds: the membership key, which never changes, and every epoch key that
/// an accepted envelope released.
struct SyncKeyring: Sendable {
    let membershipKey: SymmetricKey
    private(set) var epochKeys: [UInt32: SymmetricKey]

    init(_ keys: SyncLibraryKeys, upTo newest: UInt32 = .max) {
        (membershipKey, epochKeys) = (keys.membershipKey, keys.epochKeys.filter { $0.key <= newest })
    }

    /// False for keys with another membership key, which no envelope of this library holds.
    mutating func add(_ keys: SyncLibraryKeys) -> Bool {
        guard keys.membershipKey == membershipKey else { return false }
        epochKeys.merge(keys.epochKeys) { kept, _ in kept }
        return true
    }
}

/// One pass over everything stored and staged about the chain (credential-sync spec → Receiving, steps 2
/// and 3): what this Mac now follows, and the update that makes it so. It writes nothing itself, so a crash
/// before the update leaves the same pass to be made again. Staged statements that do not all fit into the
/// budget are read in `windows`, one pass each; the verified chain itself is always whole in memory. Only the last window
/// decides what those before it could not know yet: where the path goes on at a fork, whether this Mac has departed, what
/// became of its own append, and what the heads say.
struct SyncChainPass: Sendable {
    let chain: SyncChain
    let keyring: SyncKeyring
    /// The children this Mac takes at forks: the ancestry of its own Found or Add, and what the person chose.
    let chosen: Set<SyncDigest>
    /// By admission: what the other members' last heads say against this chain.
    let evidence: [SyncDigest: SyncHeadEvidence]
    /// A statement in a format this version cannot read: the chain may go on past its end.
    let needsNewerVersion: Bool
    /// A staged statement is not on the chain and could still join it, once its predecessor or a good copy of
    /// that one arrives. One below a second Found or on a rejected branch never will.
    let mayStillGrow: Bool
    /// The staged statements whose row does not open. Each may be any statement, so this Mac does not know the chain to
    /// its end until the server has said by name what they hold (`SyncCoordinator.readAgain`).
    let damaged: [SyncStagedRow]
    /// The stored append while it is not on the chain and still may join it. The server may have it, since an answer can
    /// be lost, and need not say so in a fetch, which may leave out what this Mac saved itself.
    let unsettledAppend: SyncStatement?
    /// What this Mac never follows, over all windows so far.
    let rejected: SyncRejectedStatements
    /// The members of whom nothing says what their last head was, because the stored row does not open.
    let unreadableHeads: Set<SyncDigest>
    /// Statements on the path that owe this Mac an envelope it has not received or could not accept, so
    /// it lacks an epoch key.
    let missingEnvelopes: Set<SyncDigest>
    /// The epochs up to this Mac's last re-seal that it holds no key of any more (`Retirement.swift`). None is missing.
    let retired: Set<UInt32>
    /// By name, the last row over all windows so far that said something of a record.
    private let lastRows: [String: Int64]
    /// This Mac's envelopes as opened, by digest, so that the next pass need not use its keys again.
    private let opened: [SyncDigest: SyncOpenedEnvelope]
    var update: SyncChainUpdate

    typealias Load = (SyncStagedRow) throws -> SyncStagedRecord

    /// `window` is what it reads of the staged statements, and `load` reads one staged row. `admission` is this
    /// Mac's own. `arriving` is a record that is not staged: an own statement the server just took, or has under
    /// its name. One that does not open does not count. `own` is the envelope of this Mac's Found or Add while it
    /// is not stored yet. `child` is the branch that the person has just chosen. `earlier` is the pass over the window
    /// before this one.
    init(_ rows: SyncChainRows, window: [SyncStagedRow], isLast: Bool = true, continuing earlier: SyncChainPass? = nil, load: Load,
         admission: SyncDigest, arriving: SyncFetchedRecord? = nil, opening own: SyncOwnEnvelope? = nil, choosing child: SyncDigest? = nil,
         after last: SyncChainPass? = nil, identity: any DeviceIdentity) throws {
        let (held, opened, open) = try Self.reader(of: rows, opening: own, after: last, identity: identity)

        // Every readable copy of each statement, with the row that carried it.
        var copies = [(statement: SyncStatement, record: SyncFetchedRecord, sequence: Int64?)]()
        // The tip is only a hint, read when appending.
        var processed = rows.staged.filter { $0.name == SyncRecordName.tip.text }.map(\.sequence)
        var setAside = [SyncSetAsideRecord](), newer = earlier?.needsNewerVersion ?? false, damaged = earlier?.damaged ?? []
        // What the last row of each record says of it. The windows are not in fetch order.
        var lastRows = earlier?.lastRows ?? [:], records = [String: SyncMemberRecordState]()
        @discardableResult func note(_ name: String, _ state: SyncMemberRecordState, _ sequence: Int64?) -> Bool {
            guard sequence ?? .max >= lastRows[name] ?? .min else { return false }
            (lastRows[name], records[name]) = (sequence ?? .max, state)
            return true
        }
        for row in window {
            guard let staged = try Self.readable(row, load) else {
                // Its own name says which statement it was. Under a name of no kind the server has nothing to say.
                if SyncRecordName(text: row.name) == nil { processed.append(row.sequence) } else { damaged.append(row) }
                continue
            }
            // A deletion never forgets a statement, which is saved again.
            guard let record = staged.record else {
                processed.append(row.sequence)
                note(row.name, .missing, row.sequence)
                continue
            }
            do {
                switch try open(record) {
                case .current(let statement): copies.append((statement, record, row.sequence))
                case .newer: newer = true
                }
            } catch {
                processed.append(row.sequence)
                if note(row.name, .setAside, row.sequence) { setAside.append(.init(recordName: row.name, systemFields: record.systemFields)) }
            }
        }
        if let arriving, case .current(let statement)? = try? open(arriving) { copies.append((statement, arriving, nil)) }
        let stored = try rows.chain.map { record in
            guard case .current(let statement) = try open(record) else { throw SyncRecordError.malformed }
            return (statement: statement, record: record)
        }

        let statements = stored.map(\.statement) + copies.map(\.statement)
        // This Mac's own Found or Add chose the branch it lies on at every earlier fork.
        guard let ancestry = SyncChain.ancestry(of: admission, in: statements) else {
            // One is missing below it. If any that is staged is newer, only an update can tell whether it is that one.
            let hasNewer = try rows.staged.contains { row in
                guard row.name.hasPrefix("s_"), let record = try Self.readable(row, load)?.record else { return false }
                if case .newer? = try? open(record) { return true } else { return false }
            }
            throw hasNewer ? SyncCoordinatorError.needsNewerVersion : SyncChainViolation.unknownStatement
        }
        let choices = (rows.binding.chosen ?? []).compactMap(SyncDigest.init(rawValue:)) + [child].compactMap { $0 }
        let followed = rows.binding.following.flatMap(SyncDigest.init(rawValue:)) ?? admission
        chosen = Set(ancestry + choices)
        let chain = try SyncChain(statements: copies.map(\.statement), verified: stored.map(\.statement), found: ancestry[0],
                                  chosen: chosen, following: followed)
        self.chain = chain
        // A later window may hold the other child of a fork, so until the last one the path is followed no further.
        update = SyncChainUpdate(admission: admission, following: isLast ? chain.tip.digest : followed)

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
            if let admitted = chain.admitted[digest] {
                // Another copy than the one admitted has another pair, and nobody new could follow one that does not verify.
                let verifies = admitted.bytes == statement.bytes
                    || Self.signerCard(of: statement, on: chain).map(statement.hasValidSignatures(from:)) == true
                note(record.name, verifies && statement.isWhole(record) ? .whole : .damaged(systemFields: record.systemFields), sequence)
            }
            if let sequence { processed.append(sequence) }
        }
        var unsettled: SyncStatement?
        if isLast, let append = rows.append {
            let own = try SyncStatement(bytes: append.statement)
            update.appended = chain.path.first { $0.digest == own.digest }
            // On the branch not chosen, or to be appended to it, it will never be on the chain.
            update.dropsAppend = update.appended == nil && [own.digest, own.predecessor].contains { chain.branch(of: $0) == .rejected }
            if update.appended == nil, !update.dropsAppend { unsettled = own }
            // The append goes with this update, and may hold the only envelopes left.
            if update.appended != nil, var record = kept[own.digest], !own.isWhole(record) {
                record.envelopes = append.envelopes
                kept[own.digest] = record
                update.statements.append((own, record))
            }
        }

        // This Mac needs no copy of the recovery envelope that it keeps. `readRecoveryEnvelopes` reads any other, after this.
        if isLast, let own = rows.recoveryEnvelope.flatMap({ try? SyncEnvelope(bytes: $0) }) {
            for row in rows.staged where row.name == own.recoveryRecordName.text {
                let staged = try Self.readable(row, load), record = staged?.record
                if let record, record.formatVersion > Int64(SyncLabel.formatVersion) { continue }
                processed.append(row.sequence)
                guard staged != nil else { continue }
                let isOwn = record?.body == own.bytes
                if let record, !isOwn { setAside.append(.init(recordName: row.name, systemFields: record.systemFields)) }
                note(row.name, record == nil ? .missing : isOwn ? .whole : .setAside, row.sequence)
            }
        }
        update.records = records.filter { name, _ in
            switch SyncRecordName(text: name) {
            case .statement(let digest)?: chain.admitted[digest] != nil
            case .recoveryEnvelope?: true
            case .item?, .head?, .tip?, nil: false
            }
        }
        self.lastRows = lastRows
        unsettledAppend = unsettled
        self.opened = Dictionary(opened.map { ($0.envelopeDigest, $0) }, uniquingKeysWith: { first, _ in first })
        (keyring, missingEnvelopes, retired) = try Self.accept(
            zip(held, opened).map { ($0, $1) }, on: chain, stored: stored.map(\.statement), records: kept, admission: admission,
            identity: identity, storing: &update, isNew: { !rows.envelopes.contains($0) })
        var rejected = earlier?.rejected ?? .init()
        mayStillGrow = rejected.add(statements, waiting: waiting, on: chain) || earlier?.mayStillGrow == true
        (update.processed, update.setAside) = (processed, setAside)
        (needsNewerVersion, self.damaged, self.rejected) = (newer, damaged, rejected)
        guard isLast else {
            (evidence, unreadableHeads) = ([:], [])
            return
        }
        evidence = try Self.readHeads(rows, load: load, chain: chain, rejected: rejected, keyring: keyring, missing: missingEnvelopes,
                                      own: admission, device: DeviceID(messagePublicKey: identity.messagePublicKey), storing: &update)
        // One that a staged head has just replaced is known again.
        unreadableHeads = Set(chain.state.members.map(\.digest)).intersection(rows.unreadableHeads).subtracting([admission])
            .subtracting(update.heads.keys)
        update.members = SyncMemberList.entries(of: chain, stored: stored.map(\.statement))
        let claims = rows.heads.merging(update.heads) { $1 }.compactMapValues { $0.claim.flatMap { SyncDigest(rawValue: $0.digest) } }
        update.chain = .init(chain, astray: Set(claims.filter { rejected.contains($0.value, on: chain) }.keys))
        update.chosen = child
        if child != nil {
            update.leavesEpochsAbove = chain.sharedState(with: followed)?.newestEpoch
            if let left = last?.chain.state.recoveryKey, chain.branch(of: left.statement) != .followed {
                update.broughtRecoveryKey = chain.state.recoveryKey?.statement
            }
        }
        switch chain.state.admission(admission)?.departure?.cause {
        case .left: update.ended = .left
        case .removed: update.ended = .removed
        case nil: break
        }
    }

    /// The staged record, or nil for a row that does not open.
    static func readable(_ row: SyncStagedRow, _ load: Load) throws -> SyncStagedRecord? {
        do { return try load(row) } catch SyncStorageError.rowRefused(table: SyncTable.inbound.rawValue) { return nil }
    }

    /// *Current* (credential-sync spec → Receiving, step 4.1), defined here alone: whether this Mac knows the chain as
    /// far as a record under `epoch` needs it, so that one which does not open, or whose writer it does not know, will
    /// not later either. An open fork counts against it, because the branch chosen may name other members.
    func isCurrent(afterCompleteFetch isComplete: Bool, for epoch: Int64) -> Bool {
        isReadToItsEnd(afterCompleteFetch: isComplete) && !mayStillGrow && epoch <= Int64(chain.state.newestEpoch)
    }

    /// Whether everything of the chain that the server has and that this Mac can read is read, and nobody has to choose. A
    /// staged statement whose predecessor is missing does not count, because a removed Mac can save one, and nothing would
    /// ever end it.
    func isReadToItsEnd(afterCompleteFetch isComplete: Bool) -> Bool {
        isComplete && !needsNewerVersion && missingEnvelopes.isEmpty && damaged.isEmpty && !chain.hasOpenFork
    }

    /// Whether this Mac may write versions under its newest epoch: it has that epoch's key, and neither a pending Leave
    /// nor a choice waits for its Rotate (credential-sync spec → Sending). What the heads say against the chain is the
    /// freeze's to judge, which still lets restrictions out.
    var allowsBuilding: Bool {
        !needsNewerVersion && missingEnvelopes.isEmpty && chain.state.pendingLeaves.isEmpty && !owesRotation
    }

    /// The staged statements, in windows of at most `limit` sealed bytes that are read one after another, so that
    /// statements which never link neither fill the memory nor keep a later one from being read. They all fit into one
    /// as a rule. Otherwise each comes after the statement it names, which takes reading every one of them once, alone:
    /// first, while it is not stored yet, the ancestry of this Mac's own Found or Add, in a window of its own whatever
    /// its size, because no chain can be built without it; then what links to a known statement; last the rest, by its
    /// position.
    static func windows(_ rows: SyncChainRows, limit: Int, load: Load, admission: SyncDigest, opening own: SyncOwnEnvelope?,
                        after last: SyncChainPass?, identity: any DeviceIdentity) throws -> [[SyncStagedRow]] {
        let staged = rows.staged.filter { $0.name.hasPrefix("s_") }
        guard staged.reduce(0, { $0 + $1.byteCount }) > limit else { return [staged] }
        let open = try reader(of: rows, opening: own, after: last, identity: identity).open
        var links = [SyncDigest: [SyncStagedRow]](), predecessors = [SyncDigest: SyncDigest](), positions = [Int64: UInt32]()
        // In fetch order, so that the same rows make the same windows.
        var statements = [SyncDigest]()
        for row in staged {
            guard let record = try readable(row, load)?.record, case .current(let statement)? = try? open(record) else { continue }
            links[statement.digest, default: []].append(row)
            if predecessors.updateValue(statement.predecessor, forKey: statement.digest) == nil { statements.append(statement.digest) }
            positions[row.sequence] = statement.position
        }
        let children = Dictionary(grouping: statements) { predecessors[$0] }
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
        let rest = staged.filter { !placed.contains($0.sequence) }
            .sorted { (positions[$0.sequence] ?? .max, $0.sequence) < (positions[$1.sequence] ?? .max, $1.sequence) }
        return ([own] + SyncStagedRow.batches(linked + rest, limit: limit)).filter { !$0.isEmpty }
    }

    /// Calls `body` with the stored statements and with those of one window of the staged ones after another, as `follow`
    /// would read them.
    func eachWindow(of rows: SyncChainRows, limit: Int, load: Load, identity: any DeviceIdentity,
                    _ body: (_ stored: [SyncStatement], _ staged: [SyncStatement]) throws -> Void) throws {
        let open = try Self.reader(of: rows, opening: nil, after: self, identity: identity).open
        func opened(_ record: SyncFetchedRecord?) -> SyncStatement? {
            guard let record, case .current(let statement)? = try? open(record) else { return nil }
            return statement
        }
        let stored = rows.chain.compactMap(opened)
        for window in try Self.windows(rows, limit: limit, load: load, admission: update.admission, opening: nil, after: self,
                                       identity: identity) {
            try body(stored, try window.compactMap { opened(try Self.readable($0, load)?.record) })
        }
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
                ?? envelope.open(identity: identity, purpose: own.statement == nil ? .member : .local,
                                 transcript: own.transcript.flatMap(SyncDigest.init(rawValue:)), libraryID: libraryID)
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

    /// Accepts every envelope the path issued to this Mac: those it holds, then those its records carry. This Mac's re-seal
    /// stands for all up to the statement that it was made at. Those are not read again, because they may hold a key that is
    /// retired.
    private static func accept(_ held: [Held], on chain: SyncChain, stored: [SyncStatement], records: [SyncDigest: SyncFetchedRecord],
                               admission: SyncDigest, identity: any DeviceIdentity, storing update: inout SyncChainUpdate,
                               isNew: (SyncOwnEnvelope) -> Bool) throws -> (SyncKeyring, missing: Set<SyncDigest>, retired: Set<UInt32>) {
        var keyring: SyncKeyring?
        var missing = Set<SyncDigest>(), covered = Set<SyncDigest>(), resealed = 0 as UInt32
        if let reseal = held.first(where: { $0.own.statement != nil }) {
            let accepted = try accept(reseal, on: chain, stored: stored)
            (keyring, covered, resealed) = (accepted.keyring, accepted.covered, accepted.newest)
        }
        let byDigest = Dictionary(held.map { ($0.opened.envelopeDigest, $0) }, uniquingKeysWith: { first, _ in first })
        for statement in chain.path.drop(while: { $0.digest != admission }) where !covered.contains(statement.digest) {
            let recipient = statement.digest == admission ? SyncDigest.zero : admission
            guard let entry = statement.envelopes.first(where: { $0.recipient == recipient }) else { continue }
            let signer = signerCard(of: statement, on: chain)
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
        return (keyring, missing, Set((0...resealed).dropFirst()).subtracting(keyring.epochKeys.keys))
    }

    /// The keys of this Mac's re-seal, the statements that it stands for, and the newest epoch among those of the path. After a
    /// choice at an earlier fork, its keys of later epochs are those of the branch that this Mac has left.
    private static func accept(_ reseal: Held, on chain: SyncChain,
                               stored: [SyncStatement]) throws -> (keyring: SyncKeyring, covered: Set<SyncDigest>, newest: UInt32) {
        let statements = Dictionary(stored.map { ($0.digest, $0) }, uniquingKeysWith: { first, _ in first })
        guard let digest = reseal.own.statement.flatMap(SyncDigest.init(rawValue:)), let statement = statements[digest],
              let covered = SyncChain.ancestry(of: digest, in: stored).map(Set.init),
              let signer = (statement.kind == .found ? statement : statements[statement.signer])?.body.admitted?.card,
              let last = chain.path.last(where: { covered.contains($0.digest) }), let newest = chain.state(after: last.digest)?.newestEpoch else {
            throw SyncRecordError.doesNotOpen
        }
        return (SyncKeyring(try reseal.opened.accept(statement, signerCard: signer), upTo: newest), covered, newest)
    }

    static func signerCard(of statement: SyncStatement, on chain: SyncChain) -> DeviceCard? {
        statement.kind == .found ? statement.body.admitted?.card : chain.state.admission(statement.signer)?.card
    }
}

extension SyncStatement {
    /// The record carries every envelope the statement lists.
    func isWhole(_ record: SyncFetchedRecord) -> Bool {
        envelopes.isEmpty || record.envelopes.map { (try? envelopes(fromField: $0)) != nil } ?? false
    }

    fileprivate func envelope(_ digest: SyncDigest, in record: SyncFetchedRecord, for identity: any DeviceIdentity)
        -> (SyncOwnEnvelope, SyncOpenedEnvelope)? {
        guard let field = record.envelopes, let envelope = (try? envelopes(fromField: field))?.first(where: { $0.digest == digest }),
              let opened = try? envelope.open(identity: identity, purpose: .member, transcript: nil, libraryID: libraryID) else {
            return nil
        }
        return (SyncOwnEnvelope(envelope), opened)
    }
}
