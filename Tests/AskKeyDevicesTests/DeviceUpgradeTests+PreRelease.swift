@testable import AskKeyDevices
import AskKeyDevicesTestSupport
import XCTest

extension DeviceUpgradeTests {
    /// A build before the automatic upgrade left each side waiting for consent, or appended approval
    /// signatures to Ready and Commit. Reading finishes those steps, and the upgrade then completes.
    func testStepsAConsentBuildStoredFinishOnReadAndTheUpgradeCompletes() async throws {
        for signed in [false, true] {
            let h = DeviceHarness(), mac = try h.makeDevice(.macOS), phone = try h.makeDevice(.iOS)
            let pair = try XCTUnwrap(PairingID(rawValue: Data(repeating: 61, count: 16)))
            try seed(mac, on: phone, pair: pair, flagged: false)
            try seed(phone, on: mac, pair: pair, flagged: true)
            _ = try await phone.poll()
            _ = try await mac.poll()
            h.transport.dropping(.upgradeCommit)
            _ = try await phone.poll()
            _ = try await mac.poll()
            h.transport.interceptor = nil
            let phoneTransaction = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id)?.transaction)
            let macTransaction = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id)?.transaction)
            let ready = try XCTUnwrap(phoneTransaction.ready), commit = try XCTUnwrap(macTransaction.commit)
            let approval = Data(repeating: 7, count: 3373)

            var phoneText = try XCTUnwrap(String(data: XCTUnwrap(phone.store.storedBytes), encoding: .utf8))
            var macText = try XCTUnwrap(String(data: XCTUnwrap(mac.store.storedBytes), encoding: .utf8))
            if signed {
                phoneText = phoneText.replacingOccurrences(of: Self.base64(ready), with: Self.base64(ready + approval))
                macText = macText.replacingOccurrences(of: Self.base64(ready), with: Self.base64(ready + approval))
                    .replacingOccurrences(of: Self.base64(commit), with: Self.base64(commit + approval))
            } else {
                phoneText = Self.withoutOutbox(phoneText).replacingOccurrences(of: ",\"ready\":\"\(Self.base64(ready))\"", with: "")
                    .replacingOccurrences(of: "\"phase\":\"ready\"", with: "\"phase\":\"answering\"")
                macText = Self.withoutOutbox(macText).replacingOccurrences(of: "\"commit\":\"\(Self.base64(commit))\",", with: "")
                    .replacingOccurrences(of: Self.base64(ready), with: Self.base64(ready + approval))
                    .replacingOccurrences(of: "\"phase\":\"committing\"", with: "\"phase\":\"authorizing\"")
            }
            XCTAssertNotEqual(Data(phoneText.utf8), phone.store.storedBytes)
            XCTAssertNotEqual(Data(macText.utf8), mac.store.storedBytes)
            phone.store.storedBytes = Data(phoneText.utf8)
            mac.store.storedBytes = Data(macText.utf8)

            let finishedPhone = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
            XCTAssertEqual(finishedPhone.phase, .ready)
            XCTAssertEqual(finishedPhone.transaction?.ready, ready)
            XCTAssertNil(finishedPhone.transaction?.outbox)
            let finishedMac = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
            XCTAssertEqual(finishedMac.phase, .committing)
            XCTAssertEqual(finishedMac.transaction?.ready, ready)
            XCTAssertEqual(finishedMac.transaction?.commit, commit)
            XCTAssertNil(finishedMac.transaction?.outbox)
            // A stored form that is not canonical stays refused.
            XCTAssertThrowsError(try PairedDeviceList(serialized: Data((macText + " ").utf8), owner: mac.card))

            phone.restart()
            mac.restart()
            _ = try await mac.poll()
            _ = try await phone.poll()
            _ = try await mac.poll()
            let activeMac = try XCTUnwrap(mac.store.loadPairedDeviceList().device(phone.id))
            let activePhone = try XCTUnwrap(phone.store.loadPairedDeviceList().device(mac.id))
            XCTAssertEqual(activeMac.phase, .active, "signed: \(signed)")
            XCTAssertEqual(activePhone.phase, .active, "signed: \(signed)")
            XCTAssertTrue(activeMac.activeApprover)
            XCTAssertEqual(activeMac.receipt, activePhone.receipt)
            XCTAssertTrue(mac.identity.approvalReasons.isEmpty)
            XCTAssertTrue(phone.identity.approvalReasons.isEmpty)
        }
    }

    private static func base64(_ data: Data) -> String { data.base64EncodedString() }

    private static func withoutOutbox(_ text: String) -> String {
        text.replacingOccurrences(of: #""outbox":\{[^}]*\},"#, with: "", options: .regularExpression)
    }
}
