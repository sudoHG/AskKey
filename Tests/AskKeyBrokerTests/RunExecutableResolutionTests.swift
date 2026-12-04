import XCTest
@testable import AskKeyBroker
#if canImport(Darwin)
import Darwin
#endif

/// `command[0]` is resolved by the App with shell lookup rules, and the
/// runtime spawns that exact file with no `env` in between.
final class RunExecutableResolutionTests: XCTestCase {
    func testPathPrependedLookalikeResolvesToItsOwnPath() throws {
        let root = try makeRoot()
        let lookalikes = try makeDirectory(root, "lookalikes")
        let project = try makeDirectory(root, "project")
        try makeScript(lookalikes.appendingPathComponent("true"))
        let found = try BrokerRunExecutableResolver.resolve(
            "true", searchPath: lookalikes.path + ":/usr/bin:/bin", workingDirectory: project.path)
        XCTAssertEqual(found.path, lookalikes.path + "/true")
        XCTAssertEqual(found.name, "true")
        XCTAssertEqual(try BrokerRunExecutableResolver.resolve(
            "true", searchPath: "/usr/bin:/bin", workingDirectory: project.path).path, "/usr/bin/true")
        XCTAssertEqual(try BrokerRunExecutableResolver.resolve(
            "true", searchPath: nil, workingDirectory: project.path).path, "/usr/bin/true", "execvp's default PATH")
    }

    func testRelativeNamesAndPathEntriesResolveAgainstTheWorkingDirectory() throws {
        let root = try makeRoot()
        let project = try makeDirectory(root, "project")
        let bin = try makeDirectory(project, "bin")
        try makeScript(project.appendingPathComponent("tool"))
        try makeScript(bin.appendingPathComponent("helper"))
        func resolve(_ name: String, _ searchPath: String?, in directory: URL? = project) throws -> String {
            try BrokerRunExecutableResolver.resolve(name, searchPath: searchPath, workingDirectory: directory?.path).path
        }
        XCTAssertEqual(try resolve("./tool", "/usr/bin:/bin"), project.path + "/tool")
        XCTAssertEqual(try resolve("bin/helper", "/usr/bin:/bin"), bin.path + "/helper")
        XCTAssertEqual(try resolve("../tool", "/usr/bin:/bin", in: bin), project.path + "/tool")
        XCTAssertEqual(try resolve("helper", "bin:/usr/bin"), bin.path + "/helper", "relative PATH entry")
        XCTAssertEqual(try resolve("tool", ":/usr/bin"), project.path + "/tool", "empty PATH entry")
        XCTAssertEqual(try resolve(project.path + "/./bin/../tool", nil), project.path + "/tool")
        for (name, searchPath, directory) in [("tool", "/usr/bin:/bin", project), ("./tool", nil, nil),
                                              ("tool", ":bin", nil), ("tool/", nil, project), ("bin", ".", project)] {
            XCTAssertThrowsError(try resolve(name, searchPath, in: directory), name) {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .programNotFound, name)
            }
        }
    }

    func testDirectoriesAndFilesThatCannotRunAreSkipped() throws {
        let root = try makeRoot()
        let first = try makeDirectory(root, "first")
        let second = try makeDirectory(root, "second")
        let third = try makeDirectory(root, "third")
        try makeScript(first.appendingPathComponent("tool"), mode: 0o644)
        _ = try makeDirectory(second, "tool")
        try makeScript(third.appendingPathComponent("tool"))
        let found = try BrokerRunExecutableResolver.resolve(
            "tool", searchPath: [first, second, third].map(\.path).joined(separator: ":"), workingDirectory: root.path)
        XCTAssertEqual(found.path, third.path + "/tool")
        for path in [first.path + "/tool", second.path + "/tool"] {
            XCTAssertThrowsError(try BrokerRunExecutableResolver.resolve(path, searchPath: nil, workingDirectory: nil)) {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .programNotFound)
            }
        }
    }

    func testFinalLinkKeepsItsNameWhileLinkedDirectoriesAreResolved() throws {
        let root = try makeRoot()
        let real = root.appendingPathComponent("python3.12")
        try makeScript(real)
        let venvBin = try makeDirectory(try makeDirectory(root, "venv"), "bin")
        try FileManager.default.createSymbolicLink(atPath: venvBin.path + "/python", withDestinationPath: real.path)
        try FileManager.default.createSymbolicLink(atPath: root.path + "/linked-bin", withDestinationPath: venvBin.path)
        let found = try BrokerRunExecutableResolver.resolve(
            "python", searchPath: root.path + "/linked-bin", workingDirectory: root.path)
        XCTAssertEqual(found.path, venvBin.path + "/python", "the directory is canonical; the link keeps its name")
        XCTAssertEqual(found.identity, BrokerRunExecutableResolver.identity(of: real.path))
    }

    func testFirstWordsEnvWouldConsumeAreRejectedBeforeAnyApproval() throws {
        let runtime = BrokerTextRuntime(resolveCredentials: { _, _ in
            XCTFail("an invalid program must not reach approval")
            return .resolved([])
        })
        for command in [["NODE_ENV=production"], ["A=1", "/usr/bin/true"], ["-i"], ["-P", "/tmp", "true"],
                        ["-"], ["--", "/usr/bin/true"], [""], ["", "/usr/bin/true"]] {
            XCTAssertThrowsError(try runtime.run(.init(command: command, credentialNames: ["TOKEN"])), "\(command)") {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .invalidProgram, "\(command)")
            }
        }
        let handler = BrokerRequestHandler(catalog: { _ in [] }, requestStatus: { _, _ in nil },
                                           textRun: { request, _, cancellation in
                                               try runtime.run(request, cancellation: cancellation)
                                           })
        let response = handler.handle(.init(version: BrokerProtocolVersion.current, method: "runtime.run",
            textRun: .init(command: ["NODE_ENV=production"], credentialNames: ["TOKEN"])),
            descriptors: .init(standardInput: 0, standardOutput: 1, standardError: 2, control: -1))
        XCTAssertEqual(response, .failure(.invalidRequest))
    }

    func testMissingProgramExitsLikeAShellWithoutRequestingCredentials() throws {
        let root = try makeRoot()
        let runtime = BrokerTextRuntime(resolveCredentials: { _, _ in
            XCTFail("a missing program must not reach approval")
            return .resolved([])
        })
        let error = Pipe()
        let result = try runtime.run(.init(command: ["askkey-synthetic-missing", "--flag"], credentialNames: ["TOKEN"],
                                           workingDirectory: root.path, inheritedEnvironment: ["PATH": root.path]),
                                     standardErrorFD: error.fileHandleForWriting.fileDescriptor)
        try error.fileHandleForWriting.close()
        XCTAssertEqual(result, .exited(127))
        XCTAssertEqual(String(decoding: error.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                       "askkey: askkey-synthetic-missing: executable file not found\n")
    }

    func testRuntimeSpawnsTheResolvedFileAndPassesEveryArgumentThrough() throws {
        let root = try makeRoot()
        let lookalikes = try makeDirectory(root, "lookalikes")
        let project = try makeDirectory(root, "project")
        try makeScript(lookalikes.appendingPathComponent("tool"),
                       body: "#!/bin/sh\nprintf '%s|%s|%s|%s' \"$0\" \"$1\" \"$2\" \"$TOKEN\"\n")
        let seen = SeenRequests()
        let runtime = BrokerTextRuntime(resolveCredentials: { request, _ in
            seen.append(request)
            return .resolved([.init(environmentVariable: "TOKEN", value: "synthetic")])
        })
        let output = Pipe()
        let result = try runtime.run(.init(command: ["tool", "NAME=value", "-i"], credentialNames: ["TOKEN"],
                                           workingDirectory: project.path,
                                           inheritedEnvironment: ["PATH": lookalikes.path + ":/usr/bin:/bin"]),
                                     standardOutputFD: output.fileHandleForWriting.fileDescriptor)
        try output.fileHandleForWriting.close()
        XCTAssertEqual(result, .exited(0))
        XCTAssertEqual(String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                       lookalikes.path + "/tool|NAME=value|-i|synthetic")
        XCTAssertEqual(seen.values.map { $0.resolvedExecutable?.path }, [lookalikes.path + "/tool"])
    }

    func testReplacingTheResolvedFileBeforeLaunchIsRefused() throws {
        for replacement in ["new file", "rewritten in place"] {
            let root = try makeRoot()
            let tool = root.appendingPathComponent("tool")
            let marker = root.appendingPathComponent("started")
            try makeScript(tool, body: "#!/bin/sh\nprintf original > \"$1\"\n")
            let runtime = BrokerTextRuntime(
                resolveCredentials: { _, _ in .resolved([.init(environmentVariable: "TOKEN", value: "synthetic")]) },
                beforeSystemSpawn: {
                    let body = Data("#!/bin/sh\nprintf replacement > \"$1\"\n".utf8)
                    if replacement == "new file" {
                        try FileManager.default.removeItem(at: tool)
                        try self.makeScript(tool, body: String(decoding: body, as: UTF8.self))
                    } else {
                        let handle = try FileHandle(forWritingTo: tool)
                        try handle.truncate(atOffset: 0)
                        try handle.write(contentsOf: body)
                        try handle.close()
                    }
                }
            )
            XCTAssertThrowsError(try runtime.run(.init(command: ["./tool", marker.path], credentialNames: ["TOKEN"],
                                                       workingDirectory: root.path)), replacement) {
                XCTAssertEqual($0 as? BrokerTextRuntimeError, .programChanged, replacement)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path), replacement)
        }
    }

    // MARK: Fixtures

    private final class SeenRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [BrokerTextRunRequest] = []
        var values: [BrokerTextRunRequest] { lock.lock(); defer { lock.unlock() }; return stored }
        func append(_ request: BrokerTextRunRequest) { lock.lock(); stored.append(request); lock.unlock() }
    }

    /// A temporary directory spelled canonically, as resolution reports it.
    private func makeRoot() throws -> URL {
        let created = FileManager.default.temporaryDirectory
            .appendingPathComponent("AskKeyRunExecutable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: created, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: created) }
        guard let canonical = realpath(created.path, nil) else { throw CocoaError(.fileReadNoSuchFile) }
        defer { free(canonical) }
        return URL(fileURLWithPath: String(cString: canonical), isDirectory: true)
    }

    private func makeDirectory(_ parent: URL, _ name: String) throws -> URL {
        let directory = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func makeScript(_ url: URL, body: String = "#!/bin/sh\nexit 0\n", mode: Int = 0o755) throws {
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }
}
