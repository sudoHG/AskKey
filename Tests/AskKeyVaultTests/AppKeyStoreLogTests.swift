import Foundation
import XCTest
@testable import AskKeyVault

/// Keychain and device storage failures are logged by type, case and
/// OSStatus, never with a value or name (#368).
final class AppKeyStoreLogTests: XCTestCase {
    func testSummaryNamesTheKeychainStatusAndTheItemKind() {
        // errSecInvalidOwnerEdit
        XCTAssertEqual(AppKeyStoreLog.summary(of: AppKeyStoreError.securityFailure(-25244)),
                       "AppKeyStoreError.securityFailure(-25244)")
        XCTAssertTrue(AppKeyStoreLog.summary(of: AppKeyStoreError.conflictingItem(.pairedDevices))
            .hasPrefix("AppKeyStoreError.conflictingItem("))
        XCTAssertEqual(AppKeyStoreLog.summary(of: DeviceStorageError.listRefused), "DeviceStorageError.listRefused")
    }

    func testSummaryOfOtherErrorsCarriesNoPayload() {
        let named = AppKeyStoreLog.summary(of: VaultError.credentialNotFound("synthetic-credential-name"))
        XCTAssertFalse(named.contains("synthetic-credential-name"), named)
        let bridged = NSError(domain: "SyntheticDomain", code: 7,
                              userInfo: [NSLocalizedDescriptionKey: "synthetic-message", NSFilePathErrorKey: "synthetic-path"])
        XCTAssertEqual(AppKeyStoreLog.summary(of: bridged), "SyntheticDomain 7")
    }
}
