import AskKeyDevices
import AskKeyVault
import CryptoKit
import Foundation

/// The staged recovery envelopes that open with a key.
struct SyncRestoreEnvelopes: Sendable {
    private(set) var opened: [SyncOpenedEnvelope] = []
    /// Only an update reads one of the others.
    private(set) var isNewer = false

    init(_ rows: [SyncStagedRow], key: SyncRecoveryKey, load: (SyncStagedRow) throws -> SyncFetchedRecord) throws {
        for row in rows where row.name.hasPrefix("r_") {
            let record = try load(row)
            guard record.formatVersion <= Int64(SyncLabel.formatVersion) else {
                isNewer = true
                continue
            }
            guard let name = record.recordName, let body = record.body, let sealed = try? SyncEnvelope(record: body, name: name),
                  let envelope = try? sealed.open(recoveryKey: key) else { continue }
            opened.append(envelope)
        }
    }
}

/// A library's statements, and what the recovery key says about them (credential-sync spec → Recovery key, rotation and
/// restore). A Mac that left knows the membership key for good and the recovery key's public half. So it can save an
/// envelope to this key with any membership key, and a copy of a real statement with other envelopes, whose signatures do
/// not hold. Neither counts here: only a statement that the key *anchors*, on a chain that the chain rule admits, shows which
/// library this is, and only what such a chain issued releases epoch keys.
struct SyncRestoreStatements: Sendable {
    private let key: SyncRecoveryKey
    private let envelopes: [SyncOpenedEnvelope]
    private let statements: [SyncStatement]
    /// The statements that set this key.
    private let anchored: Set<SyncDigest>
    /// What the ancestries of all of them have in common, from the Found: the forks up to there are decided.
    private let shared: [SyncDigest]
    /// How many statements do not open, or follow one that has not arrived.
    let missing: Int
    /// A statement is in a format that only an update reads. It may have taken the key away.
    let isNewer: Bool

    init(_ rows: [SyncStagedRow], envelopes: [SyncOpenedEnvelope], key: SyncRecoveryKey,
         load: (SyncStagedRow) throws -> SyncFetchedRecord) throws {
        let recordKeys = envelopes.map(\.membershipRecordKey).reduce(into: [SymmetricKey]()) { if !$0.contains($1) { $0.append($1) } }
        var statements: [SyncStatement] = [], unopened = Set<String>(), isNewer = false
        for row in rows where row.name.hasPrefix("s_") {
            let record = try load(row)
            switch record.formatVersion <= Int64(SyncLabel.formatVersion) ? record.statement(in: key.libraryID, with: recordKeys) : .newer {
            case .current(let statement): statements.append(statement)
            case .newer: isNewer = true
            case nil: unopened.insert(row.name)
            }
        }
        let known = Set(statements.map(\.digest))
        let unlinked = Set(statements.filter { $0.kind != .found && !known.contains($0.predecessor) }.map(\.digest))
        missing = unopened.subtracting(known.map { SyncRecordName.statement($0).text }).count + unlinked.count

        var chains: [SyncDigest: SyncChain] = [:], lines: [[SyncDigest]] = []
        for statement in statements where statement.body.recoveryKeysSet == key.publicKeys {
            guard let line = SyncChain.ancestry(of: statement.digest, in: statements), key.anchors(statement, foundDigest: line[0]),
                  let chain = chains[line[0]] ?? (try? SyncChain(statements: statements, found: line[0], following: line[0]))
            else { continue }
            chains[line[0]] = chain
            if chain.state(after: statement.digest) != nil { lines.append(line) }
        }
        anchored = Set(lines.compactMap(\.last))
        shared = lines.dropFirst().reduce(lines.first ?? []) { shared, line in zip(shared, line).prefix { $0 == $1 }.map(\.0) }
        (self.key, self.envelopes, self.statements, self.isNewer) = (key, envelopes, statements, isNewer)
    }

    /// The chain that the key and the person's choices follow, up to the first fork that is not decided. Nil if the key
    /// anchors nothing.
    func chain(choosing chosen: Set<SyncDigest>) throws -> SyncChain? {
        guard let last = shared.last else { return nil }
        return try SyncChain(statements: statements, found: shared[0], chosen: chosen.union(shared), following: last)
    }

    /// The fork at which `chain` stops, with each side as if it were chosen.
    func openFork(on chain: SyncChain, choosing chosen: Set<SyncDigest>) throws -> SyncOpenFork? {
        try chain.forks.first { !$0.isChosen }.map { fork in
            SyncOpenFork(predecessor: fork.predecessor, branches: try fork.children.compactMap { child in
                try self.chain(choosing: chosen.union([child])).map { SyncForkBranch(child, on: $0) }
            })
        }
    }

    /// When the key was replaced or removed on this chain, or nil while it is the library's.
    func keyEnded(on chain: SyncChain) -> Date? {
        if let current = chain.state.recoveryKey, anchored.contains(current.statement) { return nil }
        let last = chain.path.lastIndex { anchored.contains($0.digest) } ?? shared.count - 1
        return (chain.path.dropFirst(last + 1).first { $0.body.clearsRecoveryKey || $0.body.recoveryKeysSet != nil } ?? chain.tip).createdAt
    }

    /// The statements that `chain` never follows.
    func rejected(by chain: SyncChain) -> SyncRejectedStatements {
        var rejected = SyncRejectedStatements()
        _ = rejected.add(statements, waiting: statements.filter { chain.unlinked.contains($0.digest) }, on: chain)
        return rejected
    }

    /// The epoch keys that the statements on this chain issued to the key.
    func epochKeys(on chain: SyncChain) -> [UInt32: SymmetricKey] {
        var keyring: SyncKeyring?
        for statement in chain.path {
            guard let digest = statement.recoveryEnvelope, let envelope = envelopes.first(where: { $0.envelopeDigest == digest }),
                  let signer = chain.state.admission(statement.signer)?.card,
                  let keys = try? envelope.accept(statement, signerCard: signer),
                  chain.acceptsEnvelopeEpochs(keys.epochKeys.keys, listedBy: statement.digest) else { continue }
            if keyring?.add(keys) == nil { keyring = SyncKeyring(keys) }
        }
        return keyring?.epochKeys ?? [:]
    }
}

private extension SyncFetchedRecord {
    /// The statement in this record, which the first of the keys that fits opens. Nil if none does.
    func statement(in libraryID: SyncID, with keys: [SymmetricKey]) -> SyncOpened<SyncStatement>? {
        guard let name = recordName, let body else { return nil }
        return keys.lazy.compactMap {
            try? SyncStatement.open(record: body, name: name, libraryID: libraryID, formatVersion: formatVersion, epoch: epoch,
                                    enrollmentTag: enrollmentTag, membershipRecordKey: $0)
        }.first
    }
}
