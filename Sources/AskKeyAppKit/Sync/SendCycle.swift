import Foundation

/// The send cycle (credential-sync spec → Sending → Schedule, Send order): a fetch, and then one batch after another until
/// nothing is left that may go now. One cycle runs at a time. It is not one operation of the coordinator's but many, so an
/// append, a fetch that is due or another change comes between two batches and not after the last.
extension SyncSchedule {
    /// This Mac has something new to send. A cycle that runs takes it along: each of its batches reads the queue again. So
    /// does the one that follows the fetch that runs. Otherwise one starts at once, and changes that come together share it.
    /// While a wait is on, its fetch reads nothing and comes again at the wait's end. What runs may have to end for it, which
    /// the coordinator decides.
    func localChange() async {
        guard !isStopped else { return }
        hasChange = true
        if cycle != nil {
            sendsAgain = true
        } else if !isFetching {
            _ = start(beforeSend: true)
        }
        await coordinator.noteChange()
        onStatusChange()
    }

    /// A fetch has succeeded, so what it leaves to send may go. Whether that is anything, the coordinator knows.
    func startSending() {
        guard !isStopped else { return }
        guard cycle == nil else { return sendsAgain = true }
        cycle = Task { await send() }
    }

    /// The fetch of a change failed. Where a wait is the reason, another one comes at the end of each wait until one has
    /// succeeded, and not only with the next scheduled one.
    func retryChange() {
        guard hasChange, coordinator.isWaiting(at: clock.now()) else { return }
        want(at: clock.now(), beforeSend: true)
    }

    private func send() async {
        repeat {
            (sendsAgain, hasChange) = (false, false)
            // One that throws has lost its permit, or its storage: the next fetch says what may go.
            while !isStopped, (try? await coordinator.sendBatch()) == true {
                // What it has confirmed counts in the progress of an upload.
                onStatusChange()
            }
        } while sendsAgain && !isStopped
        cycle = nil
        onStatusChange()
        // What is due and has to wait, for CloudKit or as a head does, goes after another fetch at that time.
        if !isStopped, let time = await coordinator.nextSend { want(at: time, beforeSend: true) }
    }
}
