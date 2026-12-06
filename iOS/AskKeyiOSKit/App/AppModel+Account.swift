import AskKeyDevices
import Foundation

extension AppModel {
    // MARK: Account

    func restoreAccount(_ name: String?) {
        listAccount = name
        environment.localState.inboxPosition = name.map { InboxPosition(userRecordName: $0, token: nil) }
    }

    func watchAccount() {
        guard accountWatch == nil else { return }
        let access = deviceAccess
        let changes = environment.cloud.accountChanges { access.invalidateAccount(.accountChanged) }
        accountWatch = Task { [weak self] in
            for await _ in changes {
                guard let self else { return }
                self.accountChecked = false
                self.pairing?.abandonForAccountChange()
                Task { await self.refreshAccount() }
            }
        }
    }

    /// Compares the signed-in account with the stored one. After a change
    /// the old token and any pairing session are dropped. Adoption of the
    /// new account waits until the paired list is empty. Without an account,
    /// every paired Mac is unreachable until the person signs back in. A
    /// change, a sign-out or a restriction drops the stored requests,
    /// decisions and markers and deletes the history, even when no request
    /// is stored; the approval flags stay (ADR 0014 → Revocation).
    func refreshAccount() async {
        guard let services, let permit = await checkAccount(services) else { return }
        rebuildRequests()
        await prepareInbox(services, permit: permit)
    }

    /// The account part of `refreshAccount`. Returns true when an account is
    /// signed in, so the inbox is to be prepared; an inbox pass prepares it
    /// only after the tapped record's own fetch (#337).
    func checkAccount(_ services: DeviceServices) async -> DeviceSendPermit? {
        guard stage == .ready, self.services === services else { return nil }
        accountChecked = false
        let check = deviceAccess.beginRecheck()
        latestAccountCheck = check
        let state = await services.transport.accountState(storedUserRecordName: listAccount, onAuthenticationFailure: deviceAccess.accountProbeFailure(for: check))
        let permit: DeviceSendPermit? = deviceAccess.serialized {
            guard stage == .ready, self.services === services, deviceAccess.isCurrentCheck(check),
                  applyAccount(state, services: services, check: check) else { return nil }
            return try? deviceAccess.permit()
        }
        guard let permit else { return nil }
        do {
            try await services.messenger.resumePairingUndos(permit: permit)
            return self.services === services && permit.isValid ? permit : nil
        } catch {
            if self.services === services, latestAccountCheck == check, (try? deviceAccess.token()) == nil {
                accountChecked = false
                accountNotice = .unavailable
            }
            return nil
        }
    }

    private func applyAccount(_ state: CloudKitAccountState, services: DeviceServices, check: UInt64) -> Bool {
        accountChecked = true
        switch state {
        case .available(let name), .accountChanged(let name):
            if let listAccount, listAccount != name {
                dropAllApprovals()
                deleteHistory()
                pairing?.abandonForAccountChange()
                pairing = nil
                services.restartMessenger()
            }
            do {
                guard try deviceAccess.finishRecheck(check, account: name, verify: { try services.listStore.adoptAccount(name) }) else {
                    accountNotice = .previousAccount
                    return false
                }
                if listAccount != name { restoreAccount(name) }
                accountNotice = nil
                dropRevokedApprovals()
                restoreUnsubmittedChoices()
            } catch {
                accountNotice = .unavailable
                pairing?.abandonForAccountChange()
                return false
            }
        case .noAccount:
            deviceAccess.invalidateAccount(.accountUnavailable)
            pairing?.abandonForAccountChange()
            accountNotice = .signedOut
            dropAllApprovals()
            deleteHistory()
            return false
        case .restricted:
            deviceAccess.invalidateAccount(.accountUnavailable)
            pairing?.abandonForAccountChange()
            accountNotice = .restricted
            dropAllApprovals()
            deleteHistory()
            return false
        case .temporarilyUnavailable:
            deviceAccess.invalidateAccount(.accountUnavailable)
            pairing?.abandonForAccountChange()
            accountNotice = .unavailable
            return false
        }
        return true
    }

    /// Revoke in the error handler, before it suspends for a new account answer.
    func invalidateUnauthenticatedAccount(_ permit: DeviceSendPermit, services: DeviceServices) -> Bool {
        guard self.services === services, permit.invalidateFailingAccount() else { return false }
        accountChecked = false
        pairing?.abandonForAccountChange()
        return true
    }

    func prepareInbox(_ services: DeviceServices, permit: DeviceSendPermit) async {
        do {
            _ = try await services.transport.prepareInbox(permit: permit)
        } catch {
            AppLog.failure("Preparing the inbox", error)
        }
    }
}
