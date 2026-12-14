import Foundation
import XCTest
import AskKeyBroker
import AskKeyVault
@testable import AskKeyAppKit

/// The library notice and a refused save show the same one sentence.
final class DeliveryEnvironmentPolicyCopyTests: XCTestCase {
    func testRefusedSaveShowsTheNoticeSentenceInBothLanguages() throws {
        let previous = AppLanguage.current
        defer { AppLanguage.current = previous }
        var messages: [String] = []
        for language in ["en", "zh-Hans"] {
            AppLanguage.current = language
            let message = UserFacingCopy.message(for: DeliveryEnvironmentPolicy.DeniedMapping(name: "NODE_OPTIONS"))
            XCTAssertEqual(message, appLocalizedFormat("Change the mapping %@ to use this credential.", "NODE_OPTIONS"))
            XCTAssertTrue(message.contains("NODE_OPTIONS"))
            messages.append(message)
        }
        XCTAssertEqual(messages.first, "Change the mapping NODE_OPTIONS to use this credential.")
        XCTAssertNotEqual(messages.first, messages.last)
    }

    func testNoticeNamesTheFirstDeniedMappingFromMetadata() {
        func credential(_ kind: CredentialPayloadKind, mapping: String?,
                        components: [ManagedCredentialComponent] = []) -> ManagedTextCredential {
            ManagedTextCredential(
                id: "synthetic", name: "Synthetic", value: nil, usageInstructions: "", privateNotes: nil,
                groupName: nil, environmentVariable: mapping, permission: .ask, expiresAt: nil,
                payloadKind: kind, originalFilename: nil, byteSize: nil, contentDigest: nil,
                fileBytes: nil, components: components
            )
        }
        XCTAssertEqual(credential(.text, mapping: "PATH").deniedDeliveryMapping, "PATH")
        XCTAssertEqual(credential(.file, mapping: "dyld_insert_libraries").deniedDeliveryMapping, "dyld_insert_libraries")
        XCTAssertNil(credential(.text, mapping: "GITHUB_TOKEN").deniedDeliveryMapping)
        XCTAssertNil(credential(.text, mapping: nil).deniedDeliveryMapping)
        XCTAssertEqual(credential(.bundle, mapping: nil, components: [
            .init(name: "Token", value: nil),
            .init(name: "Script", kind: .text, value: nil, delivery: .temporaryFile("BASH_ENV")),
            .init(name: "PAGER", value: nil),
        ]).deniedDeliveryMapping, "BASH_ENV")
        XCTAssertNil(credential(.bundle, mapping: nil, components: [
            .init(name: "PATH", kind: .text, value: nil, delivery: .none),
        ]).deniedDeliveryMapping)
    }
}
