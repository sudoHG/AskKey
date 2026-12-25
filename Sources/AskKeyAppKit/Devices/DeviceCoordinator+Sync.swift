/// Credential sync shares the device services' gate, account and identity, and `SyncServices` owns it. Whatever may start or
/// end it comes through here: a change of the gate, an account check, the services opening or failing to at a launch or a
/// visit to Settings, and the end of a founding or a join. `stopServices` closes it.
extension DeviceCoordinator {
    func updateSync() {
        sync?.update(identity: services?.ownIdentity, account: account, accountName: services?.messengerAccount)
        syncJoin?.update()
        syncRestore?.accountMayHaveChanged()
    }

    /// The management window was opened, which fetches the library of a member.
    package func managementWindowDidOpen() { sync?.managementWindowOpened() }
}
