import Foundation
import XCTest
import AskKeyBroker
@testable import AskKeyVault

/// The denied list itself, and the run-time refusal of credentials that
/// already have such a mapping (ADR 0017).
final class DeliveryEnvironmentPolicyTests: DeliveryEnvironmentPolicyTestCase {
    static let deniedNames = [
        "PATH", "BASH_ENV", "ENV", "ZDOTDIR", "PROMPT_COMMAND", "PS4", "SHELLOPTS", "BASHOPTS",
        "NODE_OPTIONS", "NODE_PATH", "PYTHONSTARTUP", "PYTHONPATH", "PYTHONHOME", "PYTHONBREAKPOINT",
        "PERL5OPT", "PERL5LIB", "PERLLIB", "PERL5DB", "RUBYOPT", "RUBYLIB",
        "JAVA_TOOL_OPTIONS", "_JAVA_OPTIONS", "JDK_JAVA_OPTIONS", "CLASSPATH", "OPENSSL_CONF",
        "GIT_SSH", "GIT_SSH_COMMAND", "GIT_EXEC_PATH", "GIT_ASKPASS", "GIT_EDITOR", "GIT_PAGER",
        "GIT_EXTERNAL_DIFF", "GIT_PROXY_COMMAND", "GIT_TEMPLATE_DIR", "SSH_ASKPASS",
        "EDITOR", "VISUAL", "PAGER", "MANPAGER", "LESSOPEN", "LESSCLOSE",
    ]

    static let prefixedNames = [
        "DYLD_", "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "LD_", "LD_PRELOAD", "LD_LIBRARY_PATH",
        "GIT_CONFIG", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0",
        "GIT_CONFIG_VALUE_0", "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_NOSYSTEM", "LUA_INIT", "LUA_INIT_5_4",
    ]

    func testEveryListedNameAndPrefixIsDeniedInAnyCase() {
        for name in Self.deniedNames + Self.prefixedNames {
            for spelling in [name, name.lowercased(), mixedCase(name)] {
                XCTAssertTrue(DeliveryEnvironmentPolicy.denies(spelling), spelling)
            }
        }
    }

    func testOrdinaryAndPerToolConfigurationNamesStayAllowed() {
        let allowed = [
            "HOME", "TMPDIR", "SHELL", "KUBECONFIG", "AWS_CONFIG_FILE", "AWS_SECRET_ACCESS_KEY", "GITHUB_TOKEN",
            "GH_TOKEN", "API_KEY", "SSH_AUTH_SOCK", "PATH_TOKEN", "MY_PATH", "ENVIRONMENT", "LDAP_PASSWORD",
            "DYLD", "LD", "GIT_TOKEN", "GIT_CONFI", "LUA_PATH", "NODE_ENV", "PYTHON_TOKEN", "EDITOR_TOKEN",
            "PS1", "PAGER_DUTY_KEY",
        ]
        for name in allowed {
            XCTAssertFalse(DeliveryEnvironmentPolicy.denies(name), name)
            XCTAssertFalse(DeliveryEnvironmentPolicy.denies(name.lowercased()), name)
        }
        // Only ASCII letters are upper-cased: under Unicode rules U+017F
        // becomes S and U+0131 becomes I.
        XCTAssertFalse(DeliveryEnvironmentPolicy.denies("BA\u{17F}H_ENV"))
        XCTAssertFalse(DeliveryEnvironmentPolicy.denies("ED\u{131}TOR"))
    }

    func testWritesRefuseNewMappingsAndCarryOnlyTheSameItemsUnchangedDelivery() throws {
        let path = BrokerComponentDelivery.environmentVariable("PATH")
        XCTAssertNil(DeliveryEnvironmentPolicy.firstDenied([.environmentVariable("TOKEN"), .none]))
        XCTAssertEqual(DeliveryEnvironmentPolicy.firstDenied([.none, .temporaryFile("bash_env"), path]), "bash_env")

        let stored: [(name: String, delivery: CredentialComponentDelivery)] = [("Search", path), ("Token", .environmentVariable("TOKEN"))]
        func change(_ items: [(name: String, delivery: CredentialComponentDelivery)]) -> String? {
            DeliveryEnvironmentPolicy.firstDeniedChange(items, keeping: stored)
        }
        // The same item, by normalized name, with exactly the stored delivery.
        XCTAssertNil(change([("Search", path), ("Token", .environmentVariable("TOKEN"))]))
        XCTAssertNil(change([("SEARCH", path)]))
        XCTAssertNil(change([("Token", .none), ("Other", .environmentVariable("OTHER"))]))
        // Another item, another form or another spelling is a new mapping.
        XCTAssertEqual(change([("Other", path)]), "PATH")
        XCTAssertEqual(change([("Token", path)]), "PATH")
        XCTAssertEqual(change([("Search", .temporaryFile("PATH"))]), "PATH")
        XCTAssertEqual(change([("Search", .environmentVariable("Path"))]), "Path")
        XCTAssertEqual(DeliveryEnvironmentPolicy.firstDeniedChange([("Search", path)], keeping: []), "PATH")

        let denied = DeliveryEnvironmentPolicy.DeniedMapping(name: "PATH")
        XCTAssertEqual(denied.errorDescription, "Change the mapping PATH to use this credential.")
        XCTAssertThrowsError(try DeliveryEnvironmentPolicy.checkDelivery(["TOKEN", "Node_Options"])) {
            XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping)
        }
        XCTAssertNoThrow(try DeliveryEnvironmentPolicy.checkDelivery(["TOKEN", "HOME"]))
    }

    func testDeniedMappingFirstOrLastRefusesTheWholeRequestBeforeAnyApproval() throws {
        let library = try makeLibrary()
        let vault = library.vault
        _ = try vault.createTextCredential(.init(name: "Alpha", value: "synthetic-alpha",
                                                 environmentVariable: "ALPHA_TOKEN"), using: .allow)
        _ = try vault.createTextCredential(.init(name: "Gamma", value: "synthetic-gamma",
                                                 environmentVariable: "GAMMA_TOKEN", permission: .allowed), using: .allow)
        try storeExisting(.init(name: "Beta", components: [
            .init(name: "Token", value: .text("synthetic-beta"), delivery: .environmentVariable("NODE_OPTIONS")),
        ]), in: library)
        try storeExisting(.init(name: "Delta", components: [
            .init(name: "Token", value: .text("synthetic-delta"), delivery: .environmentVariable("DELTA_TOKEN")),
            .init(name: "Script", value: .text("synthetic-script"), delivery: .temporaryFile("bash_env")),
        ], permission: .allowed), in: library)

        for names in [["Beta", "Alpha", "Gamma"], ["Alpha", "Gamma", "Beta"], ["Delta", "Alpha"], ["Alpha", "Gamma", "Delta"]] {
            let request = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: names)
            XCTAssertThrowsError(try vault.brokerTextCredentials(for: request, cancellation: .init()), "\(names)") {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping, "\(names)")
            }
            XCTAssertEqual(vault.approvalRequests.pendingRequests(), [], "\(names)")
            XCTAssertEqual(vault.approvalRequests.activeTimedAllowances(), [], "\(names)")
            XCTAssertEqual(deliveredFiles(library), [], "\(names)")
        }
        XCTAssertFalse(try vault.listCredentialAccessRecords().contains { $0.operation == .runtimeRead })

        // The same credentials without the denied one still ask as before.
        let ordinary = BrokerTextRunRequest(command: ["/usr/bin/true"], credentialNames: ["Alpha", "Gamma"])
        guard case .approvalRequired(let tickets) = try vault.brokerTextCredentials(for: ordinary, cancellation: .init()) else {
            return XCTFail("Alpha still needs an approval")
        }
        XCTAssertEqual(tickets.count, 1)
        XCTAssertEqual(vault.approvalRequests.pendingRequests().count, 1)
    }

    func testRunThroughTheBrokerRuntimeNeverStartsTheTarget() throws {
        let library = try makeLibrary()
        try storeExisting(.init(name: "Preload", components: [
            .init(name: "Library", value: .file(filename: "synthetic.dylib", bytes: Data("synthetic".utf8)),
                  delivery: .temporaryFile("DYLD_INSERT_LIBRARIES")),
        ], permission: .allowed), in: library)
        let marker = library.root.appendingPathComponent("target-started")
        let vault = library.vault
        let runtime = BrokerTextRuntime(resolveCredentials: { request, cancellation in
            try vault.brokerTextCredentials(for: request, cancellation: cancellation)
        })
        let request = BrokerTextRunRequest(command: ["/usr/bin/touch", marker.path], credentialNames: ["Preload"])
        XCTAssertThrowsError(try runtime.run(request)) {
            XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(deliveredFiles(library), [])
        XCTAssertEqual(vault.approvalRequests.pendingRequests(), [])
    }

    /// The runtime checks again at spawn, for values and temporary-file paths,
    /// whatever the resolver returns.
    func testRuntimeRefusesDeniedTextAndTemporaryFileMappingsAtSpawn() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyDeliveryPolicy-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let delivered = directory.appendingPathComponent("delivered").path
        let cases: [[BrokerTextCredential]] = [
            [.init(environmentVariable: "ld_preload", value: "synthetic")],
            [.init(environmentVariable: "SYNTHETIC_TOKEN", value: "synthetic"), .init(environmentVariable: "BASH_ENV", value: delivered)],
            [.init(environmentVariable: "GIT_CONFIG_KEY_0", value: delivered), .init(environmentVariable: "SYNTHETIC_TOKEN", value: "synthetic")],
        ]
        for (index, credentials) in cases.enumerated() {
            let marker = directory.appendingPathComponent("started-\(index)")
            let runtime = BrokerTextRuntime(resolveCredentials: { request, _ in
                .resolved(credentials, resolvedRequestCount: request.credentialNames.count)
            })
            let request = BrokerTextRunRequest(command: ["/usr/bin/touch", marker.path],
                                               credentialNames: credentials.indices.map { "Synthetic \($0)" })
            XCTAssertThrowsError(try runtime.run(request), "\(index)") {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidCredentialMapping, "\(index)")
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), "\(index)")
        }
        let marker = directory.appendingPathComponent("started-allowed")
        let allowed = BrokerTextRuntime(resolveCredentials: { _, _ in
            .resolved([.init(environmentVariable: "SYNTHETIC_TOKEN", value: delivered)])
        })
        XCTAssertEqual(try allowed.run(.init(command: ["/usr/bin/touch", marker.path], credentialNames: ["Synthetic"])), .exited(0))
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    private func mixedCase(_ name: String) -> String {
        String(name.enumerated().map { $0.offset.isMultiple(of: 2) ? Character($0.element.lowercased()) : $0.element })
    }
}

class DeliveryEnvironmentPolicyTestCase: XCTestCase {
    private var libraries: [AgentAccessPolicyLibrary] = []

    override func tearDownWithError() throws {
        for library in libraries { try library.close() }
        libraries = []
    }

    /// An open library with a management session.
    func makeLibrary(approvals: BrokerApprovalStateMachine = .init(authenticate: { _ in true })) throws -> AgentAccessPolicyLibrary {
        let library = try AgentAccessPolicyLibrary(approvals: approvals)
        libraries.append(library)
        try library.vault.beginManagementSession(using: .allow)
        return library
    }

    /// Stores a credential as an earlier version or a backup would have,
    /// without the write policy, and returns its ID.
    @discardableResult
    func storeExisting(_ input: BundleCredentialInput, in library: AgentAccessPolicyLibrary) throws -> String {
        let record = try library.vault.preparedBundleRecord(from: input, id: UUID().uuidString,
                                                            key: library.key, existing: nil)
        try library.store.insertCredential(record)
        return record.id
    }

    /// Gives a stored single text or file credential `mapping` without the
    /// write policy, as an earlier version could have saved it.
    func storeExistingMapping(_ mapping: String, on id: String, in library: AgentAccessPolicyLibrary) throws {
        let key = try library.key
        var record = try XCTUnwrap(library.store.fetchCredential(id: id))
        let kind = try XCTUnwrap(CredentialPayloadKind(rawValue: record.payloadKind))
        record.encryptedEnvironmentVariable = try VaultCrypto.encrypt(mapping, using: key)
        record.encryptedComponentMetadata = try CredentialComponentMetadata(singleKind: kind, mapping: mapping)
            .encrypted(using: key)
        try library.store.updateCredential(record)
    }

    func deliveredFiles(_ library: AgentAccessPolicyLibrary) -> [String] {
        let root = library.root.appendingPathComponent("deliveries")
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles])
        return (enumerator?.allObjects as? [URL] ?? []).filter {
            (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
        }.map(\.lastPathComponent)
    }
}
