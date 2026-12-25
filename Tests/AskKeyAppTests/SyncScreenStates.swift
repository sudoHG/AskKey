import AskKeyDevicesTestSupport
@testable import AskKeyVault
import Foundation
@testable import AskKeyAppKit
@testable import AskKeyDevices

/// Every state that the sync group and its two sheets are drawn in, by name (#499). All names and values are synthetic.
enum SyncScreenStates {
    static let studio = "Mac Studio", air = "MacBook Air", mini = "Mac mini"
    /// 64 characters, the longest that `DeviceDisplayName` keeps.
    static let longName = "Synthetic Mac with the longest name that a paired Mac can keep 1"
    static let synced = Date(timeIntervalSince1970: 1_798_190_000)
    static let joinerCode = PairingCode(value: 383_668), memberCode = PairingCode(value: 205_159)

    // MARK: Members

    static let card = try! DeviceCard.make(identity: SoftwareDeviceIdentity(), platform: .macOS, createdAt: synced)

    static let library = SyncID(rawValue: Data(repeating: 3, count: 16))!

    private static func device(_ index: Int) -> DeviceID { DeviceID(rawValue: Data(repeating: UInt8(index + 1), count: DeviceID.byteCount))! }

    static func digest(_ index: Int) -> SyncDigest { SyncDigest(rawValue: Data(repeating: UInt8(index + 1), count: 32))! }

    /// A chain in which the first name founds and adds the second, which adds the others. The same name is the same Mac.
    static func admissions(_ names: [String]) -> [SyncMemberList.Entry] {
        names.enumerated().map { index, name in
            SyncMemberList.Entry(library: library, admission: digest(index), device: device(names.firstIndex(of: name)!), name: name,
                                 admittedAt: synced.addingTimeInterval(TimeInterval(index - 12) * 86_400), position: UInt32(index),
                                 signer: index == 0 ? nil : digest(index == 1 ? 0 : 1), departure: nil, isOnPath: true)
        }
    }

    static func removed(_ admissions: [SyncMemberList.Entry], _ index: Int, by remover: Int) -> [SyncMemberList.Entry] {
        var admissions = admissions
        admissions[index].departure = .removed(by: digest(remover))
        return admissions
    }

    static func recoveryKeyChanged(by index: Int) -> SyncMemberNotice {
        .recoveryKeyChanged(by: digest(index), statement: digest(100 + index))
    }

    // MARK: The group

    static func status(_ change: (inout SyncStatus) -> Void = { _ in }) -> SyncStatus {
        var status = SyncStatus(account: .bound, hasFetched: true, isOverQuota: false, isSlow: false, lastSync: synced, needsNewerVersion: false,
                                newerFormatCount: 0, setAsideCount: 0, undecidedCount: 0, failing: [], failedOfferCount: 0,
                                unreadableItems: [], unreadableHeads: [], unreadableHolds: [], unreadableDepartureCount: 0,
                                isCounterMarkRefused: false, isStorageFailing: false, waitingCount: 0, repairCount: 0,
                                repeatedRepairCount: 0, membersBehind: [], olderEpochCount: 0, confirmedCount: 12, itemCount: 12,
                                notSynced: [:], unreadableSendCount: 0, isBuildFailing: false, missingChanges: [])
        change(&status)
        return status
    }

    static func values(_ state: SyncServicesState, _ change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        var values = SyncSettingsValues(state: state, availability: .ready, account: .available)
        change(&values)
        return values
    }

    /// A member of a library of three Macs, unless `change` says otherwise.
    static func member(_ status: SyncStatus?, _ change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        values(.running(status)) {
            ($0.admissions, $0.ownAdmission, $0.allowRemote) = (admissions([studio, air, mini]), digest(0), .on)
            change(&$0)
        }
    }

    static func waiting(_ account: DeviceAccountStatus, _ change: (inout SyncSettingsValues) -> Void = { _ in }) -> SyncSettingsValues {
        member(nil) {
            ($0.state, $0.account) = (.waiting(account), account)
            change(&$0)
        }
    }

    static func joining(_ step: SyncJoinStep, stop: SyncStop? = nil) -> SyncSettingsValues {
        values(.unfinished) { $0.begun = SyncBegun(step: .joining(step), stop: stop) }
    }

    static let labels: [String: SyncCredentialLabel] = [
        "a": .init(name: "Deploy Key", deniedMapping: "DYLD_INSERT_LIBRARIES"), "b": .init(name: "Service Account"),
        "c": .init(name: "Client Certificate"), "d": .init(name: "Model Archive"), "e": .init(name: "Staging Database"),
    ]

    static var notSynced: [String: SyncNotSyncedReason] {
        ["a": .invalid, "b": .tooLarge, "c": .refused, "d": .timedOut, "e": .awaitsDecision]
    }

    /// More names than the group lists without scrolling them.
    static func names(_ count: Int) -> [String: SyncCredentialLabel] {
        Dictionary(uniqueKeysWithValues: (1...count).map { ("\($0)", .init(name: String(format: "Synthetic Archive %02d", $0))) })
    }

    static func refused(_ count: Int) -> SyncStatus {
        status { $0.notSynced = names(count).mapValues { _ in .refused } }
    }

    static let eight = [studio, air, mini, "iMac", "Mac Pro", "Office Mac", "Travel Mac", "Test Mac"]

    static func group() -> [(name: String, values: SyncSettingsValues)] {
        [
            ("no library", values(.noLibrary)),
            ("no library, keys unusable", values(.noLibrary) { $0.availability = .identityUnusable }),
            ("left", values(.ended(.left))),
            ("removed by a Mac", values(.ended(.removed)) {
                ($0.admissions, $0.ownAdmission) = (removed(admissions([studio, air]), 1, by: 0), digest(1))
            }),
            ("removed, with other notices", values(.ended(.removed)) {
                ($0.admissions, $0.ownAdmission) = (removed(admissions([studio, air, mini]), 1, by: 0), digest(1))
                $0.notices = [.joined(digest(2)), recoveryKeyChanged(by: 0), .restoredFromOlderCopy]
            }),
            ("removed, dismissed", values(.ended(.removed)) { $0.isEndDismissed = true }),
            ("identity reset", values(.ended(.reset))),
            ("the Add never came", values(.noLibrary) { $0.declinedBy = studio }),
            ("storage unavailable", values(.storageUnavailable)),
            ("unreadable", values(.unreadable)),
            ("founding, not added yet", values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: air)) }),
            ("founding, stopped by iCloud", values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: air), stop: .iCloud) }),
            ("founding, storage full", values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: air), stop: .storageFull) }),
            ("founding, library gone", values(.unfinished) { $0.begun = SyncBegun(step: .adding(mac: air), stop: .libraryGone) }),
            ("founding, being cancelled", values(.unfinished) { $0.begun = SyncBegun(step: .cancellingAdd, stop: .iCloud) }),
            ("founding, asked again", values(.unfinished) { $0.begun = SyncBegun(step: .cancellingAdd, isCancelling: true) }),
            ("joining, waiting for the Add", joining(.waiting(.add))),
            ("joining, getting the library", joining(.waiting(.library))),
            ("joining, changes missing", joining(.waiting(.changes(from: studio)))),
            ("joining, plan ready", joining(.planReady(addedBy: studio))),
            ("joining, merging", joining(.waiting(.merge))),
            ("joining, another account", joining(.waiting(.library), stop: .otherAccount)),
            ("joining, update needed", joining(.waiting(.library), stop: .needsNewerVersion)),
            ("joining, not responding", joining(.waiting(.library), stop: .notResponding)),
            ("joining, library gone", joining(.waiting(.library), stop: .libraryGone)),
            ("joining, the Mac list split", joining(.waiting(.library), stop: .fork)),
            ("join taken back, no Add", joining(.cancelled)),
            ("join taken back, leaving", joining(.leaving)),
            ("join taken back, the Mac list split", joining(.leaving, stop: .fork)),
            ("waiting, another account", waiting(.accountChanged) { $0.notices = [recoveryKeyChanged(by: 1)] }),
            ("waiting for iCloud", waiting(.noAccount)),
            ("waiting for a moment", waiting(.unknown)),
            ("stopped for good", waiting(.unknown) { $0.availability = .identityUnusable }),
            ("member, status not read", member(nil)),
            ("member, synced", member(status())),
            ("member, changes to send", member(status { ($0.waitingCount, $0.isSlow) = (3, true) })),
            ("member, first fetch", member(status { $0.lastSync = nil })),
            ("library gone", member(status { $0.fetchFailure = .zoneMissing })),
            ("update needed", member(status { $0.needsNewerVersion = true })),
            ("not responding", member(status { $0.fetchFailure = .notResponding })),
            ("storage full", member(status { ($0.isOverQuota, $0.waitingCount) = (true, 1) })),
            ("storage failing", member(status { $0.isStorageFailing = true })),
            ("counter unreadable", member(status { $0.isCounterMarkRefused = true })),
            ("the list split", member(status { ($0.freeze, $0.waitingCount) = (.fork, 2) })),
            ("changes held back", member(status { ($0.freeze, $0.waitingCount) = (.ahead, 2) })),
            ("not updated yet", member(status { $0.unreadableHeads = [digest(2)] }) { $0.behind = [digest(1)] }),
            ("Add not ended", member(status()) { $0.begun = SyncBegun(step: .adding(mac: "iMac")) }),
            ("Add stopped by the keys", member(status()) {
                $0.begun = SyncBegun(step: .adding(mac: "iMac"), stop: .identityUnusable)
            }),
            ("Add stopped by 8 Macs", member(status()) {
                ($0.admissions, $0.begun) = (admissions(eight), SyncBegun(step: .adding(mac: "New Mac"), stop: .full))
            }),
            ("Add being cancelled", member(status()) { $0.begun = SyncBegun(step: .cancellingAdd) }),
            ("every notice at once", member(status { status in
                (status.waitingCount, status.notSynced) = (9, notSynced)
                (status.missingChanges, status.newerFormatCount, status.setAsideCount) = ([digest(1), digest(2)], 2, 1)
                status.unreadableItems = [.init(itemID: nil, credentialID: "e"), .init(itemID: nil, credentialID: nil)]
            }) {
                $0.credentials = labels
                $0.begun = SyncBegun(step: .adding(mac: "iMac"))
                $0.notices = [.joined(digest(2)), recoveryKeyChanged(by: 1), .restoredFromOlderCopy]
            }),
            ("8 names not synced", member(refused(8)) { $0.credentials = names(8) }),
            ("40 names not synced", member(refused(40)) { $0.credentials = names(40) }),
            ("Allow turned off", member(status()) { $0.allowRemote = .off }),
            ("Allow setting unreadable", member(status()) { $0.allowRemote = .refused }),
            ("eight members", member(status()) { $0.admissions = admissions(eight) }),
            ("names of 64 characters", member(status { ($0.unreadableHeads, $0.missingChanges) = ([digest(1)], [digest(1)]) }) {
                $0.admissions = admissions([longName, longName, longName])
                ($0.notices, $0.begun) = ([.joined(digest(2))], SyncBegun(step: .adding(mac: longName)))
            }),
        ]
    }

    // MARK: Add

    static func peer(_ name: String) -> PairingPeer {
        PairingPeer(deviceID: card.deviceID, platform: .macOS, displayName: name)
    }

    static func link(expiresAt: Date) -> SyncEnrollmentLink {
        let pairing = try! PairingQRPayload(sessionID: PairingSessionID(rawValue: Data(repeating: 7, count: 16))!,
                                            secret: Data(repeating: 9, count: 32), qrExpiry: expiresAt,
                                            initiatorID: card.deviceID, cardCommitment: Data(repeating: 5, count: 32))
        return SyncEnrollmentLink(pairing: pairing, libraryID: library)
    }

    static let result = SyncEnrollmentResult(
        libraryID: library, memberCard: card, memberDisplayName: studio,
        joinerCard: card, joinerDisplayName: air, transcript: digest(50), enrollmentTag: digest(51), deadline: synced,
        confirmation: SyncEnrollmentConfirmation(joinerID: card.deviceID, transcript: digest(50), signature: Data()),
        sealedConfirmation: nil)

    static func add(_ stage: SyncAddValues.Stage, founds: Bool = false, undecided: Int = 0, _ feedback: SyncSheetFeedback? = nil,
                    stop: SyncStop? = nil) -> SyncAddValues {
        SyncAddValues(stage: stage, founds: founds, undecidedCount: undecided, feedback: feedback, stop: stop)
    }

    static let ends: [PairingEndReason] = [
        .cancelled, .codeMismatch, .commitmentMismatch, .conflictingChallenge, .cancelledByPeer, .undoneByPeer, .secondRequest,
        .expired, .noChallenge, .deviceLimitReached, .keyConflict, .peerRemoved, .identityUnusable,
    ]

    /// The screens in the order in which a person sees them, then the ways they fail and end. `entry` is what is typed.
    static func addScreens(now: Date = Date()) -> [(name: String, values: SyncAddValues, entry: String)] {
        let link = link(expiresAt: now.addingTimeInterval(299))
        var copied = add(.pairing(.showingLink(link)))
        copied.hasCopied = true
        return [
            ("preparing", add(.preparing), ""),
            ("link", add(.pairing(.showingLink(link))), ""),
            ("link, copied", copied, ""),
            ("waiting", add(.pairing(.waitingForJoiner(peer: peer(air)))), ""),
            ("code 1, empty", add(.pairing(.enteringJoinerCode(peer: peer(air), attemptsRemaining: 3))), ""),
            ("code 1, typed", add(.pairing(.enteringJoinerCode(peer: peer(air), attemptsRemaining: 3))), "383 668"),
            ("code 1, wrong", add(.pairing(.enteringJoinerCode(peer: peer(air), attemptsRemaining: 2)),
                                  .pairing(.wrongCode(attemptsRemaining: 2))), ""),
            ("consent", add(.pairing(.consent(peer: peer(air)))), ""),
            ("consent, founder", add(.pairing(.consent(peer: peer(air))), founds: true), ""),
            ("consent, undecided changes", add(.pairing(.consent(peer: peer(air))), founds: true, undecided: 3), ""),
            ("consent, authenticating", add(.pairing(.consent(peer: peer(air))), founds: true, .authenticating), ""),
            ("consent, cancelled", add(.pairing(.consent(peer: peer(air))), founds: true, .pairing(.authenticationCancelled)), ""),
            ("consent, failed", add(.pairing(.consent(peer: peer(air))), .pairing(.authenticationFailed)), ""),
            ("code 2", add(.pairing(.showingMemberCode(memberCode, peer: peer(air)))), ""),
            ("uploading", add(.adding(mac: air, upload: .init(confirmed: 120, total: 1_000))), ""),
            ("adding", add(.adding(mac: air, upload: nil)), ""),
            ("adding, waiting for iCloud", add(.adding(mac: air, upload: nil), stop: .iCloud), ""),
            ("added", add(.added(mac: air)), ""),
            ("link expired", add(.linkExpired), ""),
            ("name of 64 characters", add(.pairing(.waitingForJoiner(peer: peer(longName)))), ""),
            ("consent, 64 characters", add(.pairing(.consent(peer: peer(longName))), founds: true, undecided: 12), ""),
            ("can't start: sync data", add(.refused(.unreadable)), ""),
            ("adding, stopped by the keys", add(.adding(mac: air, upload: nil), stop: .identityUnusable), ""),
            ("adding, storage full", add(.adding(mac: air, upload: nil), stop: .storageFull), ""),
            ("can't start: iCloud", add(.refused(.device(.iCloudUnavailable))), ""),
            ("can't start: update", add(.refused(.needsNewerVersion)), ""),
            ("can't start: 8 Macs", add(.refused(.full)), ""),
            ("can't start: still listed", add(.refused(.stillListed)), ""),
            ("can't start: keys", add(.refused(.device(.identityUnusable))), ""),
            ("can't start: no account", add(.refused(.device(.accountUnavailable(.noAccount)))), ""),
            ("can't start: another account", add(.refused(.device(.accountUnavailable(.accountChanged)))), ""),
            ("can't start: restricted", add(.refused(.device(.accountUnavailable(.restricted)))), ""),
            ("can't start: locked", add(.refused(.device(.managementRequired))), ""),
            ("can't start: no Secure Enclave", add(.refused(.device(.secureEnclaveUnavailable))), ""),
            ("can't start: keys not saved", add(.refused(.device(.storageUnavailable))), ""),
            ("can't start: keys not made", add(.refused(.device(.keyCreationFailed))), ""),
            ("can't start: anything else", add(.refused(.other)), ""),
            ("ended: cancelled", add(.pairing(.ended(.cancelled))), ""),
            ("ended: three wrong codes", add(.pairing(.ended(.codeMismatch))), ""),
            ("ended: expired", add(.pairing(.ended(.expired))), ""),
            ("ended: anything else", add(.pairing(.ended(.secondRequest))), ""),
        ]
    }

    // MARK: Join

    static func join(_ stage: SyncJoinValues.Stage, _ feedback: SyncSheetFeedback? = nil, stop: SyncStop? = nil,
                     usesAllowRemote: Bool = true) -> SyncJoinValues {
        SyncJoinValues(stage: stage, usesAllowRemote: usesAllowRemote, feedback: feedback, stop: stop)
    }

    /// A Mac with 9 credentials that joins a library of 14.
    static let plan = SyncMergePlanValues(
        added: 11, joining: 6, same: 3,
        renamed: [.init(old: "OpenAI API", new: "OpenAI API (MacBook Air)"), .init(old: "NAS", new: "NAS (MacBook Air)")],
        changed: [
            .init(name: "Cloudflare Token", settings: [.permission(on: .allowed, off: .ask)]),
            .init(name: "Staging Database", settings: [.group("Servers"), .expires(Date(timeIntervalSince1970: 1_798_761_600))]),
        ],
        notSynced: [.init(name: "Deploy Key", reason: .invalid, deniedMapping: "DYLD_INSERT_LIBRARIES")])

    static let manyRenamed = SyncMergePlanValues(
        added: 1_000, joining: 1, same: 1,
        renamed: (1...40).map { .init(old: "Synthetic Service \($0)", new: "Synthetic Service \($0) (MacBook Air)") }
            + [.init(old: "Synthetic credential with a very long name that says exactly what it opens and where",
                     new: "Synthetic credential with a very long name that says exactly what it opens and where (MacBook Air)")],
        changed: [.init(name: "Synthetic credential with a very long name that says exactly what it opens and where",
                        settings: [.permission(on: .hidden, off: .hidden), .expires(synced), .group("Synthetic Production Servers"), .recycled])])

    static let longGroup = SyncMergePlanValues(
        added: 11, joining: 6, same: 3,
        changed: [
            .init(name: "Cloudflare Token", settings: [.permission(on: .allowed, off: .ask)]),
            .init(name: "Staging Database with a name that is long too", settings: [
                .permission(on: .allowed, off: .ask), .expires(synced),
                .group("Synthetic Production Servers of the Payment and Settlement Services in the Second Data Center"),
            ]),
        ])

    /// `link` is what is typed on the first screen.
    static func joinScreens() -> [(name: String, values: SyncJoinValues, link: String, entry: String)] {
        let text = link(expiresAt: synced).text
        let codes = SyncJoinValues.Stage.pairing(.showingJoinerCode(joinerCode, peer: peer(studio), attemptsRemaining: 3))
        return [
            ("link, empty", join(.link(nil)), "", ""),
            ("link, pasted", join(.link(nil)), text, ""),
            ("link, not a sync link", join(.link(.notALink)), "https://example.com/pair", ""),
            ("link, expired", join(.link(.expired)), text, ""),
            ("waiting for code 1", join(.pairing(.waitingForChallenge)), "", ""),
            ("both codes", join(codes), "", ""),
            ("code 2, typed", join(codes), "", "205 159"),
            ("both codes, authenticating", join(codes, .authenticating), "", ""),
            ("code 2, wrong", join(.pairing(.showingJoinerCode(joinerCode, peer: peer(studio), attemptsRemaining: 1)),
                                   .pairing(.wrongCode(attemptsRemaining: 1))), "", ""),
            ("authenticating", join(.pairing(.memberCodeAccepted(peer: peer(studio))), .authenticating), "", ""),
            ("authentication cancelled",
             join(.pairing(.memberCodeAccepted(peer: peer(studio))), .pairing(.authenticationCancelled)), "", ""),
            ("waiting for the Add", join(.waiting(.add)), "", ""),
            ("getting the library", join(.waiting(.library)), "", ""),
            ("changes missing", join(.waiting(.changes(from: studio))), "", ""),
            ("library, waiting for iCloud", join(.waiting(.library), stop: .iCloud), "", ""),
            ("library gone", join(.waiting(.library), stop: .libraryGone), "", ""),
            ("the Mac list split", join(.waiting(.library), stop: .fork), "", ""),
            ("plan", join(.plan(plan, isChanged: false)), "", ""),
            ("plan, without Allow", join(.plan(plan, isChanged: false), usesAllowRemote: false), "", ""),
            ("plan, changed", join(.plan(plan, isChanged: true)), "", ""),
            ("plan, authentication cancelled", join(.plan(plan, isChanged: false), .pairing(.authenticationCancelled)), "", ""),
            ("plan, waiting for iCloud", join(.plan(plan, isChanged: false), stop: .iCloud), "", ""),
            ("plan, a long group name", join(.plan(longGroup, isChanged: false)), "", ""),
            ("plan, nothing to list", join(.plan(SyncMergePlanValues(added: 12), isChanged: false)), "", ""),
            ("plan, one credential", join(.plan(SyncMergePlanValues(added: 1, joining: 1, same: 1), isChanged: false)), "", ""),
            ("plan, undecided changes", join(.plan(SyncMergePlanValues(added: 12, joining: 3, same: 8, undecidedCount: 2), isChanged: false)), "", ""),
            ("plan, many", join(.plan(manyRenamed, isChanged: true)), "", ""),
            ("merging", join(.waiting(.merge)), "", ""),
            ("joined", join(.joined), "", ""),
            ("both codes, 64 characters",
             join(.pairing(.showingJoinerCode(joinerCode, peer: peer(longName), attemptsRemaining: 3))), "", ""),
            ("can't start: iCloud", join(.refused(.device(.iCloudUnavailable))), "", ""),
            ("can't start: another account", join(.refused(.device(.accountUnavailable(.accountChanged)))), "", ""),
            ("can't start: locked", join(.refused(.device(.managementRequired))), "", ""),
            ("not added", join(.declined(by: studio)), "", ""),
            ("ended: cancelled", join(.pairing(.ended(.cancelledByPeer))), "", ""),
            ("ended: 8 Macs", join(.pairing(.ended(.deviceLimitReached))), "", ""),
            ("ended: keys", join(.pairing(.ended(.identityUnusable))), "", ""),
        ]
    }
}
