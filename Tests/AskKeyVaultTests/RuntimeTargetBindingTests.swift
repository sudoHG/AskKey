import Darwin
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// A read approval names and binds the absolute path the App resolved for
/// `command[0]`, and the Broker launches exactly that file.
final class RuntimeTargetBindingTests: AgentTextWriteTestSupport {
    func testPathPrependedLookalikeIsShownAndBoundByItsRealPath() throws {
        let fixture = try Fixture(self, permission: .ask)
        let lookalike = try fixture.script("lookalikes", "gh")
        let request = fixture.request(["gh", "pr", "create"], path: lookalike.deletingLastPathComponent().path + ":/usr/bin:/bin")
        guard case .approvalRequired = try fixture.runtime.run(request) else { return XCTFail("expected an approval") }
        let approval = try XCTUnwrap(fixture.harness.vault.approvalRequests.pendingRequests().first?.request)
        let display = try XCTUnwrap(approval.display)
        XCTAssertEqual(display.commandLine, lookalike.path + " pr create")
        XCTAssertEqual(display.executableBasename, "gh")
        let executable = try BrokerRunExecutableResolver.resolve(request)
        XCTAssertEqual(executable.path, lookalike.path)
        let record = try XCTUnwrap(fixture.harness.store.fetchCredential(id: fixture.credentialID))
        let metadata = try CredentialComponentMetadata.read(from: record, using: fixture.harness.key)
        XCTAssertEqual(approval.payloadDigest, try RuntimeReadApprovalBinding(request: request, executable: executable,
            credentialID: fixture.credentialID, metadata: metadata).payloadDigest())
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.marker.path))
    }

    func testReplacingTheApprovedFileIsRefusedAtRetryAndAtLaunch() throws {
        for moment in ["retry", "launch"] {
            let fixture = try Fixture(self, permission: .ask)
            let tool = try fixture.script("project", "tool")
            let request = fixture.request(["./tool"], path: "/usr/bin:/bin")
            guard case .approvalRequired(_, let tickets) = try fixture.runtime.run(request) else {
                return XCTFail("expected an approval: \(moment)")
            }
            XCTAssertEqual(fixture.harness.vault.approvalRequests.pendingRequests().first?.request.display?.commandLine,
                           tool.path, moment)
            for ticket in tickets {
                _ = try fixture.harness.vault.approvalRequests.decide(
                    requestID: ticket.requestID, capability: ticket.capability, decision: .once)
            }
            if moment == "retry" {
                try fixture.replace(tool)
                XCTAssertThrowsError(try fixture.runtime.run(request), moment) {
                    XCTAssertEqual($0 as? BrokerApprovalError, .payloadMismatch, moment)
                }
            } else {
                fixture.beforeLaunch.set { try fixture.replace(tool) }
                XCTAssertThrowsError(try fixture.runtime.run(request), moment) {
                    XCTAssertEqual($0 as? BrokerTextRuntimeError, .programChanged, moment)
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.marker.path), moment)
        }
    }

    func testAllowAndTimedAllowanceLaunchWhatTheyResolve() throws {
        let allow = try Fixture(self, permission: .allowed)
        let allowed = try allow.script("bin", "tool")
        XCTAssertEqual(try allow.runtime.run(allow.request(["tool"], path: allowed.deletingLastPathComponent().path)),
                       .exited(0))
        XCTAssertEqual(try allow.started(), allowed.path + "|synthetic-value")

        let timed = try Fixture(self, permission: .ask)
        try timed.harness.vault.updateTimedAllowance(enabled: true, minutes: 30)
        let first = try timed.script("first", "tool")
        let second = try timed.script("second", "tool")
        let request = timed.request(["tool"], path: first.deletingLastPathComponent().path)
        guard case .approvalRequired(_, let tickets) = try timed.runtime.run(request) else {
            return XCTFail("expected an approval")
        }
        for ticket in tickets {
            _ = try timed.harness.vault.approvalRequests.decide(
                requestID: ticket.requestID, capability: ticket.capability, decision: .timedAllow(duration: nil))
        }
        XCTAssertEqual(try timed.runtime.run(request), .exited(0))
        XCTAssertEqual(try timed.started(), first.path + "|synthetic-value")
        let later = timed.request(["tool"], path: second.deletingLastPathComponent().path)
        XCTAssertEqual(try timed.runtime.run(later), .exited(0), "the allowance covers the credential")
        XCTAssertEqual(try timed.started(), second.path + "|synthetic-value")
    }

    // MARK: Fixture

    final class LaunchHook: @unchecked Sendable {
        private let lock = NSLock()
        private var action: (() throws -> Void)?
        func set(_ action: @escaping () throws -> Void) { lock.lock(); self.action = action; lock.unlock() }
        func fire() throws {
            lock.lock(); let current = action; action = nil; lock.unlock()
            try current?()
        }
    }

    /// One Vault with a synthetic "Synthetic" text credential delivered as
    /// TOKEN, a canonical temporary root and a runtime asking that Vault.
    struct Fixture {
        let harness: Harness
        let root: URL
        let marker: URL
        let credentialID: String
        let beforeLaunch = LaunchHook()
        let runtime: BrokerTextRuntime

        init(_ test: AgentTextWriteTestSupport, permission: CredentialPermission) throws {
            harness = try test.makeHarness { _ in true }
            let created = FileManager.default.temporaryDirectory
                .appendingPathComponent("AskKeyRuntimeTarget-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
            test.addTeardownBlock { try? FileManager.default.removeItem(at: created) }
            guard let canonical = realpath(created.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
            root = URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
            free(canonical)
            marker = root.appendingPathComponent("started")
            try FileManager.default.createDirectory(at: root.appendingPathComponent("project"), withIntermediateDirectories: true)
            credentialID = try harness.vault.createTextCredential(.init(name: "Synthetic", value: "synthetic-value",
                environmentVariable: "TOKEN", permission: permission), using: .allow).id
            let vault = harness.vault
            let hook = beforeLaunch
            runtime = BrokerTextRuntime(resolveCredentials: { request, cancellation in
                try vault.brokerTextCredentials(for: request, cancellation: cancellation)
            }, beforeSystemSpawn: { try hook.fire() })
        }

        /// An executable that records the path it was started from and the
        /// delivered value.
        func script(_ directory: String, _ name: String) throws -> URL {
            let folder = root.appendingPathComponent(directory, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent(name)
            try write(url, body: "#!/bin/sh\nprintf '%s|%s' \"$0\" \"$TOKEN\" > '\(marker.path)'\n")
            return url
        }

        func replace(_ url: URL) throws {
            try FileManager.default.removeItem(at: url)
            try write(url, body: "#!/bin/sh\nprintf replacement > '\(marker.path)'\n")
        }

        func request(_ command: [String], path: String) -> BrokerTextRunRequest {
            .init(command: command, credentialNames: ["Synthetic"], workingDirectory: root.appendingPathComponent("project").path,
                  inheritedEnvironment: ["PATH": path])
        }

        func started() throws -> String {
            defer { try? FileManager.default.removeItem(at: marker) }
            return try String(contentsOf: marker, encoding: .utf8)
        }

        private func write(_ url: URL, body: String) throws {
            try Data(body.utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        }
    }
}
