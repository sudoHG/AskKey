import XCTest
@testable import AskKeyAppKit
@testable import AskKeyDevices
@testable import AskKeyVault

/// What sync says when it asks for system authentication (credential-sync spec → Mac App and copy). The helper process that
/// shows the prompt refuses every reason it does not know, and the other tests of sync confirm no other either
/// (`ManagementAuthenticator.accepted`). Synthetic values only.
final class SyncReasonTests: SyncCoordinatorTestCase {
    typealias Mac = SyncTestMac

    /// Each operation asks once, before anything else, for a reason that the prompt takes and says in both languages.
    func testEveryOperationAsksForAReasonThatThePromptTakes() async throws {
        let mac = try await library("A")[0], vault = mac.vault, id = Mac.id("nowhere"), digest = Mac.digest("nowhere")
        let conflict = SyncConflict(itemID: id, credentialID: nil, source: digest.rawValue, kind: .edit, isLocalOnly: false, name: nil,
                                    otherWriter: mac.identity.deviceID, macName: nil, waitsFor: nil, offersKeepBoth: true, token: Data())
        let hold = SyncHold(itemID: id, digest: digest, kind: .credential, originID: nil, credentialID: nil, name: nil, isDeletion: false,
                            otherWriter: mac.identity.deviceID, writerAdmission: digest, macName: nil, wasRemoved: true,
                            isWithdrawn: false, hasWaitingSend: false, waitsFor: nil, choices: [.keep, .discard], discardDeletes: false,
                            token: Data())
        let operations: [(reason: String, call: (ManagementAuthenticator) throws -> Void)] = [
            (SyncResolutionCopy.resolveReason, { try vault.resolveSyncConflict(conflict, choice: .keepBoth, renameSuffix: { "\($0)" }, using: $0) }),
            (SyncResolutionCopy.resolveReason, {
                try vault.resolveSyncCollision(itemID: id, digest: digest, choice: .discard, renameSuffix: { "\($0)" }, using: $0)
            }),
            (SyncResolutionCopy.resolveReason, { try vault.decideSyncHolds([hold], choice: .keep,
                                                                            renameSuffix: { _, number in "\(number)" }, using: $0) }),
            (CredentialManagementCopy.revealReason, { _ = try vault.revealSyncSides(of: conflict, using: $0) }),
            (CredentialManagementCopy.revealReason, { _ = try vault.revealSyncSides(of: hold, using: $0) }),
            (SyncSetAsideCopy.ignoreReason, { _ = try vault.ignoreSyncSetAsideRecords(using: $0) }),
            (SyncChoiceCopy.reason, { _ = try vault.authorizeSyncChoice(using: $0) }),
            (SyncPermissionCopy.turnOnReason, { _ = try vault.turnOnSyncAllowRemote(libraryID: Mac.libraryID, using: $0) }),
        ]
        for (index, operation) in operations.enumerated() {
            let reasons = SyncReasons()
            do {
                try operation.call(reasons.authenticator)
            } catch let error as SyncResolutionError {
                XCTAssertEqual(error, .notOpen, "\(index): there is nothing to decide")
            }
            XCTAssertEqual(reasons.values, [operation.reason], "\(index)")
            for language in ["en", "zh-Hans"] {
                XCTAssertNotNil(AppLanguage.table(language: language)[operation.reason], "\(index) in \(language)")
            }
            XCTAssertThrowsError(try operation.call(.deny), "\(index)") {
                guard case .managementAuthenticationRequired? = $0 as? VaultError else { return XCTFail("\($0)") }
            }
        }
        // `ManagementAuthenticator.accepted` is worth nothing if it confirms anything.
        XCTAssertFalse(ManagementAuthenticator.accepted.confirm(reason: "synthetic"))
    }
}
