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
        case let obstacle as SyncRemovalObstacle: self.init(obstacle)
        case let obstacle as SyncLeaveObstacle: self.init(obstacle)
        case let obstacle as SyncLibraryObstacle: self.init(obstacle)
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

    /// Nor is there a word for a Mac that is no member any more: there is nothing left to remove.
    private init?(_ obstacle: SyncRemovalObstacle) {
        switch obstacle {
        case .forkOpen, .notMember: return nil
        case .needsNewerVersion: self = .stopped(.needsNewerVersion)
        // A quit has cut off a Remove with a new key. **Remove…** begins it anew.
        case .interrupted: self = .other
        case .unavailable(let state): self.init(state)
        case .failed(let error): self.init(error)
        }
    }

    private init?(_ obstacle: SyncLeaveObstacle) {
        switch obstacle {
        case .forkOpen, .cannotGoOn(.frozen): return nil
        case .notFetched: self = .stopped(.iCloud)
        case .cannotGoOn(.otherAccount): self = .stopped(.otherAccount)
        case .cannotGoOn(.noAccount): self = .refused(.device(.accountUnavailable(.noAccount)))
        case .cannotGoOn(.storageFull): self = .stopped(.storageFull)
        case .cannotGoOn(.needsNewerVersion): self = .stopped(.needsNewerVersion)
        case .cannotGoOn(.libraryGone): self = .stopped(.libraryGone)
        case .cannotGoOn(.counterMarkRefused), .cannotGoOn(.unreadable): self = .refused(.unreadable)
        case .unavailable(let state): self.init(state)
        case .headNotSaved: self = .other
        case .failed(let error): self.init(error)
        }
    }

    private init?(_ obstacle: SyncLibraryObstacle) {
        switch obstacle {
        // The group shows the library again.
        case .notGone: return nil
        case .unavailable(let state): self.init(state)
        case .failed(let error): self.init(error)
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
