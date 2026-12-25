import AskKeyDevices
import AskKeyVault

extension SyncFailure {
    /// Why a flow of the group did not get through. Nil for a fork and for any other freeze: the group says that itself (T16a),
    /// so the sheet or the question closes, and the flow with it.
    ///
    /// `SyncStop` is only for what it names: its other words promise that the action goes on by itself.
    init?(_ error: any Error) {
        switch error {
        case SyncCoordinatorError.forkOpen, SyncRecoveryKeyRefusal.frozen: return nil
        case SyncCoordinatorError.needsNewerVersion, SyncRecoveryKeyRefusal.needsNewerVersion: self = .stopped(.needsNewerVersion)
        case SyncCoordinatorError.notApplied, SyncCounterError.noCompleteFetch: self = .stopped(.iCloud)
        case let error as SyncTransportError: self.init(error)
        case let error as SyncUnavailable: self.init(error.state)
        case SyncStorageError.rowRefused, SyncStorageError.keychainValueRefused, SyncStorageError.writerMarkRegression:
            self = .refused(.unreadable)
        case DeviceIdentityError.authenticationCancelled: self = .authenticationCancelled
        case DeviceIdentityError.authenticationFailed, DeviceIdentityError.authenticationUnavailable: self = .authenticationFailed
        default: self = .other
        }
    }

    private init(_ error: SyncTransportError) {
        self = switch error {
        case .notResponding: .stopped(.notResponding)
        case .quotaExceeded: .stopped(.storageFull)
        case .zoneMissing: .stopped(.libraryGone)
        // The last does not say which account it is.
        case .networkUnavailable, .timedOut, .rateLimited, .accountUnavailable: .refused(.device(.iCloudUnavailable))
        case .cancelled, .recordMissing, .tooLarge, .stalePermit, .other: .other
        }
    }

    /// Nothing runs that the flow could go through.
    private init(_ state: SyncServicesState) {
        self = switch state {
        case .waiting(.accountChanged): .stopped(.otherAccount)
        case .waiting(let account): .refused(.device(.accountUnavailable(account)))
        case .unreadable: .refused(.unreadable)
        case .undetermined, .storageUnavailable, .noLibrary, .unfinished, .ended, .running: .other
        }
    }
}
