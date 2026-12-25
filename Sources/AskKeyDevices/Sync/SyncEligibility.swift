import Foundation

/// Whether a version counts, decided from the chain and the final heads its Leaves name, with no
/// I/O (credential-sync spec → Admissions, epochs and eligibility; Receiving, step 4).
///
/// A version is eligible if its writer's admission resolves on the chain, its pair verifies
/// under that admission's card, its `firstEpoch` lies in the admission's range and does not
/// exceed the record's wrap epoch, and one of these holds: the admission is current; the Remove
/// that ended it, or the Rotate that lists its Leave, lists the version; or it ended with a
/// Leave whose final head lists the version's vector and digest.
public struct SyncEligibility: Sendable {
    public enum Grounds: Hashable, Sendable {
        /// The writer's admission is current.
        case current
        /// The Remove that ended the admission, or the Rotate that lists its Leave, lists it.
        case listed
        /// The admission ended with a Leave whose final head lists its vector and digest.
        case finalHead
    }

    /// A check whose failure sets the record aside rather than holding it.
    public enum Refusal: Hashable, Sendable {
        case wrongLibrary
        /// The writer's admission is no Found or Add on the followed chain.
        case unknownWriter
        /// The admission's card is not the writer device's.
        case wrongWriter
        case badSignature
        /// `firstEpoch` is outside the admission's epoch range or above the wrap epoch.
        case epochOutsideRange
    }

    public enum Verdict: Hashable, Sendable {
        case eligible(Grounds)
        /// A leaver's version its final head does not name, kept unapplied until the Rotate that
        /// lists the Leave decides it.
        case staged
        /// A version from an ended admission that is not eligible, or one already held: held
        /// for the person to keep or discard.
        case held
        case setAside(Refusal)
    }

    public let state: SyncChainState
    /// Each accepted final head's version list, by the leaver's admission.
    private let finalHeads: [SyncDigest: Set<SyncHead.Version>]
    private var departureExclusions: Set<SyncDigest>

    /// - `finalHeads`: heads this Mac opened. Only a head that a Leave on the chain names counts
    ///   (`isFinalHead`); a Mac that cannot open one, such as one that joined after its epoch
    ///   retired, passes none and holds what no Rotate lists.
    /// - `departureExclusions`: digests of the versions this Mac already holds from ended admissions,
    ///   never those held for another reason, such as a name collision or a newer format. Exclusions are
    ///   final: a version held at one departure never becomes eligible through a later statement or head, and
    ///   it stays held where a choice at a fork leaves its writer or its epoch out of the chain.
    public init(state: SyncChainState, finalHeads: [SyncHead] = [], departureExclusions: Set<SyncDigest> = []) {
        self.state = state
        var heads = [SyncDigest: Set<SyncHead.Version>]()
        for head in finalHeads {
            if let admission = Self.leaver(namedBy: head, in: state) { heads[admission] = Set(head.versions) }
        }
        self.finalHeads = heads
        self.departureExclusions = departureExclusions
    }

    /// The same view with `digests` among its exclusions.
    public func excluding(_ digests: some Sequence<SyncDigest>) -> SyncEligibility {
        var view = self
        view.departureExclusions.formUnion(digests)
        return view
    }

    /// The head is the one a Leave on the chain names: the leaver's exact head ID, admission,
    /// counter and digest, signed by the leaver's card. A Leave with counter 0 names no head.
    public func isFinalHead(_ head: SyncHead) -> Bool { Self.leaver(namedBy: head, in: state) != nil }

    public func verdict(for version: SyncItemVersion, wrapEpoch: UInt32) -> Verdict {
        guard version.libraryID == state.libraryID else { return .setAside(.wrongLibrary) }
        // A digest covers everything that is signed, so one excluded names the version that verified when it was held.
        let isExcluded = departureExclusions.contains(version.digest)
        guard let admission = state.admission(version.writerAdmission) else { return isExcluded ? .held : .setAside(.unknownWriter) }
        guard admission.card.deviceID == version.writerDevice else { return .setAside(.wrongWriter) }
        guard version.hasValidSignature(from: admission.card) else { return .setAside(.badSignature) }
        if isExcluded { return .held }
        guard let range = state.epochRange(of: admission.digest), range.contains(version.firstEpoch),
              version.firstEpoch <= wrapEpoch else { return .setAside(.epochOutsideRange) }
        guard let departure = admission.departure else { return .eligible(.current) }
        let entry = SyncStatement.DepartedVersion(writerAdmission: admission.digest, itemID: version.itemID,
                                                  versionDigest: version.digest)
        if state.listedVersions(of: admission.digest).contains(entry) { return .eligible(.listed) }
        guard case .left = departure.cause else { return .held }
        let listing = SyncHead.Version(itemID: version.itemID, vector: version.vector, digest: version.digest)
        if finalHeads[admission.digest]?.contains(listing) == true { return .eligible(.finalHead) }
        // Until the Rotate, the leaver's other versions wait for it; with no member left to
        // append one, they are held.
        return departure.rotate == nil && !state.members.isEmpty ? .staged : .held
    }

    /// Whether a version this Mac accepted before counts no more, so that it is withdrawn (credential-sync spec →
    /// Freeze and branch choice → Choosing): it is held, or a choice at a fork left its writer or its epoch out of the
    /// chain. A current member's stays, whatever its epoch: that Mac writes it again.
    public func withdraws(_ version: SyncItemVersion, wrapEpoch: UInt32) -> Bool {
        switch verdict(for: version, wrapEpoch: wrapEpoch) {
        case .held: true
        case .setAside(.unknownWriter), .setAside(.epochOutsideRange): !state.isMember(version.writerAdmission)
        case .setAside, .staged, .eligible: false
        }
    }

    private static func leaver(namedBy head: SyncHead, in state: SyncChainState) -> SyncDigest? {
        guard head.libraryID == state.libraryID, let admission = state.admission(head.memberAdmission),
              case .left(_, let named?) = admission.departure?.cause, head.headID == admission.member.headID,
              head.counter == named.counter, head.digest == named.digest, head.hasValidSignature(from: admission.card)
        else { return nil }
        return admission.digest
    }
}

/// What a departed admission could read (credential-sync spec → Exposure; Removal → Credentials
/// to Change). A departed Mac whose range ended at epoch `L` could read every version first
/// written at or below `L`, including those from before it joined, which its Add envelope opened;
/// since a wrap epoch is never below `firstEpoch`, this covers every wrap it could open.
public struct SyncExposure: Hashable, Sendable {
    public let admission: SyncDigest
    /// `L`, the end of the admission's epoch range.
    public let lastEpoch: UInt32
    /// The Remove's lost-or-not answer; nil after a Leave, whose members ask it locally.
    public let answer: SyncStatement.Exposure?
    /// The Remove or Leave that ended the admission.
    public let statement: SyncDigest

    /// The departed Mac could read this version: first written at or below `L`, or its own.
    public func covers(_ version: SyncItemVersion) -> Bool {
        version.firstEpoch <= lastEpoch || version.writerAdmission == admission
    }

    /// A version replaces an exposed value only if first written above `L`.
    public func isReplacement(_ version: SyncItemVersion) -> Bool { version.firstEpoch > lastEpoch }
}

extension SyncChainState {
    /// One entry per departed admission, in chain order.
    public var exposures: [SyncExposure] {
        admissions.compactMap { admission in
            admission.departure.map { departure in
                let answer: SyncStatement.Exposure? = if case .removed(_, let exposure) = departure.cause { exposure } else { nil }
                return SyncExposure(admission: admission.digest, lastEpoch: departure.lastEpoch, answer: answer,
                                    statement: departure.statement)
            }
        }
    }
}
