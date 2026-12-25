import Foundation

/// The membership chain a Mac follows, computed from a set of opened statements alone: no I/O,
/// no keys, and the same result in any delivery order (credential-sync spec → Membership
/// statements → The chain rule).
///
/// The followed path runs from Found through the single valid child of each statement, or, where
/// two valid children make a **fork**, through the chosen one. Every child of a statement on the
/// path is checked against the state that statement produces. A refused statement never makes a
/// fork, and a position-0 statement other than this chain's Found is never one: it and its
/// descendants are unlinked.
///
/// Nothing below a child the path does not take is checked, because a departed Mac can extend
/// such a branch without end. Only the state at the tip is kept, so both the memory and the work
/// stay proportional to the statements. To look down another branch, build the chain that follows
/// it.
public struct SyncChain: Sendable {
    /// Two or more valid children of one statement on the followed path.
    public struct Fork: Hashable, Sendable {
        public let predecessor: SyncDigest
        /// The competing children, ascending; children ignored after a choice are not listed.
        public let children: [SyncDigest]
        /// The child the followed path continues on: the chosen one, or else the one this Mac
        /// was following. Nil when the path stops here.
        public let followed: SyncDigest?
        /// The followed child was chosen. A fork that is not chosen freezes the Mac.
        public let isChosen: Bool
    }

    /// Where a statement lies relative to the followed path. Below a child the path does not take,
    /// this says nothing about whether the statement itself is valid.
    public enum Branch: Hashable, Sendable {
        case followed
        /// Below a child the Mac rejected: a sibling of a chosen child, or a child ignored
        /// because the chosen branch removed its signer.
        case rejected
        /// Below a child of a fork that is not chosen.
        case competing
    }

    public let libraryID: SyncID
    public let found: SyncStatement
    /// The followed path, from Found.
    public let path: [SyncStatement]
    /// The state after the last statement on the followed path.
    public let state: SyncChainState
    /// Forks on the followed path, in path order.
    public let forks: [Fork]
    /// Every statement the chain rule admits, by digest: the path, and the other valid children of
    /// its statements.
    public let admitted: [SyncDigest: SyncStatement]
    /// Statements the chain rule refuses, each with the first rule it breaks; a refused
    /// statement's descendants are refused as `invalidPredecessor`.
    public let refusals: [SyncDigest: SyncChainViolation]
    /// Statements below a valid child that the path does not take, which are not checked.
    public let unexamined: Set<SyncDigest>
    /// Statements whose ancestry does not reach this chain's Found: a second Found and what
    /// follows it, or statements whose predecessor has not arrived.
    public let unlinked: Set<SyncDigest>
    /// Valid statements at a fork on the path that a choice discards: those signed by an
    /// admission that a Remove on the chosen branch ended (Freeze and branch choice). A Remove
    /// counts only while the path runs through a chosen branch: after a fork with a chosen child
    /// and before any later fork left with more than one competing child unchosen.
    public let ignored: Set<SyncDigest>
    private let records: Records

    /// Builds the chain from `found` over `statements` and `verified` (duplicates allowed, in any
    /// order). Throws `unknownStatement` unless `following` and every chosen statement are valid
    /// statements of this chain: without one of them the path could stop before a Remove.
    ///
    /// - `verified`: statements an earlier chain admitted. Their signatures are not checked again,
    ///   every other rule is.
    /// - `chosen`: children the Mac chose at forks. A joining Mac passes the ancestry of its
    ///   Add and a restore that of its anchor, which choose every fork before them.
    /// - `following`: the statement this Mac followed last, at first its own Found or Add. At a
    ///   fork without a choice the path keeps to its ancestry, or a chosen statement's, so the Mac
    ///   still applies its branch while frozen; such a fork stays open.
    public init(statements: some Sequence<SyncStatement>, verified: some Sequence<SyncStatement> = [], found: SyncDigest,
                chosen: Set<SyncDigest> = [], following: SyncDigest) throws {
        var records = Records(statements, verified: verified)
        let roots = (records.copies[found] ?? []).lazy.compactMap { copy in (try? SyncChainState(found: copy)).map { (copy, $0) } }
        guard let (root, base) = roots.first else { throw SyncChainViolation.foundInvalid }
        records.verdicts[found] = .success(root)

        let anchors = chosen.union([following])
        var preferred: Set<SyncDigest> = [found]
        for anchor in anchors { preferred.formUnion(try records.line(to: anchor, above: preferred)) }
        // Followed again, keeping every child it already took, until the admissions that Removes on
        // the chosen branch ended stop growing; they only grow, so this ends.
        var removed = Set<SyncDigest>()
        var walk = Walk(from: root, base, &records, chosen: chosen, preferred: preferred, removed: removed)
        while !walk.targets.isSubset(of: removed) {
            removed.formUnion(walk.targets)
            preferred.formUnion(walk.path.map(\.digest))
            walk = Walk(from: root, base, &records, chosen: chosen, preferred: preferred, removed: removed)
        }

        libraryID = root.libraryID
        self.found = root
        (path, state, forks, ignored) = (walk.path, walk.state, walk.forks, walk.ignored)
        admitted = records.verdicts.compactMapValues { try? $0.get() }
        var refusals = records.verdicts.compactMapValues { verdict in
            if case .failure(let violation) = verdict { violation } else { nil }
        }
        let refused = records.descendants(of: refusals.keys)
        for digest in refused { refusals[digest] = .invalidPredecessor }
        self.refusals = refusals
        unexamined = records.descendants(of: Set(admitted.keys).subtracting(walk.path.map(\.digest)))
        unlinked = Set(records.copies.keys).subtracting(admitted.keys).subtracting(refusals.keys).subtracting(unexamined)
        self.records = records
        for anchor in anchors where admitted[anchor] == nil {
            guard state(after: anchor) != nil else { throw SyncChainViolation.unknownStatement }
        }
    }

    /// The newest statement on the followed path.
    public var tip: SyncStatement { path[path.count - 1] }
    /// A fork that is not chosen freezes the Mac until the person chooses.
    public var hasOpenFork: Bool { forks.contains { !$0.isChosen } }

    /// The statement at a position on the followed path.
    public func statement(at position: UInt32) -> SyncStatement? {
        Int(exactly: position).flatMap { $0 < path.count ? path[$0] : nil }
    }

    /// The state after a statement on any branch, or nil unless the chain rule admits it. Computed
    /// anew for each call, along its ancestry.
    public func state(after digest: SyncDigest) -> SyncChainState? {
        guard let line = try? records.line(to: digest, above: [found.digest]),
              var state = try? SyncChainState(found: found) else { return nil }
        for digest in line {
            guard let statement = try? records.verdict(on: digest, after: state).get(),
                  let next = try? state.appending(statement, isVerified: true) else { return nil }
            state = next
        }
        return state
    }

    /// Where a statement lies; nil if its ancestry does not reach this chain's Found, or if the
    /// chain rule refuses it or the statement where that ancestry leaves the path.
    public func branch(of digest: SyncDigest) -> Branch? {
        let onPath = Set(path.map(\.digest))
        guard let line = try? records.line(to: digest, above: onPath) else { return nil }
        guard let child = line.first else { return .followed }
        guard let leaving = admitted[child] else { return nil }
        if ignored.contains(child) { return .rejected }
        return forks.first { $0.predecessor == leaving.predecessor }?.isChosen == true ? .rejected : .competing
    }

    /// The state after the last statement that both the followed path and the line to `digest` have, by ancestry alone,
    /// so also at a fork that `forks` no longer lists. Nil if that line does not reach this chain's Found.
    public func sharedState(with digest: SyncDigest) -> SyncChainState? {
        guard let line = try? records.line(to: digest, above: Set(path.map(\.digest))) else { return nil }
        return state(after: line.first.flatMap { records.copies[$0]?.first?.predecessor } ?? digest)
    }

    /// The digests from position 0 to `digest` along predecessor links, or nil if a link is
    /// missing. A joining Mac passes its Add's ancestry as `chosen`, and its first element as
    /// `found`; a restore does the same with its anchor.
    public static func ancestry(of digest: SyncDigest, in statements: some Sequence<SyncStatement>) -> [SyncDigest]? {
        var byDigest = [SyncDigest: SyncStatement]()
        for statement in statements { byDigest[statement.digest] = statement }
        guard var statement = byDigest[digest] else { return nil }
        var line = [digest]
        // Positions fall by one at each step, so the walk ends.
        while statement.kind != .found {
            guard let previous = byDigest[statement.predecessor], previous.position == statement.position - 1 else { return nil }
            line.append(previous.digest)
            statement = previous
        }
        return line.reversed()
    }
}

/// The statements a chain is built from, and what the chain rule said about those it examined.
private struct Records: Sendable {
    /// Copies of one digest share `U`, so they differ only in their pairs; the first copy in byte
    /// order that the chain admits stands for the digest. A verified one stands alone.
    let copies: [SyncDigest: [SyncStatement]]
    private let verified: Set<SyncDigest>
    /// Each statement's children by its predecessor field, ascending.
    private let children: [SyncDigest: [SyncDigest]]
    var verdicts = [SyncDigest: Result<SyncStatement, SyncChainViolation>]()

    init(_ statements: some Sequence<SyncStatement>, verified: some Sequence<SyncStatement>) {
        let kept = Dictionary(verified.map { ($0.digest, [$0]) }, uniquingKeysWith: { first, _ in first })
        copies = Dictionary(grouping: statements, by: \.digest)
            .mapValues { $0.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) } }
            .merging(kept) { _, kept in kept }
        self.verified = Set(kept.keys)
        children = Dictionary(grouping: copies.values.map { $0[0] }.filter { $0.kind != .found }, by: \.predecessor)
            .mapValues { $0.map(\.digest).sorted() }
    }

    func children(of digest: SyncDigest) -> [SyncDigest] { children[digest] ?? [] }

    func descendants(of digests: some Sequence<SyncDigest>) -> Set<SyncDigest> {
        var queue = digests.flatMap(children(of:))
        var index = 0
        while index < queue.count {
            queue += children(of: queue[index])
            index += 1
        }
        return Set(queue)
    }

    /// The digests from below `known` to `digest`, along predecessor fields alone. Throws unless
    /// they reach `known`. A digest covers its predecessor, so the walk ends.
    func line(to digest: SyncDigest, above known: Set<SyncDigest>) throws -> [SyncDigest] {
        var line = [SyncDigest]()
        var next = digest
        while !known.contains(next) {
            guard let statement = copies[next]?.first, statement.kind != .found else { throw SyncChainViolation.unknownStatement }
            line.append(next)
            next = statement.predecessor
        }
        return line.reversed()
    }

    /// The copy the chain rule admits after `state`, or why it refuses them all.
    func verdict(on digest: SyncDigest, after state: SyncChainState) -> Result<SyncStatement, SyncChainViolation> {
        if let known = verdicts[digest] { return known }
        var violation: SyncChainViolation?
        for copy in copies[digest] ?? [] {
            do {
                _ = try state.appending(copy, isVerified: verified.contains(digest))
                return .success(copy)
            } catch {
                violation = violation ?? (error as? SyncChainViolation) ?? .badSignature
            }
        }
        return .failure(violation ?? .unknownStatement)
    }

    /// The valid children of the statement that `state` follows, ascending.
    mutating func validChildren(after state: SyncChainState) -> [SyncStatement] {
        children(of: state.digest).compactMap {
            let verdict = verdict(on: $0, after: state)
            verdicts[$0] = verdict
            return try? verdict.get()
        }
    }
}

/// The path from Found, followed once. At a fork it takes the chosen child, else the preferred one
/// (on the ancestry of a chosen statement or of this Mac's last followed one), else stops. A
/// fork's other children signed by an admission in `removed` are ignored. Removes are collected
/// only while the path runs through a chosen branch: from a fork with a chosen child until a later
/// fork with no choice and more than one competing child, so a Remove below a fork the person
/// never chose cannot hide that fork.
private struct Walk {
    private(set) var path: [SyncStatement]
    private(set) var state: SyncChainState
    private(set) var forks = [SyncChain.Fork]()
    private(set) var ignored = Set<SyncDigest>()
    /// The admissions that Removes on the chosen branch end.
    private(set) var targets = Set<SyncDigest>()

    init(from root: SyncStatement, _ base: SyncChainState, _ records: inout Records, chosen: Set<SyncDigest>,
         preferred: Set<SyncDigest>, removed: Set<SyncDigest>) {
        (path, state) = ([root], base)
        var onChosenBranch = false
        while true {
            let candidates = records.validChildren(after: state)
            var next = candidates.first
            if candidates.count > 1 {
                let choice = candidates.first { chosen.contains($0.digest) }
                let kept = choice ?? candidates.first { preferred.contains($0.digest) }
                let competing = candidates.filter {
                    $0.digest == kept?.digest || chosen.contains($0.digest) || !removed.contains($0.signer)
                }
                ignored.formUnion(Set(candidates.map(\.digest)).subtracting(competing.map(\.digest)))
                if competing.count > 1 {
                    forks.append(.init(predecessor: state.digest, children: competing.map(\.digest), followed: kept?.digest,
                                       isChosen: choice != nil))
                }
                if choice != nil {
                    onChosenBranch = true
                } else if competing.count > 1 {
                    onChosenBranch = false
                }
                next = kept ?? (competing.count == 1 ? competing[0] : nil)
            }
            guard let next, let after = try? state.appending(next, isVerified: true) else { return }
            if onChosenBranch, let target = next.removalTarget { targets.insert(target) }
            path.append(next)
            state = after
        }
    }
}

private extension SyncStatement {
    var removalTarget: SyncDigest? {
        if case .remove(let target, _, _, _, _) = body { return target }
        return nil
    }
}
