import AskKeyVault
import Foundation

/// A founding that no Add belongs to (credential-sync spec → State machines → Founding): a cancelled Add whose Found got
/// through leaves one, and so do Start Over and a restore. It goes on only with the person there, through `SyncStartOver`,
/// which still has their consent if it stopped in this run of the App.
extension SyncSettingsViewModel {
    /// Nil unless one stands, or while an Add or a join has the row.
    var founding: SyncBegun? {
        guard isFounding else { return nil }
        return switch sync.foundingProgress {
        case .running: SyncBegun(step: .founding(isRunning: true))
        case .stopped(let error): SyncBegun(step: .founding(isRunning: false), stop: SyncStop(ofFounding: error))
        case nil: SyncBegun(step: .founding(isRunning: false))
        }
    }

    var showsFounding: Bool { if case .founding? = begun?.step { true } else { false } }

    /// **Continue** of what the group shows as begun.
    func continueBegun() async {
        guard showsFounding else { return await continueAdd() }
        guard mayOpen(), hasSession(), let startOver else { return }
        await act(.continueFounding) { await startOver.proceed() }
    }

    /// **Cancel**. If CloudKit has the library already, the founding goes on.
    func cancelFounding() async {
        guard mayOpen(), hasSession(), let startOver else { return }
        await act(.continueFounding) {
            // Without an answer it stays, and the row says why.
            if (try? await startOver.giveUp()) == false { await startOver.proceed() }
        }
    }
}

extension SyncStop {
    /// The row goes on once **Continue** is pressed, so whatever keeps it from iCloud is a wait. Nil if there is nothing to say.
    init?(ofFounding error: any Error) {
        switch SyncFailure(error) {
        case .stopped(let stop)?: self = stop
        case .refused(.device)?: self = .iCloud
        case .refused, .authenticationCancelled, .authenticationFailed, .other, nil: return nil
        }
    }
}
