import Foundation

/// Epoch ranges and the epochs in use (credential-sync spec → Membership statements → New
/// epochs; Admissions, epochs and eligibility). Epochs start at 1 with Found, and every Remove,
/// Rotate, and Recovery action 2 or 3 raises the newest by one.
extension SyncChainState {
    /// An admission's epoch range: from the newest epoch at its admission to the newest before
    /// it ended, or while it is current to the newest. Ranges come from the chain alone, so every
    /// Mac computes the same ones.
    public func epochRange(of admission: SyncDigest) -> ClosedRange<UInt32>? {
        self.admission(admission).map { $0.firstEpoch...($0.departure?.lastEpoch ?? newestEpoch) }
    }

    /// The epochs an issued envelope holds: the newest and every epoch that wraps a current item
    /// or a current member's head as the issuer last fetched them, ascending. Departed members'
    /// heads do not count, and an epoch above the newest is not the issuer's to seal.
    ///
    /// - `itemWrapEpochs`: the wrap epoch of each current item.
    /// - `headEpochs`: each member's last head epoch, by admission.
    public func epochsInUse(itemWrapEpochs: some Sequence<UInt32>, headEpochs: [SyncDigest: UInt32]) -> [UInt32] {
        var epochs: Set<UInt32> = [newestEpoch]
        epochs.formUnion(itemWrapEpochs)
        epochs.formUnion(headEpochs.filter { isMember($0.key) }.values)
        return epochs.filter { (1...newestEpoch).contains($0) }.sorted()
    }

    /// Whether an envelope may hold these epochs once its statement is applied: at least the
    /// newest, none above it, and none below 1. A Found's envelope holds exactly epoch 1.
    public func acceptsEnvelopeEpochs(_ epochs: some Sequence<UInt32>) -> Bool {
        let epochs = Set(epochs)
        return epochs.contains(newestEpoch) && epochs.allSatisfy { (1...newestEpoch).contains($0) }
    }
}

extension SyncChain {
    /// Whether an opened envelope that a valid statement lists holds acceptable epochs: those
    /// `acceptsEnvelopeEpochs` allows in the state after that statement.
    public func acceptsEnvelopeEpochs(_ epochs: some Sequence<UInt32>, listedBy digest: SyncDigest) -> Bool {
        state(after: digest)?.acceptsEnvelopeEpochs(epochs) ?? false
    }
}
