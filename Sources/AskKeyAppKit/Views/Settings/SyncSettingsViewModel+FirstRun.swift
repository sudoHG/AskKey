import Foundation

/// **Join a Synced Library…** and **Restore from iCloud…** on the first-run page (credential-sync spec → Joining and the merge
/// plan, Recovery key, rotation and restore).
extension SyncSettingsViewModel {
    var isOfferedAtFirstRun: Bool { Self.isOfferedAtFirstRun(in: state) }

    /// While this Mac is in no library. An unfinished join counts too: a Mac without credentials is back on that page when its
    /// management session ends, and has no other way to its join.
    static func isOfferedAtFirstRun(in state: SyncServicesState) -> Bool {
        switch state {
        case .undetermined, .noLibrary, .unfinished, .ended: true
        case .running, .waiting, .storageUnavailable, .unreadable: false
        }
    }

    var offersRestoreAtFirstRun: Bool { Self.offersRestoreAtFirstRun(in: state) }

    /// Nothing can be restored while something is unfinished.
    static func offersRestoreAtFirstRun(in state: SyncServicesState) -> Bool { state != .unfinished && isOfferedAtFirstRun(in: state) }

    func joinFromFirstRun(in window: VaultViewModel, _ navigation: ManagementNavigation) async {
        guard await unlock(window) else { return }
        (wantsToJoin, wantsToRestore) = (true, false)
        openGroup(in: window, navigation)
    }

    func restoreFromFirstRun(in window: VaultViewModel, _ navigation: ManagementNavigation) async {
        guard await unlock(window) else { return }
        (wantsToJoin, wantsToRestore) = (false, true)
        openGroup(in: window, navigation)
    }

    /// Both need the management session, which the first-run page has not opened. Without it nothing changes.
    private func unlock(_ window: VaultViewModel) async -> Bool {
        await window.unlockForManagement()
        return window.hasManagementSession
    }

    private func openGroup(in window: VaultViewModel, _ navigation: ManagementNavigation) {
        opensAtGroup = true
        navigation.route = .settings
        // The page of an empty library has no switch for it.
        if !window.hasCompletedOnboarding { window.completeOnboarding(enableLaunchAtLogin: window.onboardingLaunchAtLoginEnabled) }
    }

    /// A wish waits for the group's buttons, unless something has begun or this Mac is already a member.
    var canStartNow: Bool? {
        guard wantsToJoin || wantsToRestore, let window else { return nil }
        let values = values(in: window)
        switch values.state {
        case .running, .waiting: return false
        default: break
        }
        for row in SyncSettingsPresentation(values).rows {
            switch row {
            case .start(isEnabled: true, beside: _): return true
            case .begun: return false
            default: break
            }
        }
        return nil
    }

    func settleWish(_ canStart: Bool?, isManaging: Bool) {
        if isManaging, canStart == true {
            if wantsToRestore { restoreFromICloud() } else { joinLibrary() }
        } else if !isManaging || canStart == false, wantsToJoin || wantsToRestore {
            (wantsToJoin, wantsToRestore) = (false, false)
        }
    }
}
