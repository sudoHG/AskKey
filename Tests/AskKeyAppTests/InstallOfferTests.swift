import AskKeyBroker
import Darwin
import Foundation
import XCTest
@testable import AskKeyAppKit

@MainActor
final class InstallOfferTests: XCTestCase {
    private let files = FileManager.default
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    private var source: URL { root.appendingPathComponent("Translocated/Renamed.app", isDirectory: true) }
    private var applications: URL { root.appendingPathComponent("Applications", isDirectory: true) }
    private var destination: URL { applications.appendingPathComponent("Ask Key.app", isDirectory: true) }
    private var alerts: [InstallOffer.Alert] = []
    private var opened: [URL] = []
    private var running = false
    private var quitRequests: [Duration] = []
    private var offer: InstallOffer!

    override func setUp() async throws {
        try files.createDirectory(at: applications, withIntermediateDirectories: true)
        try makeApp(source, version: "0.10.0")
        offer = InstallOffer(
            applications: applications, runningBundle: source, runningVersion: "0.10.0",
            validSignature: { [unowned self] url, policy in
                XCTAssertEqual(policy, url == destination ? .sameApp : .exactCopy)
                return (try? Data(contentsOf: payload(url))) == Data("signed".utf8)
            },
            isRunning: { [unowned self] in running },
            quit: { [unowned self] timeout in
                quitRequests.append(timeout)
                running = false
                return .quit
            },
            open: { [unowned self] url in opened.append(url) }
        )
    }

    override func tearDown() async throws {
        offer = nil
        try files.removeItem(at: root)
    }

    private func payload(_ app: URL) -> URL {
        app.appendingPathComponent("Contents/Helpers/askkey")
    }

    private func makeApp(
        _ url: URL, version: String, build: String? = nil,
        id: String = OfficialInstallTopology.productionBundleIdentifier
    ) throws {
        try files.createDirectory(at: payload(url).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("signed".utf8).write(to: payload(url))
        let info = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL",
                    "CFBundleShortVersionString": version, "CFBundleVersion": build ?? version]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .binary, options: 0)
        try data.write(to: url.appendingPathComponent("Contents/Info.plist"))
    }

    private func runOffer(accept: Bool = true, openedByInstaller: Bool = false) async {
        await offer.run(openedByInstaller: openedByInstaller) { alert in
            alerts.append(alert)
            return accept
        }
    }

    private func checkFiles(version: String?, file: StaticString = #filePath, line: UInt = #line) throws {
        let names = try files.contentsOfDirectory(atPath: applications.path)
        XCTAssertEqual(names, version == nil ? [] : ["Ask Key.app"], file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: payload(source)), Data("signed".utf8), file: file, line: line)
        if let version {
            let data = try Data(contentsOf: destination.appendingPathComponent("Contents/Info.plist"))
            let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: String]
            XCTAssertEqual(info?["CFBundleShortVersionString"], version, file: file, line: line)
            XCTAssertEqual(try Data(contentsOf: payload(destination)), Data("signed".utf8), file: file, line: line)
        }
    }

    func testInstallChecksPrivateCopyAndRemovesOnlyItsQuarantineIncludingNestedFiles() async throws {
        let external = root.appendingPathComponent("external")
        try Data("outside".utf8).write(to: external)
        try files.createSymbolicLink(at: source.appendingPathComponent("link"), withDestinationURL: external)
        let key = "com.apple.quarantine"
        for url in [source, payload(source), external] {
            XCTAssertEqual(setxattr(url.path, key, "0081", 4, 0, 0), 0)
        }
        var checked = false
        offer.validSignature = { [self] url, policy in
            XCTAssertEqual(policy, .exactCopy)
            let parent = url.deletingLastPathComponent()
            XCTAssertEqual(parent.deletingLastPathComponent().path, applications.path)
            let attributes = try? files.attributesOfItem(atPath: parent.path)
            XCTAssertEqual(attributes?[.posixPermissions] as? Int, 0o700)
            if !checked { XCTAssertEqual(getxattr(payload(url).path, key, nil, 0, 0, 0), 4) }
            checked = true
            return true
        }
        await runOffer()
        XCTAssertTrue(checked)
        XCTAssertEqual(alerts, [.install])
        XCTAssertEqual(opened, [destination])
        XCTAssertTrue(quitRequests.isEmpty)
        try checkFiles(version: "0.10.0")
        for url in [destination, payload(destination)] {
            XCTAssertEqual(getxattr(url.path, key, nil, 0, 0, 0), -1)
            XCTAssertEqual(errno, ENOATTR)
        }
        for url in [source, payload(source), external] {
            XCTAssertEqual(getxattr(url.path, key, nil, 0, 0, 0), 4)
        }
    }

    func testUpdateOlderVersionNumericallyAndOpenInstalledCopy() async throws {
        try makeApp(destination, version: "0.9.9")
        await runOffer()
        XCTAssertEqual(alerts, [.update])
        XCTAssertTrue(quitRequests.isEmpty)
        XCTAssertEqual(opened, [destination])
        try checkFiles(version: "0.10.0")
    }

    func testEqualAndNewerVersionsOpenWithoutAskingOrCopying() async throws {
        offer.copy = { _, _ in XCTFail("Unexpected copy") }
        for version in ["0.10.0", "0.11.0", "1.0.0"] {
            try makeApp(destination, version: version)
            opened = []
            await runOffer()
            XCTAssertTrue(alerts.isEmpty)
            XCTAssertTrue(quitRequests.isEmpty)
            XCTAssertEqual(opened, [destination])
            try checkFiles(version: version)
        }
    }

    func testMarkedLaunchReinstallsSameVersionOnlyAfterConfirmation() async throws {
        try makeApp(destination, version: "0.10.0")
        let key = "com.apple.quarantine"
        XCTAssertEqual(setxattr(destination.path, key, "0081", 4, 0, 0), 0)
        await runOffer(accept: false, openedByInstaller: true)
        XCTAssertEqual(alerts, [.install])
        XCTAssertTrue(opened.isEmpty)
        XCTAssertEqual(getxattr(destination.path, key, nil, 0, 0, 0), 4)
        await runOffer(openedByInstaller: true)
        XCTAssertEqual(alerts, [.install, .install])
        XCTAssertEqual(opened, [destination])
        XCTAssertEqual(getxattr(destination.path, key, nil, 0, 0, 0), -1)
        XCTAssertEqual(errno, ENOATTR)
        try checkFiles(version: "0.10.0")
    }

    func testMarkedLaunchNeverReopensOrReplacesANewerVersion() async throws {
        try makeApp(destination, version: "1.0.0")
        offer.copy = { _, _ in XCTFail("Unexpected copy") }
        await runOffer(openedByInstaller: true)
        XCTAssertEqual(alerts, [.openFromApplications])
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "1.0.0")
    }

    func testUpdateWarnsBeforeQuittingARunningCopy() async throws {
        try makeApp(destination, version: "0.9.0")
        running = true
        await runOffer(accept: false)
        XCTAssertEqual(alerts, [.updateRunning])
        XCTAssertTrue(quitRequests.isEmpty)
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .updateRunning])
        XCTAssertEqual(quitRequests, [.seconds(10)])
        XCTAssertEqual(opened, [destination])
        try checkFiles(version: "0.10.0")
    }

    func testQuitDeclinesInstallAndUpdate() async throws {
        await runOffer(accept: false)
        try checkFiles(version: nil)
        try makeApp(destination, version: "0.9.0")
        await runOffer(accept: false)
        XCTAssertEqual(alerts, [.install, .update])
        XCTAssertTrue(quitRequests.isEmpty)
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "0.9.0")
    }

    func testFailedOpenOfEqualOrNewerCopyNeverSuggestsReplacingIt() async throws {
        offer.open = { _ in throw CocoaError(.fileReadUnknown) }
        for version in ["0.10.0", "1.0.0"] {
            try makeApp(destination, version: version)
            alerts = []
            await runOffer()
            XCTAssertEqual(alerts, [.openFromApplications])
            XCTAssertTrue(quitRequests.isEmpty)
            try checkFiles(version: version)
        }
    }

    func testRejectsDifferentNestedHelperEvenWhenBothSignaturesPass() async throws {
        offer.validSignature = { _, _ in true }
        offer.copy = { [self] from, to in
            try files.copyItem(at: from, to: to)
            try Data("another signed helper".utf8).write(to: payload(to))
        }
        try await checkFailedUpdate()
    }

    func testRejectsOtherIdentifierTeamNonAppAndInvalidVersion() async throws {
        try makeApp(destination, version: "1.0.0", id: "example.other")
        await runOffer()
        try makeApp(destination, version: "1.0.0")
        try Data("other signer".utf8).write(to: payload(destination))
        await runOffer()
        try makeApp(destination, version: "unknown")
        await runOffer()
        try files.removeItem(at: destination)
        try Data("file".utf8).write(to: URL(fileURLWithPath: destination.path, isDirectory: false))
        await runOffer()
        XCTAssertEqual(alerts, Array(repeating: .differentApp, count: 4))
        XCTAssertTrue(opened.isEmpty)
        XCTAssertTrue(quitRequests.isEmpty)
        XCTAssertEqual(try files.contentsOfDirectory(atPath: applications.path), ["Ask Key.app"])
    }

    func testRefusesLinksEvenWhenDanglingOrPointingAtAskKey() async throws {
        for target in [source, root.appendingPathComponent("missing")] {
            try files.createSymbolicLink(at: destination, withDestinationURL: target)
            await runOffer()
            XCTAssertEqual(try files.destinationOfSymbolicLink(atPath: destination.path), target.path)
            try files.removeItem(at: destination)
        }
        XCTAssertEqual(alerts, [.differentApp, .differentApp])
        XCTAssertTrue(opened.isEmpty)
    }

    func testPartialCopyFailureLeavesInstalledVersionIntact() async throws {
        offer.copy = { [self] _, url in
            try makeApp(url, version: "0.10.0")
            throw CocoaError(.fileWriteUnknown)
        }
        try await checkFailedUpdate()
    }

    func testCopyWithFailedSignatureIsNeverPublished() async throws {
        offer.validSignature = { [self] url, _ in url == destination }
        try await checkFailedUpdate()
    }

    func testRejectsChangedVersionEvenWithValidSignature() async throws {
        offer.copy = { [self] _, url in try makeApp(url, version: "0.11.0") }
        try await checkFailedUpdate()
    }

    func testRejectsChangedBuildWithMatchingShortVersion() async throws {
        offer.copy = { [self] _, url in try makeApp(url, version: "0.10.0", build: "0.9.0") }
        try await checkFailedUpdate()
    }

    func testDoesNotReplaceAnAppThatArrivesDuringInstall() async throws {
        offer.copy = { [self] from, to in
            try files.copyItem(at: from, to: to)
            try makeApp(destination, version: "1.0.0")
        }
        await runOffer()
        XCTAssertEqual(alerts, [.install, .failed])
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "1.0.0")
    }

    func testRejectsChangedIdentifierEvenWithValidSignature() async throws {
        offer.copy = { [self] _, url in try makeApp(url, version: "0.10.0", id: "example.other") }
        try await checkFailedUpdate()
    }

    func testRejectsCopyTamperedWithWhileWaitingForQuit() async throws {
        running = true
        try makeApp(destination, version: "0.9.0")
        offer.validSignature = { _, _ in true }
        var staged: URL?
        offer.copy = { [self] from, to in
            try files.copyItem(at: from, to: to)
            staged = to
        }
        offer.quit = { [self] _ in
            guard let staged else { XCTFail("Expected a staged copy"); return .stillRunning }
            try? Data("modified".utf8).write(to: payload(staged))
            running = false
            return .quit
        }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .failed])
        XCTAssertEqual(opened, [destination])
        try checkFiles(version: "0.9.0")
    }

    func testFailedSwapLeavesInstalledVersionIntact() async throws {
        var attempted = false
        offer.swap = { _, _, _ in
            attempted = true
            throw CocoaError(.fileWriteNoPermission)
        }
        try await checkFailedUpdate()
        XCTAssertTrue(attempted)
    }

    func testRunningCopyThatStaysPreventsSwap() async throws {
        try makeApp(destination, version: "0.9.0")
        running = true
        offer.quit = { timeout in
            XCTAssertEqual(timeout, .seconds(10))
            return .stillRunning
        }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .stillRunning])
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "0.9.0")
    }

    func testCopyStartingAfterPromptBlocksSwapWithoutUnannouncedQuit() async throws {
        try makeApp(destination, version: "0.9.0")
        offer.copy = { [self] from, to in
            try files.copyItem(at: from, to: to)
            running = true
        }
        await runOffer()
        XCTAssertEqual(alerts, [.update, .stillRunning])
        XCTAssertTrue(quitRequests.isEmpty)
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "0.9.0")
    }

    func testRelaunchAfterQuitBlocksSwap() async throws {
        try makeApp(destination, version: "0.9.0")
        running = true
        offer.quit = { _ in .quit }
        offer.swap = { _, _, _ in XCTFail("Another process is running") }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .stillRunning])
        try checkFiles(version: "0.9.0")
    }

    func testSwapFailureReopensOnlyAnAppTheInstallerQuit() async throws {
        try makeApp(destination, version: "0.9.0")
        offer.swap = { _, _, _ in throw CocoaError(.fileWriteNoPermission) }
        running = true
        await runOffer()
        XCTAssertEqual(opened, [destination])
        opened = []
        running = true
        offer.quit = { [self] _ in
            running = false
            return .notRunning
        }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .failed, .updateRunning, .failed])
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "0.9.0")
    }

    func testLaunchFailureReopensOriginalAfterRollback() async throws {
        try makeApp(destination, version: "0.9.0")
        running = true
        var attempts: [NSNumber] = []
        let original = try XCTUnwrap(files.attributesOfItem(atPath: destination.path)[.systemFileNumber] as? NSNumber)
        offer.open = { [self] url in
            attempts.append(try XCTUnwrap(files.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber))
            if attempts.count == 1 { throw CocoaError(.fileReadUnknown) }
        }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .failed])
        XCTAssertEqual(attempts.count, 2)
        XCTAssertNotEqual(attempts.first, original)
        XCTAssertEqual(attempts.last, original)
        try checkFiles(version: "0.9.0")
    }

    func testRollbackFailureKeepsBothAppsAndDoesNotReopenReplacement() async throws {
        try makeApp(destination, version: "0.9.0")
        running = true
        let swap = offer.swap
        offer.swap = { [self] from, to, replacing in
            if from == destination { throw CocoaError(.fileWriteNoPermission) }
            try swap(from, to, replacing)
        }
        offer.open = { [self] url in
            opened.append(url)
            throw CocoaError(.fileReadUnknown)
        }
        await runOffer()
        XCTAssertEqual(alerts, [.updateRunning, .failed])
        XCTAssertEqual(opened, [destination])
        let entries = try files.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)
        let folder = try XCTUnwrap(entries.first { $0.lastPathComponent.hasPrefix(".askkey-install-") })
        let saved = folder.appendingPathComponent("Ask Key.app/Contents/Info.plist")
        let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: saved), format: nil) as? [String: String]
        XCTAssertEqual(info?["CFBundleShortVersionString"], "0.9.0")
        XCTAssertTrue(files.contentsEqual(atPath: source.path, andPath: destination.path))
    }

    func testFailedOpenRollsBackInstallAndUpdate() async throws {
        offer.open = { _ in throw CocoaError(.fileReadUnknown) }
        await runOffer()
        XCTAssertEqual(alerts, [.install, .failed])
        try checkFiles(version: nil)
        alerts = []
        try await checkFailedUpdate()
    }

    private func checkFailedUpdate() async throws {
        try makeApp(destination, version: "0.9.0")
        let before = try files.attributesOfItem(atPath: destination.path)[.systemFileNumber] as? NSNumber
        await runOffer()
        XCTAssertEqual(alerts, [.update, .failed])
        XCTAssertTrue(opened.isEmpty)
        try checkFiles(version: "0.9.0")
        XCTAssertEqual(try files.attributesOfItem(atPath: destination.path)[.systemFileNumber] as? NSNumber, before)
    }
}
