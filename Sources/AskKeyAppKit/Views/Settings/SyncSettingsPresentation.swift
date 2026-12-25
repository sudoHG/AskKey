import AskKeyDevices
import AskKeyVault
import Foundation

/// What Settings → Devices → Sync shows, row by row (credential-sync spec → Mac App and copy). A state that has nothing to
/// show has no row, and then there is no group.
struct SyncSettingsPresentation: Equatable {
    typealias Line = DevicesPresentation.Notice

    enum Row: Equatable {
        case intro(String)
        /// **Add a Mac to Sync…** and **Join a Synced Library…** of a Mac in no library.
        case start(isEnabled: Bool, beside: [SyncGroupButton] = [])
        /// What stops sync, then how far it is. `add` is **Add a Mac to Sync…**, or at a fork **Choose…**, and nil where the
        /// group has no such button.
        case status([Line], add: AddButton?)
        case member(Member)
        case begun(Line, stop: Line?, BegunButtons)
        /// What this Mac has to decide, with a button for each.
        case decisions([SyncDecisionRow])
        case notice(String, SyncSettingsActions.Dismissal, beside: [SyncGroupButton] = [])
        case text(String)
        case notSynced([BackupNameList])
        case setAside(String)
        /// What does not open or apply, with the names that are known.
        case unreadable(String, names: [String])
        case allowRemote(SyncAllowRemotePresentation)
        /// The status of a library that is gone. **Join a Synced Library…** stands beside **Start Over…**, on and off with it.
        case libraryGone([Line], startOver: SyncGroupButton)
        case question(String, [SyncGroupButton])
        case recoveryKey(String, [Line], [SyncGroupButton])
        /// The ways out of the library, in the last row.
        case library([SyncGroupButton])
    }

    struct AddButton: Equatable {
        let isEnabled: Bool
        /// The Mac list split: first the person chooses one.
        var choosesList = false
    }

    struct Member: Equatable {
        let id: SyncDigest
        let name: String
        /// Nil for a founder that is neither this Mac nor out of date.
        let detail: String?
        var removal: SyncMemberRemoval?
        /// Why its Remove did not get through.
        var failure: Line?
    }

    enum BegunButtons: Equatable {
        case none
        /// A small spinner.
        case working
        case cancel
        /// Of what is being cancelled already.
        case cancelAgain(isEnabled: Bool)
        case continueAdd(isEnabled: Bool)
        /// The Mac list split, so a join waits for the person's choice, and so does its end.
        case chooseList(canCancel: Bool)
        case reviewMerge
    }

    /// The line above the status, the most pressing first.
    enum Attention: Equatable {
        case libraryGone, needsNewerVersion, notResponding
        case frozen(SyncFreezeReason)
        case storageFull, storageFailing, syncDataUnreadable
    }

    let rows: [Row]

    init(_ values: SyncSettingsValues) {
        rows = switch values.state {
        case .undetermined: []
        case .storageUnavailable: [.status([Self.warning("Sync is unavailable: the library couldn't be updated.")], add: nil)]
        case .unreadable:
            [.status([Self.warning("This Mac's sync data couldn't be read.")], add: nil)] + Self.whileStopped(values)
        case .noLibrary, .unfinished, .ended: Self.outsideLibrary(values)
        case .waiting(let account): Self.waiting(account, values)
        case .running(nil): Self.membership(values, isStopped: false, isReasonSaid: false) + Self.whileStopped(values)
        case .running(let status?): Self.running(status, values)
        }
    }

    // MARK: In no library

    private static func outsideLibrary(_ values: SyncSettingsValues) -> [Row] {
        let intro = Row.intro(appLocalized("Keep the same credentials on your Macs. Each needs macOS 26 or later and the same Apple Account."))
        if let begun = values.begun, begun.step != .joining(.cancelled) {
            // Nothing here tries again by itself, so **Continue** is on whatever stops it.
            return [intro, row(begun, isMember: false, isStopped: false)] + decisions(values)
        }
        // What has begun is still being read, so nothing says yet that this Mac may begin something else.
        if values.state == .unfinished, values.begun == nil { return [] }
        var rows: [Row] = []
        let library = SyncLibraryPresentation(values)
        if let end = endNotice(values) {
            rows.append(.notice(end, .end, beside: values.state == .ended(.removed) ? library?.erase() ?? [] : []))
        }
        // What the others had done by then is still news.
        if values.state == .ended(.removed) { rows += notices(values, hasCaughtUp: false) }
        if let mac = values.declinedBy {
            rows.append(.notice(appLocalizedFormat("“%@” didn't add this Mac.", mac), .declined))
        }
        // The limit of paired devices is the phones' own.
        let canStart = DevicesPresentation.canPair(availability: values.availability, account: values.account,
                                                   deviceCount: 0, isPairing: values.isPairing)
        return rows + [intro, .start(isEnabled: canStart, beside: library?.restore(isEnabled: canStart) ?? [])] + decisions(values)
    }

    private static func decisions(_ values: SyncSettingsValues) -> [Row] {
        let rows = values.decisions.rows()
        return rows.isEmpty ? [] : [.decisions(rows)]
    }

    private static func endNotice(_ values: SyncSettingsValues) -> String? {
        guard !values.isEndDismissed else { return nil }
        switch values.state {
        case .ended(.removed):
            let own = values.admissions.first { $0.admission == values.ownAdmission }
            guard case .removed(let remover)? = own?.departure, let name = values.name(remover) else {
                return appLocalized("Sync has stopped.")
            }
            return appLocalizedFormat("“%@” removed this Mac from sync.", name)
        case .ended(.reset):
            return appLocalized("This Mac's identity was reset. Remove its old entry on another Mac.")
        default:
            return nil
        }
    }

    // MARK: A member

    private static func waiting(_ account: DeviceAccountStatus, _ values: SyncSettingsValues) -> [Row] {
        let line = line(account, values.availability)
        return (line.map { [.status([$0], add: nil)] } ?? []) + membership(values, isStopped: true, isReasonSaid: line != nil)
            + whileStopped(values)
    }

    /// While this Mac is a member and nothing syncs.
    private static func whileStopped(_ values: SyncSettingsValues) -> [Row] { SyncLibraryPresentation(values)?.whileStopped() ?? [] }

    private static func line(_ account: DeviceAccountStatus, _ availability: DeviceServicesAvailability) -> Line? {
        switch account {
        case .accountChanged: line(of: .otherAccount)
        case .noAccount, .restricted, .temporarilyUnavailable: line(of: .iCloud)
        // It lasts a moment, unless the device services are closed.
        case .unknown, .available: availability == .ready || availability == .loading ? nil : warning("Sync has stopped.")
        }
    }

    /// Whether sync stands still for a reason that does not pass in a moment, so that nobody waits for it in a sheet.
    static func isStopped(_ state: SyncServicesState, availability: DeviceServicesAvailability) -> Bool {
        switch state {
        case .running(let status?): attention(status) != nil
        case .waiting(let account): line(account, availability) != nil
        case .storageUnavailable, .unreadable, .ended: true
        case .undetermined, .noLibrary, .unfinished, .running(nil): false
        }
    }

    private static func running(_ status: SyncStatus, _ values: SyncSettingsValues) -> [Row] {
        let isFull = values.admissions.filter { $0.departure == nil }.count >= SyncChainState.memberLimit
        let attention = attention(status)
        var lines = attention.map { [Line(text: text($0), isWarning: true)] } ?? []
        lines += statusLines(status, listed: notSynced(status, values)).map { Line(text: $0, isWarning: false) }
        if isFull { lines.append(Line(text: appLocalized("Sync already has 8 Macs."), isWarning: false)) }
        // The first fetch.
        if lines.isEmpty { lines.append(Line(text: text(of: .library), isWarning: false)) }
        // This Mac keeps one enrollment at a time.
        let canAdd = attention == nil && !isFull && values.begun == nil && !values.isActing
        let button = attention == .frozen(.fork) ? AddButton(isEnabled: true, choosesList: true) : AddButton(isEnabled: canAdd)
        let library = SyncLibraryPresentation(values, status)
        return (library?.startOver(below: lines) ?? [.status(lines, add: button)])
            + membership(values, status, isStopped: attention != nil,
                         isReasonSaid: attention != nil || isFull && values.begun?.stop == .full) + details(status, values)
            + (values.allowRemote.map { [.allowRemote(SyncAllowRemotePresentation($0))] } ?? [])
            + (library.map { $0.recoveryKey() + $0.deleteAndLeave() } ?? [])
    }

    static func attention(_ status: SyncStatus) -> Attention? {
        if status.fetchFailure == .zoneMissing { return .libraryGone }
        if status.needsNewerVersion { return .needsNewerVersion }
        if status.fetchFailure == .notResponding { return .notResponding }
        if let freeze = status.freeze { return .frozen(freeze) }
        if status.isOverQuota { return .storageFull }
        if status.isStorageFailing { return .storageFailing }
        return status.isCounterMarkRefused ? .syncDataUnreadable : nil
    }

    private static func text(_ attention: Attention) -> String {
        switch attention {
        case .libraryGone: appLocalized("The synced library is gone from iCloud.")
        case .needsNewerVersion: text(of: .needsNewerVersion)
        case .notResponding: text(of: .notResponding)
        case .storageFull: appLocalized("iCloud storage is full. Changes are waiting.")
        case .storageFailing: appLocalized("Sync is unavailable: the library couldn't be updated.")
        case .syncDataUnreadable: appLocalized("This Mac's sync data couldn't be read.")
        case .frozen(.fork): text(of: .fork)
        // It ends by itself.
        case .frozen(.differs), .frozen(.ahead), .frozen(.unopened):
            appLocalized("This Mac may have been removed, or changes are being held back.")
        }
    }

    /// How far sync is. While content is held back it never says that this Mac is up to date.
    private static func statusLines(_ status: SyncStatus, listed: [SyncNotSyncedCredential]) -> [String] {
        var parts: [String] = []
        if status.freeze == nil, let date = status.lastSync {
            parts.append(appLocalizedFormat("Synced %@", DevicesPresentation.date(date, time: true)))
        }
        // Those below that go nowhere by themselves do not wait; one that is only slow does.
        let waiting = status.waitingCount - listed.filter { $0.reason != .timedOut }.count
        if waiting > 0 {
            parts.append(AppLanguage.localizedCount("%lld changes waiting to send", oneKey: "%lld change waiting to send",
                                                    count: waiting, language: AppLanguage.current))
        }
        var lines = parts.isEmpty ? [] : [parts.joined(separator: " · ")]
        let receivesNothing = status.fetchFailure == .zoneMissing || status.fetchFailure == .notResponding
        if status.isSlow, !receivesNothing { lines.append(appLocalized("Still receiving changes: the connection is slow.")) }
        return lines
    }

    /// The members, then what this Mac has begun, what it has to decide and what it is told until it dismisses it. Without
    /// the members none of it shows: a row with a button would be the group's only one (#299).
    private static func membership(_ values: SyncSettingsValues, _ status: SyncStatus? = nil, isStopped: Bool,
                                   isReasonSaid: Bool) -> [Row] {
        // A member gains its buttons and questions only while it syncs.
        let library = status.flatMap { SyncLibraryPresentation(values, $0) }
        let members = members(values, library, notUpdated: values.behind.union(status?.unreadableHeads ?? []))
        guard !members.isEmpty else { return [] }
        return members + (library.map { $0.departures() + $0.oldLibrary() } ?? [])
            + unfinishedAdd(values, isStopped: isStopped, isReasonSaid: isReasonSaid) + decisions(values)
            + notices(values, hasCaughtUp: status.map(hasCaughtUp) == true)
    }

    private static func notices(_ values: SyncSettingsValues, hasCaughtUp: Bool) -> [Row] {
        values.notices.filter { $0 != .restoredFromOlderCopy || hasCaughtUp }
            .compactMap { notice in text(notice, values).map { .notice($0, .notice(notice)) } }
    }

    /// The last fetch was complete, and nothing holds back what it brought.
    private static func hasCaughtUp(_ status: SyncStatus) -> Bool {
        attention(status) == nil && status.fetchFailure == nil && status.lastSync != nil && !status.isSlow
    }

    /// The founder first, then in the order of their Adds, as on every Mac.
    private static func members(_ values: SyncSettingsValues, _ library: SyncLibraryPresentation?,
                                notUpdated: Set<SyncDigest>) -> [Row] {
        values.admissions.filter { $0.departure == nil }.sorted { $0.position < $1.position }.map { entry in
            var details: [String] = []
            if entry.admission == values.ownAdmission { details.append(appLocalized("This Mac")) }
            if let adder = entry.signer.flatMap(values.name) {
                details.append(appLocalizedFormat("Added by %1$@ on %2$@", adder,
                                                  DevicesPresentation.date(entry.admittedAt, time: false)))
            }
            if notUpdated.contains(entry.admission) { details.append(appLocalized("Not updated yet")) }
            return .member(Member(id: entry.admission, name: entry.name,
                                  detail: details.isEmpty ? nil : details.joined(separator: " · "),
                                  removal: library?.removal(of: entry.admission), failure: library?.failure(of: entry.admission)))
        }
    }

    /// What only a status says, in the order of the specification.
    private static func details(_ status: SyncStatus, _ values: SyncSettingsValues) -> [Row] {
        var rows: [Row] = values.admissions.filter { status.missingChanges.contains($0.admission) }
            .sorted { $0.position < $1.position }.map { .text(text(of: .changes(from: $0.name))) }
        if status.newerFormatCount > 0 {
            rows.append(.text(AppLanguage.localizedCount("%lld changes need a newer Ask Key.",
                                                         oneKey: "%lld change needs a newer Ask Key.",
                                                         count: status.newerFormatCount, language: AppLanguage.current)))
        }
        let lists = SyncNotSyncedCredential.lists(notSynced(status, values))
        if !lists.isEmpty { rows.append(.notSynced(lists)) }
        if status.setAsideCount > 0 {
            rows.append(.setAside(AppLanguage.localizedCount(
                "%lld records couldn't be opened and may have been tampered with.",
                oneKey: "%lld record couldn't be opened and may have been tampered with.",
                count: status.setAsideCount, language: AppLanguage.current)))
        }
        if hasUnreadable(status) {
            let names = Set(status.unreadableItems.compactMap(\.credentialID)).compactMap { values.credentials[$0]?.name }
            rows.append(.unreadable(appLocalized("Some items couldn't be read or saved, so they don't sync."),
                                    names: SyncNotSyncedCredential.sorted(names)))
        }
        return rows
    }

    private static func hasUnreadable(_ status: SyncStatus) -> Bool {
        !status.failing.isEmpty || status.failedOfferCount > 0 || !status.unreadableItems.isEmpty
            || !status.unreadableHolds.isEmpty || status.unreadableSendCount > 0 || status.isBuildFailing
    }

    private static func text(_ notice: SyncMemberNotice, _ values: SyncSettingsValues) -> String? {
        switch notice {
        case .joined(let mac): values.name(mac).map { appLocalizedFormat("“%@” joined sync.", $0) }
        case .recoveryKeyChanged(let mac, _): values.name(mac).map { appLocalizedFormat("“%@” changed the recovery key.", $0) }
        case .restoredFromOlderCopy: appLocalized("This Mac was restored from an older copy and has caught up.")
        // The state says it (`endNotice`), or `declinedBy`.
        case .ended, .declined: nil
        }
    }

    /// A conflict has a row of its own (T16a), so what waits for one is not listed.
    private static func notSynced(_ status: SyncStatus, _ values: SyncSettingsValues) -> [SyncNotSyncedCredential] {
        status.notSynced.compactMap { id, reason in
            guard reason != .awaitsDecision, let label = values.credentials[id] else { return nil }
            return SyncNotSyncedCredential(name: label.name, reason: reason, deniedMapping: label.deniedMapping)
        }
    }

    // MARK: What has begun

    /// A member has no join, so only an Add can stand below the members. It gives its own reason unless a line above the
    /// members has said why: that it is stopped is not enough.
    private static func unfinishedAdd(_ values: SyncSettingsValues, isStopped: Bool, isReasonSaid: Bool) -> [Row] {
        guard var begun = values.begun else { return [] }
        if case .joining = begun.step { return [] }
        let stops = isStopped || begun.stop != nil || values.isActing
        if isReasonSaid { begun.stop = nil }
        return [row(begun, isMember: true, isStopped: stops)]
    }

    private static func row(_ begun: SyncBegun, isMember: Bool, isStopped: Bool) -> Row {
        let (text, buttons): (String, BegunButtons) = switch begun.step {
        case .adding(let mac): (appLocalizedFormat("“%@” isn't added yet.", mac), .continueAdd(isEnabled: !isStopped))
        // Nothing asks CloudKit again by itself before this Mac is a member, so **Continue** is on whatever has stopped it.
        case .founding(let isRunning): (foundingText, isRunning ? .working : .continueAdd(isEnabled: true))
        case .joining(.waiting(let wait)): (self.text(of: wait), begun.stop == .fork ? .chooseList(canCancel: true) : .cancel)
        case .joining(.planReady(let mac)): (appLocalizedFormat("“%@” added this Mac.", mac), .reviewMerge)
        case .cancellingAdd: (appLocalized("Cancelling…"), isMember ? .none : .cancelAgain(isEnabled: !begun.isCancelling))
        case .joining(.cancelled): (appLocalized("Cancelling…"), .none)
        case .joining(.leaving): (appLocalized("Cancelling…"), begun.stop == .fork ? .chooseList(canCancel: false) : .none)
        }
        return .begun(Line(text: text, isWarning: false), stop: begun.stop.map(line(of:)), buttons)
    }

    // MARK: Sentences that the sheets share

    static var foundingText: String { appLocalized("The synced library isn't in iCloud yet.") }

    static func text(of wait: SyncJoinWait) -> String {
        switch wait {
        case .add: appLocalized("Waiting for the other Mac")
        case .library: appLocalized("Getting the library…")
        case .changes(let mac): appLocalizedFormat("Changes from “%@” haven't arrived.", mac)
        case .merge: appLocalized("Merging…")
        }
    }

    static func text(of stop: SyncStop) -> String {
        switch stop {
        case .otherAccount: appLocalized("This Mac uses a different Apple Account, so sync stopped.")
        case .iCloud: appLocalized("Sync is waiting for iCloud.")
        case .needsNewerVersion: appLocalized("This library needs a newer Ask Key.")
        case .notResponding: appLocalized("Sync stopped responding. Quit and reopen Ask Key.")
        case .identityUnusable: PairingSheetPresentation.endMessage(.identityUnusable)
        case .storageFull: appLocalized("iCloud storage is full. Changes are waiting.")
        case .libraryGone: appLocalized("The synced library is gone from iCloud.")
        case .full: appLocalized("Sync already has 8 Macs.")
        case .fork: appLocalized("Sync is paused: the Mac list split.")
        }
    }

    /// Waiting for iCloud passes by itself. The others need the person.
    static func line(of stop: SyncStop) -> Line {
        Line(text: text(of: stop), isWarning: stop != .iCloud)
    }

    private static func warning(_ text: String) -> Line {
        Line(text: appLocalized(text), isWarning: true)
    }
}

/// **Use Allow from other Macs** with its note, in the group, at a founder's consent and in the merge plan.
struct SyncAllowRemotePresentation: Equatable {
    let isOn: Bool
    let note: DevicesPresentation.Notice

    init(_ value: SyncAllowRemoteValue) {
        isOn = value.isOn
        note = switch value {
        case .on, .off: .init(text: Self.explanation, isWarning: false)
        case .missing, .refused, .otherLibrary:
            .init(text: appLocalized("This setting couldn't be read, so it's off."), isWarning: true)
        }
    }

    private static var explanation: String {
        appLocalized("A synced Allow lets a program an agent chooses use the credential without asking.")
    }
}

/// A credential that does not reach the other Macs, and why.
struct SyncNotSyncedCredential: Equatable {
    let name: String
    let reason: SyncNotSyncedReason
    /// For `invalid`: the mapping that agents can't have, if that is why.
    var deniedMapping: String?

    /// The credentials under the sentence that says why: first those the person can change, last those that only wait.
    static func lists(_ credentials: [SyncNotSyncedCredential]) -> [BackupNameList] {
        let mappings = Set(credentials.compactMap(\.mappingToChange))
        let toChange = sorted(mappings).map { mapping in
            list(id: "mapping-\(mapping)", appLocalizedFormat("Not synced: change the mapping %@.", mapping),
                 credentials.filter { $0.mappingToChange == mapping })
        }
        let tooLarge = credentials.filter { credential in
            switch credential.reason {
            case .tooLarge, .refused: true
            case .invalid: credential.deniedMapping == nil
            case .awaitsDecision, .timedOut: false
            }
        }
        return (toChange + [
            list(id: "too-large", appLocalized("Not synced: too large."), tooLarge),
            list(id: "slow", appLocalized("Not synced yet: the connection is too slow."),
                 credentials.filter { $0.reason == .timedOut }),
        ]).filter { !$0.names.isEmpty }
    }

    static func sorted(_ names: some Sequence<String>) -> [String] {
        names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var mappingToChange: String? { reason == .invalid ? deniedMapping : nil }

    private static func list(id: String, _ title: String, _ credentials: [SyncNotSyncedCredential]) -> BackupNameList {
        BackupNameList(id: id, title: title, names: sorted(credentials.map(\.name)))
    }
}
