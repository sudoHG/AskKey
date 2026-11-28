import AskKeyDevices
import CloudKit
import XCTest
@testable import AskKeyiOSKit

final class LocalizationTests: XCTestCase {
    private func table(_ language: String) throws -> [String: String] {
        let url = try XCTUnwrap(Bundle.kit.url(forResource: "Localizable", withExtension: "strings",
                                               subdirectory: nil, localization: language),
                                "the kit bundle has no \(language) strings")
        return try XCTUnwrap(NSDictionary(contentsOf: url) as? [String: String])
    }

    func testEveryStringHasEnglishAndSimplifiedChineseThatDiffer() throws {
        let english = try table("en")
        let chinese = try table("zh-Hans")
        XCTAssertFalse(english.isEmpty)
        XCTAssertEqual(Set(english.keys), Set(chinese.keys))
        for (key, value) in english {
            XCTAssertNotEqual(value, key, "\(key) has no English text")
            XCTAssertNotEqual(chinese[key], value, "\(key) is not translated")
        }
    }

    func testCodeSourceAndScanningInstructionsSayWhatTheyMust() throws {
        let english = try table("en")
        // One line per screen (#304): the scanner and the link confirmation
        // say to scan only the QR code on your own Mac; the no-code state and
        // a withdrawn request say not to enter a code on the Mac.
        XCTAssertEqual(english["scanner.instruction"], "Only scan the QR code shown on your own Mac.")
        XCTAssertTrue(try XCTUnwrap(english["pairing.noCode.detail"]).contains("Don't enter any code on your Mac"))
        XCTAssertTrue(try XCTUnwrap(english["pairing.failed.noChallenge"]).contains("don't enter any code"))
        XCTAssertNil(english["pairing.code.onlyHere"])
        // Before the wireless-data prompt is answered, the account check itself fails.
        XCTAssertTrue(try XCTUnwrap(english["welcome.failure.iCloudUnavailable"]).contains("Wireless Data"))
        XCTAssertTrue(try XCTUnwrap(english["welcome.failure.networkUnavailable"]).contains("Wireless Data"))
    }

    /// "Pairing code" means only the six digits; the scanner speaks of the QR code.
    func testScannerTextsNeverCallTheQRCodeAPairingCode() throws {
        let english = try table("en")
        let chinese = try table("zh-Hans")
        let chinesePairingCode = "\u{914D}\u{5BF9}\u{7801}"
        for key in english.keys where key.hasPrefix("scanner.") {
            XCTAssertFalse(try XCTUnwrap(english[key]).localizedCaseInsensitiveContains("pairing code"), key)
            XCTAssertFalse(try XCTUnwrap(chinese[key]).contains(chinesePairingCode), key)
        }
    }

    /// Pairing makes this iPhone an approver (#336): no approver code,
    /// approver confirmation or Stop Approving remains (#342).
    func testNoRetiredApproverStringRemains() throws {
        let english = try table("en")
        let chinese = try table("zh-Hans")
        let chineseApprovalCode = "\u{5BA1}\u{6279}\u{7801}"
        for key in english.keys {
            XCTAssertFalse(try XCTUnwrap(chinese[key]).contains(chineseApprovalCode), key)
            XCTAssertFalse(key.hasPrefix("approver.") || key.hasPrefix("mac.approve") || key.hasPrefix("mac.stop"), key)
            let value = try XCTUnwrap(english[key])
            XCTAssertFalse(value.localizedCaseInsensitiveContains("approver code"), key)
            XCTAssertFalse(value.localizedCaseInsensitiveContains("stop approving for"), key)
        }
    }

    func testAlertKeysMatchTheSubscription() {
        XCTAssertEqual(CloudKitInboxLayout.alertTitleLocalizationKey, "push.message.title")
        XCTAssertEqual(CloudKitInboxLayout.alertBodyLocalizationKey, "push.message.body")
    }
}

final class PushHintReaderTests: XCTestCase {
    private let device = DeviceID(rawValue: Data(repeating: 7, count: 16))!
    private let other = DeviceID(rawValue: Data(repeating: 9, count: 16))!

    func testAQueryNotificationForThisInboxIsAHint() throws {
        let info = TestWorld.alertPush(for: device, record: "abc")
        let arrival = Date(timeIntervalSince1970: 1_800_000_000)
        let hint = PushHintReader.hint(userInfo: info, arrivedAt: arrival, notificationIdentifier: "n", for: device)
        XCTAssertEqual(hint, PushHint(recordName: "abc", arrivedAt: arrival, notificationIdentifier: "n"))
    }

    func testAnotherDevicesPushOrAPlainAlertIsNotAHint() {
        let zone = CloudKitInboxLayout.zoneName(for: other)
        let foreign = TestWorld.pushPayload(subscription: zone + "_alert", zone: zone, record: "abc")
        XCTAssertNil(PushHintReader.hint(userInfo: foreign, arrivedAt: Date(), notificationIdentifier: nil, for: device))
        let plain: [AnyHashable: Any] = ["aps": ["alert": "Enter 123 456 on your Mac"]]
        XCTAssertNil(PushHintReader.hint(userInfo: plain, arrivedAt: Date(), notificationIdentifier: nil, for: device))
    }

    /// The notification extension leaves only the record name in the user
    /// info, so tapping or settling its notification still finds the request.
    func testTheExtensionsRecordNameIsAHint() throws {
        XCTAssertEqual(PushHintReader.extensionRecordNameKey, "askkey.recordName")
        let name = MessageID.random().text
        let arrival = Date(timeIntervalSince1970: 1_800_000_000)
        let hint = PushHintReader.hint(userInfo: ["askkey.recordName": name], arrivedAt: arrival,
                                       notificationIdentifier: "n", for: device)
        XCTAssertEqual(hint, PushHint(recordName: name, arrivedAt: arrival, notificationIdentifier: "n"))
    }

    /// A CloudKit payload is read as before, even with the extension's key beside it.
    func testAnotherDevicesPushStaysIgnoredWithTheExtensionsKey() {
        let zone = CloudKitInboxLayout.zoneName(for: other)
        var foreign = TestWorld.pushPayload(subscription: zone + "_alert", zone: zone, record: "abc")
        foreign["askkey.recordName"] = MessageID.random().text
        XCTAssertNil(PushHintReader.hint(userInfo: foreign, arrivedAt: Date(), notificationIdentifier: nil, for: device))
    }

    func testAnExtensionRecordNameThatIsNotAMessageIDIsNotAHint() {
        for value: Any in ["abc", "", 42] {
            XCTAssertNil(PushHintReader.hint(userInfo: ["askkey.recordName": value], arrivedAt: Date(),
                                             notificationIdentifier: nil, for: device))
        }
        XCTAssertNil(PushHintReader.hint(userInfo: [:], arrivedAt: Date(), notificationIdentifier: nil, for: device))
    }
}
