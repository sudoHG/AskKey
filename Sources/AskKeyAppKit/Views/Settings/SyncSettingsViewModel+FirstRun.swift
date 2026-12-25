import Foundation

/// **Join a Synced Library…** on the first-run page (credential-sync spec → Joining and the merge plan).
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

    /// A join needs the management session, which the first-run page has not opened. Without it nothing changes.
    func joinFromFirstRun(in window: VaultViewModel, _ navigation: ManagementNavigation) async {
        await window.unlockForManagement()
        guard window.hasManagementSession else { return }
        (wantsToJoin, opensAtGroup) = (true, true)
        navigation.route = .settings
        // The page of an empty library has no switch for it.
        if !window.hasCompletedOnboarding { window.completeOnboarding(enableLaunchAtLogin: window.onboardingLaunchAtLoginEnabled) }
    }

    /// For a wish to join: whether the group's button is on, or something stands there that has begun. Nil without a wish, and
    /// as long as neither is so.
    var canJoinNow: Bool? {
        guard wantsToJoin, let window else { return nil }
        for row in SyncSettingsPresentation(values(in: window)).rows {
            switch row {
            case .start(isEnabled: true, beside: _): return true
            case .begun: return false
            default: break
            }
        }
        return nil
    }

    func settleWish(_ canJoin: Bool?, isManaging: Bool) {
        if isManaging, canJoin == true {
            joinLibrary()
        } else if wantsToJoin, !isManaging || canJoin == false {
            wantsToJoin = false
        }
    }
}
