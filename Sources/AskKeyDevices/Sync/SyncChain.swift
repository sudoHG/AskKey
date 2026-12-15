import Foundation

/// The membership chain a Mac follows, computed from a set of opened statements alone: no I/O,
/// no keys, and the same result in any delivery order (credential-sync spec → Membership
/// statements → The chain rule).
///
/// Every statement whose ancestry reaches the chain's Found is checked against the state its
/// predecessor produces, so each valid statement has exactly one state, whichever branch it is
/// on. The followed path then runs from Found through the single valid child of each statement,
/// or, where two valid children make a **fork**, through the chosen one. A refused statement
/// never makes a fork, and a position-0 statement other than this chain's Found is never one:
/// it and its descendants are unlinked.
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

    /// Where a valid statement lies relative to the followed path.
    public enum Branch: Hashable, Sendable {
        case followed
        /// Below a child the Mac rejected: a sibling of a chosen child, or a child ignored
        /// because the chosen branch removed its signer.
        case rejected
        /// Below a child of a fork that is not chosen.
        case competing
    }

    private struct Link: Sendable {
        let statement: SyncStatement
        let state: SyncChainState
    }

    public let libraryID: SyncID
    public let found: SyncStatement
    /// The followed path, from Found.
    public let path: [SyncStatement]
    /// Forks on the followed path, in path order.
    public let forks: [Fork]
    /// Statements the chain rule refuses, each with the first rule it breaks; a refused
    /// statement's descendants are refused as `invalidPredecessor`.
    public let refusals: [SyncDigest: SyncChainViolation]
    /// Statements whose ancestry does not reach this chain's Found: a second Found and what
    /// follows it, or statements whose predecessor has not arrived.
    public let unlinked: Set<SyncDigest>
    /// Valid statements at a fork on the path that a choice discards: those signed by an
    /// admission that a Remove on the chosen branch ended (Freeze and branch choice). A Remove
    /// counts only while the path runs through a chosen branch: after a fork with a chosen child
    /// and before any later fork left with more than one competing child unchosen.
    public let ignored: Set<SyncDigest>
    private let links: [SyncDigest: Link]
    /// Each valid statement's valid children, ascending.
    private let children: [SyncDigest: [SyncDigest]]

    /// Builds the chain from `found` over `statements` (duplicates allowed, in any order).
    ///
    /// - `chosen`: children the Mac chose at forks. A joining Mac passes the ancestry of its
    ///   Add and a restore that of its anchor, which choose every fork before them.
    /// - `following`: the statement this Mac followed last. At a fork without a choice the path
    ///   keeps to its ancestry, or a chosen statement's, so the Mac still applies its branch
    ///   while frozen; such a fork stays open.
    public init(statements: some Sequence<SyncStatement>, found: SyncDigest, chosen: Set<SyncDigest> = [],
                following: SyncDigest? = nil) throws {
        // Copies of one digest share `U`, so they differ only in their pairs; the first copy in
        // byte order that the chain admits stands for the digest.
        var copies = [SyncDigest: [SyncStatement]]()
        for statement in statements { copies[statement.digest, default: []].append(statement) }
        copies = copies.mapValues { $0.sorted { $0.bytes.lexicographicallyPrecedes($1.bytes) } }
        let roots = (copies[found] ?? []).lazy.compactMap { copy in (try? SyncChainState(found: copy)).map { (copy, $0) } }
        guard let (root, base) = roots.first else { throw SyncChainViolation.foundInvalid }
        var byPredecessor = [SyncDigest: [SyncDigest]]()
        for (digest, versions) in copies where versions[0].kind != .found {
            byPredecessor[versions[0].predecessor, default: []].append(digest)
        }

        var links = [root.digest: Link(statement: root, state: base)]
        var children = [SyncDigest: [SyncDigest]]()
        var refusals = [SyncDigest: SyncChainViolation]()
        var queue = [root.digest]
        var index = 0
        while index < queue.count {
            let parent = queue[index]
            index += 1
            let state = links[parent]?.state
            for digest in (byPredecessor[parent] ?? []).sorted() {
                queue.append(digest)
                // A statement is valid only if its predecessor is.
                guard let state else {
                    refusals[digest] = .invalidPredecessor
                    continue
                }
                var violation: SyncChainViolation?
                for copy in copies[digest] ?? [] {
                    do {
                        links[digest] = Link(statement: copy, state: try state.appending(copy))
                        break
                    } catch {
                        violation = violation ?? (error as? SyncChainViolation) ?? .badSignature
                    }
                }
                if links[digest] != nil {
                    children[parent, default: []].append(digest)
                } else {
                    refusals[digest] = violation
                }
            }
        }

        libraryID = root.libraryID
        self.found = root
        self.links = links
        self.children = children
        self.refusals = refusals
        unlinked = Set(copies.keys).subtracting(links.keys).subtracting(refusals.keys)
        let preferred = chosen.union([following].compactMap { $0 }).reduce(into: Set<SyncDigest>()) { line, tip in
            line.formUnion(Self.ancestry(of: tip, links: links) ?? [])
        }
        (path, forks, ignored) = Self.follow(from: root.digest, links: links, children: children, chosen: chosen,
                                             preferred: preferred)
    }

    /// The state after the last statement on the followed path.
    public var state: SyncChainState { links[path[path.count - 1].digest]!.state }
    /// The newest statement on the followed path.
    public var tip: SyncStatement { path[path.count - 1] }
    /// A fork that is not chosen freezes the Mac until the person chooses.
    public var hasOpenFork: Bool { forks.contains { !$0.isChosen } }

    /// The statement at a position on the followed path.
    public func statement(at position: UInt32) -> SyncStatement? {
        Int(exactly: position).flatMap { $0 < path.count ? path[$0] : nil }
    }

    /// Whether the chain rule admits this statement, on any branch.
    public func isValid(_ digest: SyncDigest) -> Bool { links[digest] != nil }

    /// The state after a valid statement on any branch, as a chooser or restore shows it.
    public func state(after digest: SyncDigest) -> SyncChainState? { links[digest]?.state }

    /// Where a valid statement lies; nil unless the chain rule admits it.
    public func branch(of digest: SyncDigest) -> Branch? {
        guard let line = Self.ancestry(of: digest, links: links) else { return nil }
        let onPath = Set(path.map(\.digest))
        guard let leaving = line.firstIndex(where: { !onPath.contains($0) }) else { return .followed }
        let child = line[leaving]
        if ignored.contains(child) { return .rejected }
        let fork = forks.first { $0.predecessor == line[leaving - 1] }
        return fork?.isChosen == true ? .rejected : .competing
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

    private static func ancestry(of digest: SyncDigest, links: [SyncDigest: Link]) -> [SyncDigest]? {
        var line = [SyncDigest]()
        var next = digest
        while let link = links[next] {
            line.append(next)
            guard link.statement.position > 0 else { return line.reversed() }
            next = link.statement.predecessor
        }
        return nil
    }

    /// Follows the path from Found. At a fork it takes the chosen child, else the preferred one
    /// (on the ancestry of a chosen statement or of this Mac's last followed one), else stops.
    /// A fork's other children signed by an admission that a Remove on the chosen branch ended
    /// are ignored. Removes are collected only while the path runs through a chosen branch: from
    /// a fork with a chosen child until a later fork with no choice and more than one competing
    /// child, so a Remove below a fork the person never chose cannot hide that fork. The path is
    /// followed again, keeping every child it already took, until the collected admissions stop
    /// growing; they only grow, so this ends.
    private static func follow(from root: SyncDigest, links: [SyncDigest: Link], children: [SyncDigest: [SyncDigest]],
                               chosen: Set<SyncDigest>, preferred: Set<SyncDigest>)
        -> ([SyncStatement], [Fork], Set<SyncDigest>) {
        var removed = Set<SyncDigest>()
        var preferred = preferred
        while true {
            var path = [links[root]!.statement]
            var forks = [Fork]()
            var ignored = Set<SyncDigest>()
            var targets = Set<SyncDigest>()
            var onChosenBranch = false
            var current = root
            while let candidates = children[current], !candidates.isEmpty {
                var next = candidates.count == 1 ? candidates[0] : nil
                if candidates.count > 1 {
                    let choice = candidates.first { chosen.contains($0) }
                    let kept = choice ?? candidates.first { preferred.contains($0) }
                    let competing = candidates.filter {
                        $0 == kept || chosen.contains($0) || !removed.contains(links[$0]!.statement.signer)
                    }
                    ignored.formUnion(Set(candidates).subtracting(competing))
                    if competing.count > 1 {
                        forks.append(Fork(predecessor: current, children: competing, followed: kept, isChosen: choice != nil))
                    }
                    if choice != nil {
                        onChosenBranch = true
                    } else if competing.count > 1 {
                        onChosenBranch = false
                    }
                    next = kept ?? (competing.count == 1 ? competing[0] : nil)
                }
                guard let next else { break }
                let statement = links[next]!.statement
                if onChosenBranch, let target = statement.removalTarget { targets.insert(target) }
                path.append(statement)
                current = next
            }
            if targets.isSubset(of: removed) { return (path, forks, ignored) }
            removed.formUnion(targets)
            preferred.formUnion(path.map(\.digest))
        }
    }
}

private extension SyncStatement {
    var removalTarget: SyncDigest? {
        if case .remove(let target, _, _, _, _) = body { return target }
        return nil
    }
}
