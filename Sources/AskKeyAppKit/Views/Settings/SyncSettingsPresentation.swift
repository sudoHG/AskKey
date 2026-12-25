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
        case start(isEnabled: Bool)
        /// What stops sync, then how far it is. `add` is **Add a Mac to Sync…**, and nil where the group has no such button.
        case status([Line], add: AddButton?)
        case member(Member)
        case begun(Line, stop: Line?, BegunButtons)
        case notice(String, SyncSettingsActions.Dismissal)
        case text(String)
        case notSynced([BackupNameList])
        case setAside(String)
        /// What does not open or apply, with the names that are known.
        case unreadable(String, names: [String])
        case allowRemote(SyncAllowRemotePresentation)
    }

    struct AddButton: Equatable {
        let isEnabled: Bool
    }

    struct Member: Equatable {
        let id: SyncDigest
        let name: String
        /// Nil for a founder that is neither this Mac nor out of date.
        let detail: String?
    }

    enum BegunButtons: Equatable {
        case none
        case cancel
        case continueAdd(isEnabled: Bool)
        case reviewMerge
    }

    /// The line above the status, the most pressing first.
    enum Attention: Equatable {
        case libraryGone, needsNewerVersion, notResponding, storageFull, storageFailing, syncDataUnreadable
        /// T16a gives it its words and **Choose…**, and decides where it stands in this order.
        case frozen(SyncFreezeReason)
    }

    let rows: [Row]

    init(_ values: SyncSettingsValues) {
        rows = switch values.state {
        case .undetermined: []
        case .storageUnavailable: [.status([Self.warning("Sync is unavailable: the library couldn't be updated.")], add: nil)]
        case .unreadable: [.status([Self.warning("This Mac's sync data couldn't be read.")], add: nil)]
        case .noLibrary, .unfinished, .ended: Self.outsideLibrary(values)
        case .waiting(let account): Self.waiting(account, values)
        case .running(nil): Self.membership(values, isStopped: false, isReasonSaid: false)
        case .running(let status?): Self.running(status, values)
        }
    }

    // MARK: In no library

    private static func outsideLibrary(_ values: SyncSettingsValues) -> [Row] {
        let intro = Row.intro(appLocalized("Keep the same credentials on your Macs. Each needs macOS 26 and the same Apple Account."))
        if let begun = values.begun, begun.step != .joining(.cancelled) {
            return [intro, row(begun, isStopped: begun.stop != nil)]
        }
        // What has begun is still being read, so nothing says yet that this Mac may begin something else.
        if values.state == .unfinished, values.begun == nil { return [] }
        var rows: [Row] = []
        if let end = endNotice(values) { rows.append(.notice(end, .end)) }
        if let mac = values.declinedBy {
            rows.append(.notice(appLocalizedFormat("“%@” didn't add this Mac.", mac), .declined))
        }
        // The limit of paired devices is the phones' own.
        let canStart = DevicesPresentation.canPair(availability: values.availability, account: values.account,
                                                   deviceCount: 0, isPairing: values.isPairing)
        return rows + [intro, .start(isEnabled: canStart)]
    }

    private static func endNotice(_ values: SyncSettingsValues) -> String? {
        guard !values.isEndDismissed else { return nil }
        switch values.state {
        case .ended(.removed):
            let own = values.admissions.first { $0.digest == values.ownAdmission }
            guard case .removed(let remover, _)? = own?.departure?.cause, let name = values.name(remover) else {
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
        let line: Line? = switch account {
        case .accountChanged: Self.line(of: .otherAccount)
        case .noAccount, .restricted, .temporarilyUnavailable: Self.line(of: .iCloud)
        // It lasts a moment, unless the device services are closed.
        case .unknown, .available:
            values.availability == .ready || values.availability == .loading ? nil : warning("Sync has stopped.")
        }
        return (line.map { [.status([$0], add: nil)] } ?? []) + membership(values, isStopped: true, isReasonSaid: line != nil)
    }

    private static func running(_ status: SyncStatus, _ values: SyncSettingsValues) -> [Row] {
        let isFull = values.admissions.filter(\.isCurrent).count >= SyncChainState.memberLimit
        let attention = attention(status)
        let reason = attention.flatMap { text($0) }
        var lines = reason.map { [Line(text: $0, isWarning: true)] } ?? []
        lines += statusLines(status, listed: notSynced(status, values)).map { Line(text: $0, isWarning: false) }
        if isFull { lines.append(Line(text: appLocalized("Sync already has 8 Macs."), isWarning: false)) }
        // The first fetch. A freeze has its own words (T16a).
        if lines.isEmpty, status.freeze == nil { lines.append(Line(text: text(of: .library), isWarning: false)) }
        // This Mac keeps one enrollment at a time.
        let canAdd = attention == nil && !isFull && values.begun == nil
        return [.status(lines, add: AddButton(isEnabled: canAdd))]
            + membership(values, status, isStopped: attention != nil, isReasonSaid: reason != nil) + details(status, values)
            + [.allowRemote(SyncAllowRemotePresentation(values.allowRemote))]
    }

    static func attention(_ status: SyncStatus) -> Attention? {
        if status.fetchFailure == .zoneMissing { return .libraryGone }
        if status.needsNewerVersion { return .needsNewerVersion }
        if status.fetchFailure == .notResponding { return .notResponding }
        if status.isOverQuota { return .storageFull }
        if status.isStorageFailing { return .storageFailing }
        if status.isCounterMarkRefused { return .syncDataUnreadable }
        return status.freeze.map(Attention.frozen)
    }

    private static func text(_ attention: Attention) -> String? {
        switch attention {
        case .libraryGone: appLocalized("The synced library is gone from iCloud.")
        case .needsNewerVersion: text(of: .needsNewerVersion)
        case .notResponding: text(of: .notResponding)
        case .storageFull: appLocalized("iCloud storage is full. Changes are waiting.")
        case .storageFailing: appLocalized("Sync is unavailable: the library couldn't be updated.")
        case .syncDataUnreadable: appLocalized("This Mac's sync data couldn't be read.")
        case .frozen: nil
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

    /// The members, then what this Mac has begun and what it is told until it dismisses it. Without the members none of it
    /// shows: a row with a button would be the group's only one (#299).
    private static func membership(_ values: SyncSettingsValues, _ status: SyncStatus? = nil, isStopped: Bool,
                                   isReasonSaid: Bool) -> [Row] {
        let members = members(values, notUpdated: values.behind.union(status?.unreadableHeads ?? []))
        guard !members.isEmpty else { return [] }
        return members + unfinishedAdd(values, isStopped: isStopped, isReasonSaid: isReasonSaid)
            + values.notices.compactMap { notice in text(notice, values).map { .notice($0, .notice(notice)) } }
    }

    /// The founder first, then in the order of their Adds, as on every Mac.
    private static func members(_ values: SyncSettingsValues, notUpdated: Set<SyncDigest>) -> [Row] {
        values.admissions.filter(\.isCurrent).sorted { $0.position < $1.position }.map { admission in
            var details: [String] = []
            if admission.digest == values.ownAdmission { details.append(appLocalized("This Mac")) }
            if let adder = admission.addedBy.flatMap(values.name) {
                details.append(appLocalizedFormat("Added by %1$@ on %2$@", adder,
                                                  DevicesPresentation.date(admission.admittedAt, time: false)))
            }
            if notUpdated.contains(admission.digest) { details.append(appLocalized("Not updated yet")) }
            return .member(Member(id: admission.digest, name: admission.member.displayName,
                                  detail: details.isEmpty ? nil : details.joined(separator: " · ")))
        }
    }

    /// What only a status says, in the order of the specification.
    private static func details(_ status: SyncStatus, _ values: SyncSettingsValues) -> [Row] {
        var rows: [Row] = values.admissions.filter { status.missingChanges.contains($0.digest) }.sorted { $0.position < $1.position }
            .map { .text(text(of: .changes(from: $0.member.displayName))) }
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

    private static func text(_ notice: SyncNotice, _ values: SyncSettingsValues) -> String? {
        switch notice {
        case .joined(let mac): values.name(mac).map { appLocalizedFormat("“%@” joined sync.", $0) }
        case .recoveryKeyChanged(let mac): values.name(mac).map { appLocalizedFormat("“%@” changed the recovery key.", $0) }
        case .restoredFromOlderCopy: appLocalized("This Mac was restored from an older copy and has caught up.")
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
        guard var begun = values.begun, case .adding = begun.step else { return [] }
        let stops = isStopped || begun.stop != nil
        if isReasonSaid { begun.stop = nil }
        return [row(begun, isStopped: stops)]
    }

    private static func row(_ begun: SyncBegun, isStopped: Bool) -> Row {
        let (text, buttons): (String, BegunButtons) = switch begun.step {
        case .adding(let mac): (appLocalizedFormat("“%@” isn't added yet.", mac), .continueAdd(isEnabled: !isStopped))
        case .joining(.waiting(let wait)): (self.text(of: wait), .cancel)
        case .joining(.planReady(let mac)): (appLocalizedFormat("“%@” added this Mac.", mac), .reviewMerge)
        case .joining(.cancelled), .joining(.leaving): (appLocalized("Cancelling…"), .none)
        case .joining(.leaveFailed): (appLocalized("Couldn't leave. Remove this Mac from another Mac."), .none)
        }
        // Only the person can end this one, on another Mac.
        return .begun(Line(text: text, isWarning: begun.step == .joining(.leaveFailed)), stop: begun.stop.map(line(of:)), buttons)
    }

    // MARK: Sentences that the sheets share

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
