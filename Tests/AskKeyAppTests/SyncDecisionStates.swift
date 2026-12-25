@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault
import Foundation

/// What a person can have to decide, and the three sheets for it, by name (#511). All names and values are synthetic.
extension SyncScreenStates {
    static func item(_ index: Int) -> SyncID { SyncID(rawValue: Data(repeating: UInt8(index), count: 16))! }
    static func token(_ index: Int) -> Data { Data(repeating: UInt8(index), count: 8) }

    /// With another `version` it is the next one on the same item.
    static func conflict(_ index: Int, _ kind: SyncConflict.Kind = .edit, version: Int? = nil, name: String? = "Deploy Key",
                         mac: String? = air, credential: String? = nil, isLocalOnly: Bool = false,
                         waitsFor: SyncDecisionWait? = nil) -> SyncConflict {
        SyncConflict(itemID: item(index), credentialID: credential ?? "conflict-\(index)", source: Data([UInt8(version ?? index)]), kind: kind,
                     isLocalOnly: isLocalOnly, name: name, otherWriter: card.deviceID, macName: mac, waitsFor: waitsFor,
                     offersKeepBoth: !isLocalOnly, token: token(version ?? index))
    }

    static func collision(_ index: Int, version: Int? = nil, name: String = "NAS", mac: String? = air, credential: String? = nil,
                          waitsFor: SyncDecisionWait? = nil) -> SyncCollision {
        SyncCollision(itemID: item(index), digest: digest(version ?? index), name: name, credentialID: credential,
                      otherWriter: card.deviceID, macName: mac, waitsFor: waitsFor)
    }

    /// Of the Mac that `writer` numbers, about the item that `original` numbers. With another `version` it has changed since.
    static func hold(_ index: Int, _ kind: SyncHold.Kind = .credential, on original: Int? = nil, version: Int? = nil, name: String? = "Deploy Key", writer: Int = 1,
                     mac: String? = air, wasRemoved: Bool = true, origin: Int? = nil, credential: String? = nil,
                     isOnThisMac: Bool = true, isDeletion: Bool = false, isWithdrawn: Bool = false, discardDeletes: Bool = false,
                     choices: [SyncHoldChoice]? = nil, waitsFor: SyncDecisionWait? = nil) -> SyncHold {
        // The Vault calls a cleanup a deletion too.
        SyncHold(itemID: item(original ?? index), digest: digest(index), kind: kind, originID: origin.map(item),
                 credentialID: isOnThisMac ? credential ?? "hold-\(index)" : nil, name: name, isDeletion: isDeletion || kind == .cleanup,
                 otherWriter: card.deviceID, writerAdmission: digest(writer), macName: mac, wasRemoved: wasRemoved, isWithdrawn: isWithdrawn,
                 hasWaitingSend: false, waitsFor: waitsFor, choices: choices ?? (kind == .cleanup ? [.discard] : [.keep, .discard]),
                 discardDeletes: discardDeletes, token: token(version ?? index))
    }

    // MARK: Sides

    static let ownSecret = "synthetic-own-secret", otherSecret = "synthetic-other-secret"
    static let ownNote = "synthetic own note", otherNote = "synthetic other note"
    static let ownFile = "synthetic-own.p8", otherFile = "synthetic-other.p8"
    /// Nothing of these is anywhere before the reveal.
    static let secrets = [ownSecret, otherSecret, ownNote, otherNote, ownFile, otherFile, "synthetic-member"]

    static func text(_ value: String = ownSecret, name: String = "Deploy Key", mapping: String? = "DEPLOY_KEY", group: String? = nil,
                     permission: CredentialPermission = .ask, expires: Date? = nil, instructions: String = "", notes: String = ownNote,
                     recycled: Date? = nil) -> ManagedTextCredential {
        ManagedTextCredential(id: "synthetic", name: name, value: value, usageInstructions: instructions, privateNotes: notes,
                              groupName: group, environmentVariable: mapping, permission: permission, expiresAt: expires,
                              payloadKind: .text, originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
                              components: [], deletedAt: recycled)
    }

    static func file(_ filename: String, _ size: Int, mapping: String? = "KEY_FILE", notes: String = ownNote) -> ManagedTextCredential {
        ManagedTextCredential(id: "synthetic", name: "Deploy Key", value: nil, usageInstructions: "", privateNotes: notes,
                              groupName: nil, environmentVariable: mapping, permission: .ask, expiresAt: nil, payloadKind: .file,
                              originalFilename: filename, byteSize: size, contentDigest: nil, fileBytes: Data(count: size),
                              components: [])
    }

    static func bundle(_ components: [ManagedCredentialComponent], name: String = "Production Database",
                       permission: CredentialPermission = .ask, notes: String = ownNote) -> ManagedTextCredential {
        ManagedTextCredential(id: "synthetic", name: name, value: nil, usageInstructions: "", privateNotes: notes, groupName: nil,
                              environmentVariable: nil, permission: permission, expiresAt: nil, payloadKind: .bundle,
                              originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil, components: components)
    }

    /// What a read without authentication gives of a side.
    static func masked(_ side: ManagedTextCredential) -> ManagedTextCredential {
        ManagedTextCredential(id: side.id, name: side.name, value: nil, usageInstructions: side.usageInstructions, privateNotes: nil,
                              groupName: side.groupName, environmentVariable: side.environmentVariable, permission: side.permission,
                              expiresAt: side.expiresAt, payloadKind: side.payloadKind, originalFilename: nil, byteSize: side.byteSize,
                              contentDigest: nil, fileBytes: nil, components: side.components.map {
                                  .init(name: $0.name, kind: $0.kind, value: nil, delivery: $0.delivery)
                              }, deletedAt: side.deletedAt)
    }

    struct Sides {
        let revealed: SyncSides
        var masked: SyncSides {
            SyncSides(thisMac: revealed.thisMac.map(SyncScreenStates.masked), other: revealed.other.map(SyncScreenStates.masked),
                      differences: revealed.differences)
        }

        init(_ mine: ManagedTextCredential?, _ theirs: ManagedTextCredential?, _ differences: Set<SyncDifference> = []) {
            revealed = SyncSides(thisMac: mine, other: theirs, differences: differences)
        }
    }

    static let everyField: Set<SyncDifference> = [
        .name, .group, .permission, .expiry, .usageInstructions, .privateNotes, .isRecycled, .mapping(component: nil), .content(component: nil),
    ]

    static let values = Sides(text(), text(otherSecret), [.content(component: nil)])

    static let everything = Sides(
        text(group: "Servers", instructions: "Only for the staging host.", recycled: synced),
        text(otherSecret, name: "Deploy Key 2", mapping: "STAGING_DEPLOY_KEY", permission: .allowed,
             expires: synced.addingTimeInterval(30 * 86_400), notes: otherNote), everyField)

    /// A content, a file, only the masking, only the mapping, and one that only the other Mac has.
    static let components = Sides(
        bundle([.init(name: "DB_HOST", value: .text("db.example.invalid"), masked: false),
                .init(name: "DB_PASSWORD", value: .text(ownSecret)),
                .init(name: "DB_CERT", value: .file(filename: ownFile, bytes: Data(count: 1_204))),
                .init(name: "DB_USER", value: .text("synthetic-member"), masked: true),
                .init(name: "DB_PORT", value: .text("5432"), delivery: .environmentVariable("PORT"))]),
        bundle([.init(name: "DB_HOST", value: .text("db.example.invalid"), masked: false),
                .init(name: "DB_PASSWORD", value: .text(otherSecret)),
                .init(name: "DB_CERT", value: .file(filename: otherFile, bytes: Data(count: 2_310))),
                .init(name: "DB_USER", value: .text("synthetic-member"), masked: false),
                .init(name: "DB_PORT", value: .text("5432"), delivery: .none),
                .init(name: "REGION", value: .text("synthetic-region"))]),
        [.content(component: "DB_PASSWORD"), .content(component: "DB_CERT"),
         .content(component: "DB_USER"), .mapping(component: "DB_PORT"),
         .component("REGION")])

    static let textOrFile = Sides(text(), file(otherFile, 2_310), [.payloadKind, .mapping(component: nil), .content(component: nil)])
    static let deletedThere = Sides(text(group: "Servers", permission: .allowed, instructions: "Only for the staging host."), nil)
    static let deletedHere = Sides(nil, text(otherSecret, permission: .allowed, notes: ""))
    static let same = Sides(text(), text())

    static let manyComponents: Sides = {
        func side(_ value: String) -> ManagedTextCredential {
            bundle((1...20).map { .init(name: "SYNTHETIC_COMPONENT_\($0)", value: .text(value)) })
        }
        return Sides(side(ownSecret), side(otherSecret), Set((1...20).map {
            .content(component: "SYNTHETIC_COMPONENT_\($0)")
        }))
    }()

    static let longInstructions = Sides(
        text(instructions: String(repeating: "Use only for the approved workflow, and check the host before every delivery. ", count: 24)),
        text(instructions: String(repeating: "Ask before the release. ", count: 60), notes: otherNote), [.usageInstructions, .privateNotes])

    // MARK: Sheets

    static func sheet(_ subject: SyncDecisionRow.Subject, _ sides: [Sides] = [], isInLibrary: Bool = true,
                      _ change: (inout SyncDecisionSheet) -> Void = { _ in }) -> SyncDecisionSheet {
        var sheet = SyncDecisionSheet(subject: subject, isInLibrary: isInLibrary)
        // A sheet has its own order, and `sides` has the one of the numbers.
        let tokens = switch subject {
        case .conflict(let conflict): [conflict.token]
        case .held(let changes): changes.holds.filter { $0.kind != .cleanup }.map(\.token).sorted { $0[0] < $1[0] }
        case .collision: [Data]()
        }
        sheet.sides = Dictionary(uniqueKeysWithValues: zip(tokens, sides.map(\.masked)))
        sheet.work = nil
        change(&sheet)
        return sheet
    }

    static func revealed(_ index: Int, _ sides: Sides) -> SyncDecisionSheet.Revealed {
        .init(token: token(index), sides: sides.revealed)
    }

    static func held(_ holds: [SyncHold], credential: String? = nil) -> SyncDecisionRow.Subject {
        .held(SyncHeldChanges(writer: digest(1), credentialID: credential, holds: holds))
    }

    static let changedNotice = DevicesPresentation.Notice(text: "Something changed. Review it again.", isWarning: false)

    static func conflictSheets() -> [(name: String, sheet: SyncDecisionSheet)] {
        let cancelled = PairingSheetPresentation.authenticationFeedback(.authenticationCancelled)
        return [
            ("being read", sheet(.conflict(conflict(1))) { $0.work = .reading }),
            ("a value", sheet(.conflict(conflict(1)), [values])),
            ("a value, revealed", sheet(.conflict(conflict(1)), [values]) { $0.revealed = revealed(1, values) }),
            ("every field", sheet(.conflict(conflict(1)), [everything])),
            ("every field, revealed", sheet(.conflict(conflict(1)), [everything]) { $0.revealed = revealed(1, everything) }),
            ("components", sheet(.conflict(conflict(1, name: "Production Database")), [components])),
            ("components, revealed", sheet(.conflict(conflict(1, name: "Production Database")), [components]) {
                $0.revealed = revealed(1, components)
            }),
            ("a text or a file", sheet(.conflict(conflict(1)), [textOrFile])),
            ("deleted there", sheet(.conflict(conflict(1, .deletedThere)), [deletedThere])),
            ("deleted here", sheet(.conflict(conflict(1, .deletedHere)), [deletedHere])),
            ("nothing differs", sheet(.conflict(conflict(1)), [same])),
            ("only on this Mac", sheet(.conflict(conflict(1, isLocalOnly: true)), [values])),
            ("20 components", sheet(.conflict(conflict(1, name: "Production Database")), [manyComponents])),
            ("long instructions", sheet(.conflict(conflict(1)), [longInstructions])),
            ("names of 64 characters", sheet(.conflict(conflict(1, name: longName, mac: longName)), [everything])),
            ("a Mac without a name", sheet(.conflict(conflict(1, mac: nil)), [values])),
            ("authenticating", sheet(.conflict(conflict(1)), [values]) { $0.work = .acting }),
            ("choice cancelled", sheet(.conflict(conflict(1)), [values]) {
                $0.feedback = .init(text: cancelled ?? "", isWarning: true)
            }),
            ("changed meanwhile", sheet(.conflict(conflict(1)), [values]) {
                $0.feedback = .init(text: appLocalized("Something changed. Review it again."), isWarning: false)
            }),
            ("could not be read", sheet(.conflict(conflict(1))) {
                $0.feedback = .init(text: appLocalized("That didn't work. Try again."), isWarning: true)
            }),
        ]
    }

    static func collisionSheets() -> [(name: String, sheet: SyncDecisionSheet)] {
        let free = "NAS " + SyncDecisionText.renameSuffix(mac: air)(1)
        return [
            ("rename", sheet(.collision(collision(1))) { $0.name = free }),
            ("no name", sheet(.collision(collision(1)))),
            ("name taken", sheet(.collision(collision(1))) {
                $0.name = "NAS"
                $0.feedback = .init(text: UserFacingCopy.message(for: VaultError.credentialNameConflict("NAS")), isWarning: true)
            }),
            ("names of 64 characters", sheet(.collision(collision(1, name: longName))) { $0.name = longName }),
            ("authenticating", sheet(.collision(collision(1))) { ($0.name, $0.work) = (free, .acting) }),
        ]
    }

    static let allowed = Sides(text(), text(otherSecret, permission: .allowed),
                               [.permission, .content(component: nil)])

    /// One of each kind.
    static let mixed: [SyncHold] = [
        hold(1, name: "Deploy Key"), hold(2, name: "Model Archive", discardDeletes: true),
        hold(3, name: "NAS", isDeletion: true), hold(4, name: nil, isDeletion: true),
        hold(5, .cleanup, name: "OpenAI API"), hold(6, .branch, name: "Production Database", origin: 60, waitsFor: .heldVersion(admission: digest(90), macName: studio)),
        hold(7, name: "Staging Database", waitsFor: .send),
    ]
    /// Without the cleanup.
    static let mixedSides = [allowed, deletedHere, deletedThere, deletedThere, components, everything]

    static func heldSheets() -> [(name: String, sheet: SyncDecisionSheet)] {
        let many = (1...40).map { hold($0, name: String(format: "Synthetic Archive %02d", $0)) }
        return [
            ("being read", sheet(held([hold(1)])) { $0.work = .reading }),
            ("one", sheet(held([hold(1)]), [allowed])),
            ("one, opened", sheet(held([hold(1)]), [allowed]) { $0.opened = digest(1) }),
            ("one, revealed", sheet(held([hold(1)]), [allowed]) {
                ($0.opened, $0.revealed) = (digest(1), revealed(1, allowed))
            }),
            ("of a Mac that left", sheet(held([hold(1, wasRemoved: false)]), [values])),
            ("of each kind", sheet(held(mixed), mixedSides)),
            ("of each kind, in no library", sheet(held(mixed), mixedSides, isInLibrary: false)),
            ("two of one credential", sheet(held([hold(1), hold(2, origin: 1, waitsFor: .heldVersion(admission: digest(1), macName: air))]), [allowed, values])),
            ("two of one credential, none checked", sheet(held([hold(1), hold(2, origin: 1, waitsFor: .heldVersion(admission: digest(1), macName: air))]),
                                                          [allowed, values]) { $0.unchecked = [digest(1)] }),
            ("40", sheet(held(many), many.map { _ in values })),
            ("20 components", sheet(held([hold(1)]), [manyComponents]) { $0.opened = digest(1) }),
            ("names of 64 characters", sheet(held([hold(1, name: longName, mac: longName), hold(2, name: nil, mac: longName, isDeletion: true)]),
                                             [allowed, deletedThere])),
            ("authenticating", sheet(held([hold(1)]), [allowed]) { $0.work = .acting }),
            ("some are left", sheet(held([hold(1)]), [allowed]) {
                $0.feedback = .init(text: UserFacingCopy.message(for: VaultError.credentialNameConflict("Deploy Key")), isWarning: true)
            }),
        ]
    }

    // MARK: The group

    /// One of each in the order of the group: held changes, collisions, conflicts.
    static let decisions = SyncDecisions(
        isInLibrary: true,
        holds: [hold(1, mac: air), hold(2, name: "NAS", mac: air), hold(3, writer: 2, mac: "iMac", wasRemoved: false)],
        collisions: [collision(4)],
        conflicts: [conflict(5, name: "Deploy Key"), conflict(6, .deletedThere, name: "Model Archive"),
                    conflict(7, .deletedHere, name: "Staging Database")])

    static func decisionGroups() -> [(name: String, values: SyncSettingsValues)] {
        let many = SyncDecisions(isInLibrary: true, conflicts: (1...40).map { conflict($0, name: String(format: "Synthetic Archive %02d", $0)) })
        let one = SyncDecisions(isInLibrary: true, conflicts: [conflict(1)])
        return [
            ("one conflict", member(status()) { $0.decisions = one }),
            ("every kind to decide", member(status()) { $0.decisions = decisions }),
            ("only the next send is missing", member(status()) {
                $0.decisions = SyncDecisions(isInLibrary: true, conflicts: [conflict(1, waitsFor: .send)])
            }),
            ("40 to decide", member(status()) { $0.decisions = many }),
            ("to decide while sync waits", waiting(.noAccount) { $0.decisions = decisions }),
            ("to decide in no library", values(.noLibrary) {
                $0.decisions = decisions
                $0.decisions.isInLibrary = false
            }),
            ("to decide while an Add has begun", values(.unfinished) {
                ($0.begun, $0.decisions) = (SyncBegun(step: .adding(mac: air)), one)
            }),
            ("to decide, names of 64 characters", member(status()) {
                $0.decisions = SyncDecisions(isInLibrary: true, holds: [hold(1, mac: longName)],
                                             collisions: [collision(2, name: longName)],
                                             conflicts: [conflict(3, .deletedThere, name: longName, mac: longName)])
            }),
            ("to decide with everything else", {
                var values = group().first { $0.name == "every notice at once" }!.values
                values.decisions = decisions
                values.decisions.exposures = [exposure(1, toChange), exposure(2, mac: studio, .replacedOrReset, toChange)]
                return values
            }()),
        ]
    }

    // MARK: The window

    /// The management window's model in an open session. It reads only what it is given.
    @MainActor
    static func windowModel(decisions: SyncDecisionCalls = .none,
                            load: @escaping () throws -> (credentials: [ManagedTextCredential], recycled: [ManagedTextCredential]))
        -> VaultViewModel {
        var mutations = CredentialWorkspaceMutations.readOnly {
            let (credentials, recycled) = try load()
            return (credentials, recycled, [], false)
        }
        mutations.storedCredentialCount = { 1 }
        mutations.syncDecisions = decisions
        // A new model applies the language of its preferences.
        let preferences = AppPreferences(defaults: UserDefaults(suiteName: "SyncWindow-\(UUID().uuidString)")!)
        preferences.languageMode = AppLanguage.current
        let model = VaultViewModel(
            runtimeFileCleanupFailures: { false }, accessRecords: .empty, eraseLocalLibrary: { _, _, _ in }, unlockVault: {},
            beginManagementSession: { _ in }, authenticateDeviceOwner: { _ in .authenticated(.allow) },
            preferences: preferences,
            loginItem: LoginItemController(isEnabled: { false }, setEnabled: { _ in }),
            agentAccessPolicyOperations: AgentAccessPolicyTestState().operations, credentialMutations: mutations)
        (model.hasCompletedOnboarding, model.hasManagementSession) = (true, true)
        (model.isLocked, model.showsLockedWorkbench) = (false, false)
        return model
    }

    static func listed(_ id: String, name: String, deleted: Date? = nil) -> ManagedTextCredential {
        ManagedTextCredential(id: id, name: name, value: nil, usageInstructions: "Only for the staging host.", privateNotes: nil,
                              groupName: nil, environmentVariable: nil, permission: .ask, expiresAt: nil, payloadKind: .bundle,
                              originalFilename: nil, byteSize: nil, contentDigest: nil, fileBytes: nil,
                              components: [.init(name: "API_KEY", value: nil), .init(name: "API_ENDPOINT", value: nil)], deletedAt: deleted)
    }

    /// What is open on the credential `a`, whose page is shown.
    static func pages() -> [(name: String, decisions: SyncDecisions)] {
        [
            ("page: nothing to decide", SyncDecisions(isInLibrary: true, conflicts: [conflict(1, credential: "b")])),
            ("page: conflict", SyncDecisions(isInLibrary: true, conflicts: [conflict(1, credential: "a")])),
            ("page: conflict only on this Mac", SyncDecisions(isInLibrary: true, conflicts: [conflict(1, credential: "a", isLocalOnly: true)])),
            ("page: held changes", SyncDecisions(isInLibrary: true, holds: [hold(1, credential: "a")])),
            ("page: collision", SyncDecisions(isInLibrary: true, collisions: [collision(1, credential: "a")])),
            ("page: only the next send is missing", SyncDecisions(isInLibrary: true, conflicts: [conflict(1, credential: "a", waitsFor: .send)])),
            ("page: name of 64 characters", SyncDecisions(isInLibrary: true, holds: [hold(1, mac: longName, credential: "a")])),
        ]
    }

    static func recycling(_ credential: String, since: Date, mac: String?) -> SyncRecycledCredential {
        SyncRecycledCredential(credentialID: credential, since: since, deletedBy: card.deviceID, macName: mac)
    }

    /// One row of the Recycle Bin for each thing that it can say.
    static func recycled(now: Date = Date()) -> (credentials: [ManagedTextCredential], decisions: SyncDecisions) {
        let day = 86_400.0
        let names = ["Deploy Key", "NAS", "OpenAI API", "Production Database", "Staging Database"]
        return (names.enumerated().map { listed("\($0)", name: $1, deleted: now.addingTimeInterval(-Double($0 + 1) * day)) },
                SyncDecisions(isInLibrary: true, collisions: [collision(12, name: "OpenAI API", credential: "2")],
                              conflicts: [conflict(11, .deletedHere, name: "NAS", credential: "1"),
                                          conflict(13, .deletedHere, name: "Production Database", credential: "3", waitsFor: .send)],
                              recycled: ["0": recycling("0", since: now.addingTimeInterval(-20 * day), mac: air),
                                         "4": recycling("4", since: now.addingTimeInterval(-4.5 * day), mac: longName)]))
    }
}
