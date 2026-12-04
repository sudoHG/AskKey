import AppKit
import SwiftUI
import XCTest
import AskKeyBroker
@testable import AskKeyAppKit
@testable import AskKeyVault

/// Renders read approval cards whose command line starts with the absolute
/// path the App resolved for `command[0]`, in English and Simplified Chinese,
/// as 2x PNGs through the production panel factory: a `gh` a requester put
/// first in PATH, and `git` found in /usr/bin. Each card comes from a real
/// synthetic-Vault approval. Nothing is ordered in. Set
/// `REMOTE_APPROVAL_RENDER_DIRECTORY` to keep the PNGs; they go to its
/// `runtime-target` folder.
@MainActor
final class RuntimeTargetApprovalRenderTests: AskKeyAppTestCase {
    private var directory: URL!
    private var keepsRenders = false
    private var root: URL!
    private var previousIcon: NSImage?

    override func setUp() async throws {
        if let path = ProcessInfo.processInfo.environment["REMOTE_APPROVAL_RENDER_DIRECTORY"] {
            directory = URL(fileURLWithPath: path, isDirectory: true)
                .appendingPathComponent("runtime-target", isDirectory: true)
            keepsRenders = true
        } else {
            directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyRuntimeTargetRenders-\(UUID().uuidString)", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyRender-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        let canonical = try XCTUnwrap(realpath(created.path, nil))
        root = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
        free(canonical)
        _ = NSApplication.shared
        previousIcon = NSApp.applicationIconImage
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        NSApp.applicationIconImage = NSImage(contentsOf: repository.appendingPathComponent("assets/AppIcon.icon/Assets/AppIcon.png"))
    }

    override func tearDown() async throws {
        NSApp.applicationIconImage = previousIcon
        try? FileManager.default.removeItem(at: root)
        if !keepsRenders { try? FileManager.default.removeItem(at: directory) }
    }

    func testReadCardsShowTheResolvedPathInBothLanguages() throws {
        let lookalikes = root.appendingPathComponent("lookalikes", isDirectory: true)
        let project = root.appendingPathComponent("project", isDirectory: true)
        for folder in [lookalikes, project] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let gh = lookalikes.appendingPathComponent("gh")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        let cases: [(label: String, command: [String], path: String, shown: String)] = [
            ("path-lookalike", ["gh", "pr", "create", "--fill"], lookalikes.path + ":/usr/bin:/bin",
             gh.path + " pr create --fill"),
            ("usr-bin", ["git", "push", "origin", "main"], "/usr/bin:/bin", "/usr/bin/git push origin main"),
        ]
        var names: [String] = []
        try ApprovalCardFixtures.withLanguages { language in
            let tag = language == "en" ? "en" : "zh"
            for (index, item) in cases.enumerated() {
                let request = try pendingRead(command: item.command, path: item.path, directory: project.path,
                                              operationID: "synthetic-\(tag)-\(item.label)")
                XCTAssertEqual(request.display?.commandLine, item.shown, item.label)
                for expanded in [false, true] {
                    let name = "0\(index + 1)-\(tag)-\(item.label)-\(expanded ? "details" : "collapsed")"
                    try renderPanel(request, expanded: expanded, as: name)
                    names.append(name)
                }
            }
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(Set(files), Set(names.map { $0 + ".png" }))
        XCTAssertEqual(names.count, 8)
    }

    /// A pending read from a real synthetic Vault, resolved as the runtime
    /// resolves it.
    private func pendingRead(command: [String], path: String, directory: String,
                             operationID: String) throws -> BrokerApprovalOperationRequest {
        let library = try AgentAccessPolicyTestLibrary(approvalRequests: BrokerApprovalStateMachine(authenticate: { _ in true }))
        defer { try? library.close() }
        try library.vault.beginManagementSession(using: .allow)
        _ = try library.vault.createTextCredential(.init(name: "GitHub", value: "synthetic-value",
            environmentVariable: "GH_TOKEN", permission: .ask), using: .allow)
        let run = BrokerTextRunRequest(operationID: operationID, command: command, credentialNames: ["GitHub"],
            workingDirectory: directory, inheritedEnvironment: ["PATH": path],
            callerName: "Codex", callerPurpose: "Open the synthetic pull request")
        guard case .approvalRequired = try library.vault.brokerTextCredentials(
            for: run.resolving(try BrokerRunExecutableResolver.resolve(run)), cancellation: .init()) else {
            throw CocoaError(.featureUnsupported, userInfo: [NSDebugDescriptionErrorKey: "expected a pending approval"])
        }
        return try XCTUnwrap(library.vault.approvalRequests.pendingRequests().first?.request)
    }

    private func renderPanel(_ request: BrokerApprovalOperationRequest, expanded: Bool, as name: String) throws {
        let prompt = FrozenAgentApprovalPrompt(request: request, trustedCredentialName: "GitHub",
            expiresAt: Date(timeIntervalSinceNow: 300), timedAllowanceEnabled: true,
            detailsExpanded: expanded, finish: { _ in XCTFail("Rendering must never decide") })
        let panel = AppDelegate.makeFrozenApprovalPanel(prompt, visibleFrame: { _ in NSRect(x: 0, y: 0, width: 1440, height: 900) })
        panel.appearance = NSAppearance(named: .aqua)
        defer { panel.contentViewController = nil; panel.close() }
        let content = try XCTUnwrap(panel.contentView)
        for _ in 0..<8 {
            panel.layoutIfNeeded()
            content.layoutSubtreeIfNeeded()
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTAssertFalse(panel.isVisible)
        XCTAssertEqual(content.bounds.width, FrozenAgentApprovalPrompt.width, accuracy: 0.5)
        let frame = try XCTUnwrap(content.superview)
        _ = try RemoteApprovalRenderTests.render(frame) // warm lazy image drawing
        RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02))
        let bitmap = try RemoteApprovalRenderTests.render(frame)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertGreaterThan(png.count, 5_000, "\(name) did not render")
        try png.write(to: directory.appendingPathComponent(name + ".png"), options: .atomic)
    }
}
