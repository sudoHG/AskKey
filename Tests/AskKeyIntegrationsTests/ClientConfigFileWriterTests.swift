import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

final class ClientConfigFileWriterTests: XCTestCase {
    private typealias Failure = ClientConfigFileWriter.Failure
    private let accept: (Data) throws -> Void = { _ in }

    func testCreatesMissingFilePrivatelyInNewPrivateDirectories() throws {
        let harness = try Harness(relativePath: ".config/opencode/opencode.json")
        XCTAssertNil(try harness.writer.read())
        let receipt = try harness.writer.write(Data("{}\n".utf8), expecting: nil, readback: accept)
        XCTAssertNil(receipt.before)
        XCTAssertNil(receipt.backup)
        XCTAssertEqual(receipt.after, try harness.writer.read())
        XCTAssertEqual(receipt.after.mode, 0o600)
        XCTAssertEqual(try harness.contents(), "{}\n")
        XCTAssertEqual(try harness.mode(of: harness.file), 0o600)
        XCTAssertEqual(try harness.mode(of: harness.file.deletingLastPathComponent()), 0o700)
        XCTAssertEqual(try harness.mode(of: harness.root.appendingPathComponent(".config")), 0o700)
        XCTAssertEqual(try harness.directoryListing(), ["opencode.json"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.backups.path))
    }

    func testReplacementKeepsModeAndTakesAPrivateBackup() throws {
        for mode in [0o644, 0o600, 0o400] as [mode_t] {
            let harness = try Harness(existing: "{\"a\": 1}\n", mode: mode)
            let planned = try XCTUnwrap(harness.writer.read())
            let receipt = try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned, readback: accept)
            XCTAssertEqual(try harness.contents(), "{\"a\": 2}\n")
            XCTAssertEqual(try harness.mode(of: harness.file), mode)
            XCTAssertEqual(receipt.before, planned)
            let backup = try XCTUnwrap(receipt.backup)
            XCTAssertEqual(try String(contentsOf: backup, encoding: .utf8), "{\"a\": 1}\n")
            XCTAssertEqual(try harness.mode(of: backup), 0o600)
            XCTAssertEqual(try harness.mode(of: harness.backups), 0o700)
            XCTAssertEqual(try harness.backups.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
        }
    }

    func testEqualBytesChangeNothingAndTakeNoBackup() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n")
        let planned = try XCTUnwrap(harness.writer.read())
        let inode = try harness.inode(of: harness.file)
        var seen = Data()
        let receipt = try harness.writer.write(planned.bytes, expecting: planned) { seen = $0 }
        XCTAssertEqual(receipt, .init(before: planned, after: planned, backup: nil))
        XCTAssertEqual(seen, planned.bytes)
        XCTAssertEqual(try harness.inode(of: harness.file), inode, "The file was not replaced")
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.backups.path))
        XCTAssertNoThrow(try harness.writer.rollback(receipt))
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")
    }

    func testChangeAfterPlanningIsRejectedWithoutWriting() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n")
        let planned = try XCTUnwrap(harness.writer.read())
        try harness.replace(with: "{\"user\": true}\n", mode: 0o600)
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: planned, readback: accept) },
                       .concurrentModification)
        XCTAssertEqual(try harness.contents(), "{\"user\": true}\n")

        try harness.replace(with: "{\"a\": 1}\n", mode: 0o644)
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: planned, readback: accept) },
                       .concurrentModification, "A mode change is a change")
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: nil, readback: accept) },
                       .concurrentModification)
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.backups.path))

        let missing = try Harness()
        XCTAssertEqual(failure { try missing.writer.write(Data("{}".utf8), expecting: planned, readback: accept) },
                       .concurrentModification)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.file.path))
    }

    func testWriterThatRacesTheSwapGetsItsFileBack() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        let file = harness.file
        let swaps = SwapCounter()
        let writer = harness.observedWriter { step in
            guard step == .willSwap, swaps.next() == 1 else { return }
            try? Data("other writer\n".utf8).write(to: file, options: .atomic)
        }
        let (underlying, backup) = unwrapped(failure {
            try writer.write(Data("ask key\n".utf8), expecting: planned, readback: accept)
        })
        XCTAssertEqual(underlying, .concurrentModification)
        XCTAssertEqual(swaps.count, 2, "Ask Key's file was swapped in and back out")
        XCTAssertEqual(try harness.contents(), "other writer\n")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(backup), encoding: .utf8), "original\n",
                       "The file is not back at the plan, so the backup is kept and reported")
    }

    func testSaveBetweenRecoveryCheckAndSwapIsKept() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        let file = harness.file
        let swaps = SwapCounter()
        let writer = harness.observedWriter { step in
            guard step == .willSwap else { return }
            // The first save races the swap; the second lands after the
            // recovery check has seen Ask Key's bytes, before the swap back.
            let text = swaps.next() == 1 ? "second writer\n" : "newest save\n"
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
        guard case .interveningWriter(let preserved)? = unwrapped(failure({
            try writer.write(Data("ask key\n".utf8), expecting: planned, readback: accept)
        })).failure else { return XCTFail("Expected the newest save to be kept") }
        XCTAssertEqual(swaps.count, 2)
        // The swap back put the first racing save at the path and moved the newest save to `preserved`.
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "newest save\n")
        XCTAssertEqual(try harness.contents(), "second writer\n")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent, preserved.lastPathComponent].sorted())
    }

    func testPermissionChangeDuringRecoveryIsKept() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        let file = harness.file
        let swaps = SwapCounter()
        let writer = harness.observedWriter { step in
            guard step == .willSwap else { return }
            if swaps.next() == 1 {
                try? Data("second writer\n".utf8).write(to: file, options: .atomic)
            } else {
                chmod(file.path, 0o640)
            }
        }
        guard case .interveningWriter(let preserved)? = unwrapped(failure({
            try writer.write(Data("ask key\n".utf8), expecting: planned, readback: accept)
        })).failure else { return XCTFail("Expected the changed file to be kept") }
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "ask key\n")
        XCTAssertEqual(try harness.mode(of: preserved), 0o640)
        XCTAssertEqual(try harness.contents(), "second writer\n")
    }

    func testTwoInterveningWritersKeepBothFilesAndReportWhere() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        let file = harness.file
        let writer = harness.observedWriter { step in
            let text = step == .willSwap ? "second writer\n" : "third writer\n"
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
        guard case .interveningWriter(let preserved)? = unwrapped(failure({
            try writer.write(Data("ask key\n".utf8), expecting: planned, readback: accept)
        })).failure else { return XCTFail("Expected both files to be kept") }
        XCTAssertEqual(preserved.deletingLastPathComponent().standardizedFileURL,
                       harness.file.deletingLastPathComponent().standardizedFileURL)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "second writer\n")
        XCTAssertEqual(try harness.contents(), "third writer\n")
    }

    func testBackupIsDeletedOnlyWhenTheFailedWriteLeftThePlannedFile() throws {
        struct Rejected: Error {}
        let harness = try Harness(existing: "{\"a\": 1}\n")
        let planned = try harness.writer.read()
        XCTAssertEqual(failure {
            try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned) { _ in throw Rejected() }
        }, .readbackFailed)
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")
        XCTAssertEqual(try harness.backupFiles(), [], "The file is back at the plan: no backup is left")

        let file = harness.file
        let racing = harness.observedWriter { step in
            if step == .willSwap { try? Data("{\"user\": true}\n".utf8).write(to: file, options: .atomic) }
        }
        let (raced, backup) = unwrapped(failure {
            try racing.write(Data("{\"a\": 2}\n".utf8), expecting: planned, readback: accept)
        })
        XCTAssertNotNil(raced)
        XCTAssertEqual(try harness.backupFiles(), [try XCTUnwrap(backup).lastPathComponent])
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(backup), encoding: .utf8), "{\"a\": 1}\n")
    }

    func testReplacementAndRollbackKeepTheFilesGroup() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n", mode: 0o640)
        let inherited = try harness.group(of: harness.file)
        var groups = [gid_t](repeating: 0, count: 64)
        let count = Int(getgroups(Int32(groups.count), &groups))
        guard let narrower = groups.prefix(max(count, 0)).first(where: {
            $0 != inherited && chown(harness.file.path, uid_t.max, $0) == 0
        }) else { throw XCTSkip("The test user belongs to only one group") }
        let planned = try XCTUnwrap(harness.writer.read())
        XCTAssertEqual(planned.group, narrower)
        let receipt = try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned, readback: accept)
        XCTAssertEqual(try harness.group(of: harness.file), narrower, "The temporary took the original group")
        XCTAssertEqual(try harness.mode(of: harness.file), 0o640)
        try harness.writer.rollback(receipt)
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")
        XCTAssertEqual(try harness.group(of: harness.file), narrower)

        let current = try XCTUnwrap(harness.writer.read())
        XCTAssertEqual(chown(harness.file.path, uid_t.max, inherited), 0)
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: current, readback: accept) },
                       .concurrentModification, "A group change is a change")
    }

    func testUnsafeFilesAreRejected() throws {
        let symlink = try Harness()
        try symlink.makeParent()
        let target = symlink.root.appendingPathComponent("target.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: symlink.file, withDestinationURL: target)
        XCTAssertEqual(failure { try symlink.writer.read() }, .unsafeFile)

        let hardLink = try Harness(existing: "{}")
        try FileManager.default.linkItem(at: hardLink.file, to: hardLink.root.appendingPathComponent("second.json"))
        XCTAssertEqual(failure { try hardLink.writer.read() }, .unsafeFile)

        for mode in [0o664, 0o646, 0o200] as [mode_t] {
            let harness = try Harness(existing: "{}", mode: mode)
            XCTAssertEqual(failure { try harness.writer.read() }, .unsafeFile, String(mode, radix: 8))
        }

        let fifo = try Harness()
        try fifo.makeParent()
        XCTAssertEqual(mkfifo(fifo.file.path, 0o600), 0)
        XCTAssertEqual(failure { try fifo.writer.read() }, .unsafeFile)

        let directory = try Harness()
        try directory.makeParent()
        try FileManager.default.createDirectory(at: directory.file, withIntermediateDirectories: false)
        XCTAssertEqual(failure { try directory.writer.read() }, .unsafeFile)
    }

    func testUnsafeDirectoriesAreRejectedBeforeAnythingIsCreated() throws {
        let harness = try Harness()
        let real = harness.root.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        let link = harness.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let throughLink = ClientConfigFileWriter(fileURL: link.appendingPathComponent("new/config.json"),
                                                 backupDirectory: harness.backups, name: "synthetic")
        XCTAssertEqual(failure { try throughLink.write(Data("{}".utf8), expecting: nil, readback: accept) },
                       .unsafeDirectory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])

        let shared = harness.root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(shared.path, 0o770), 0)
        let groupWritable = ClientConfigFileWriter(fileURL: shared.appendingPathComponent("config.json"),
                                                   backupDirectory: harness.backups, name: "synthetic")
        XCTAssertEqual(failure { try groupWritable.read() }, .unsafeDirectory)
        XCTAssertEqual(failure { try groupWritable.write(Data("{}".utf8), expecting: nil, readback: accept) },
                       .unsafeDirectory)

        let backups = try Harness(existing: "{}")
        try FileManager.default.createSymbolicLink(at: backups.backups, withDestinationURL: real)
        let planned = try XCTUnwrap(backups.writer.read())
        XCTAssertEqual(failure { try backups.writer.write(Data("[]".utf8), expecting: planned, readback: accept) },
                       .unsafeBackupDirectory)
        XCTAssertEqual(try backups.contents(), "{}")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])
    }

    func testOversizedFilesAreRejected() throws {
        let harness = try Harness(existing: String(repeating: "x", count: 17), maximumBytes: 16)
        XCTAssertEqual(failure { try harness.writer.read() }, .fileTooLarge)
        let small = try Harness(maximumBytes: 16)
        XCTAssertEqual(failure { try small.writer.write(Data(repeating: 0x20, count: 17), expecting: nil, readback: accept) },
                       .fileTooLarge)
        XCTAssertFalse(FileManager.default.fileExists(atPath: small.file.path))
    }

    func testRollbackRestoresOriginalBytesAndMode() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n", mode: 0o644)
        let planned = try XCTUnwrap(harness.writer.read())
        let receipt = try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned, readback: accept)
        try harness.writer.rollback(receipt)
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")
        XCTAssertEqual(try harness.mode(of: harness.file), 0o644)
        XCTAssertNoThrow(try harness.writer.rollback(receipt), "Rolling back twice changes nothing")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
    }

    func testRollbackRemovesAFileAskKeyCreated() throws {
        let harness = try Harness()
        let receipt = try harness.writer.write(Data("{}\n".utf8), expecting: nil, readback: accept)
        try harness.writer.rollback(receipt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.file.path))
        XCTAssertEqual(try harness.directoryListing(), [])
    }

    func testRollbackLeavesALaterEditAloneAndReportsRestoreFailed() throws {
        let edited = try Harness(existing: "{\"a\": 1}\n")
        let receipt = try edited.writer.write(Data("{\"a\": 2}\n".utf8), expecting: try edited.writer.read(),
                                              readback: accept)
        try edited.replace(with: "{\"a\": 2, \"user\": true}\n", mode: 0o600)
        XCTAssertEqual(failure { try edited.writer.rollback(receipt) }, .restoreFailed)
        XCTAssertEqual(try edited.contents(), "{\"a\": 2, \"user\": true}\n")

        let created = try Harness()
        let creation = try created.writer.write(Data("{}\n".utf8), expecting: nil, readback: accept)
        XCTAssertEqual(chmod(created.file.path, 0o644), 0)
        XCTAssertEqual(failure { try created.writer.rollback(creation) }, .restoreFailed)
        XCTAssertEqual(try created.contents(), "{}\n")
    }

    func testRejectedReadbackRestoresTheOriginal() throws {
        struct Rejected: Error {}
        let harness = try Harness(existing: "{\"a\": 1}\n")
        let planned = try harness.writer.read()
        XCTAssertEqual(failure {
            try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned) { _ in throw Rejected() }
        }, .readbackFailed)
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")

        let created = try Harness()
        var seen = Data()
        XCTAssertEqual(failure {
            try created.writer.write(Data("{}\n".utf8), expecting: nil) { seen = $0; throw Rejected() }
        }, .readbackFailed)
        XCTAssertEqual(seen, Data("{}\n".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: created.file.path))
    }

    func testEditorAndWriterKeepAUserFileByteForByteOutsideTheMember() throws {
        let original = "{\r\n  // user servers\r\n  \"mcpServers\": {\r\n    \"other\": {\"command\": \"o\"},\r\n  },\r\n}\r\n"
        let harness = try Harness(existing: original, mode: 0o640)
        let planned = try XCTUnwrap(harness.writer.read())
        let entry = JSONCValue.object([("command", .string("/synthetic/askkey")), ("args", .array([.string("mcp")]))])
        let edited = try JSONCDocument(planned.bytes, syntax: .jsonc).setting(entry, at: ["mcpServers", "askkey"])
        let receipt = try harness.writer.write(edited, expecting: planned) { bytes in
            guard try JSONCDocument(bytes, syntax: .jsonc).value(at: ["mcpServers", "askkey"]) == entry else {
                throw JSONCDocument.Failure.editFailed
            }
        }
        XCTAssertEqual(try harness.contents(), "{\r\n  // user servers\r\n  \"mcpServers\": {\r\n"
            + "    \"other\": {\"command\": \"o\"},\r\n    \"askkey\": {\r\n      \"command\": \"/synthetic/askkey\",\r\n"
            + "      \"args\": [\r\n        \"mcp\"\r\n      ]\r\n    },\r\n  },\r\n}\r\n")
        XCTAssertEqual(try harness.mode(of: harness.file), 0o640)
        try harness.writer.rollback(receipt)
        XCTAssertEqual(try harness.contents(), original)
    }

    // MARK: Helpers

    private final class SwapCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var calls = 0
        var count: Int { lock.lock(); defer { lock.unlock() }; return calls }
        func next() -> Int { lock.lock(); defer { lock.unlock() }; calls += 1; return calls }
    }

    private func failure<T>(_ body: () throws -> T) -> Failure? {
        do { _ = try body(); return nil } catch { return error as? Failure }
    }

    /// The underlying failure and, when the backup was kept, its location.
    private func unwrapped(_ failure: Failure?) -> (failure: Failure?, backup: URL?) {
        if case .failedKeepingBackup(let underlying, let backup)? = failure { return (underlying, backup) }
        return (failure, nil)
    }

    private final class Harness {
        let root: URL
        let file: URL
        let backups: URL
        let maximumBytes: Int
        let writer: ClientConfigFileWriter

        init(relativePath: String = "client/config.json", existing: String? = nil, mode: mode_t = 0o600,
             maximumBytes: Int = 1_048_576) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("askkey-writer-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            file = root.appendingPathComponent(relativePath)
            backups = root.appendingPathComponent("backups", isDirectory: true)
            self.maximumBytes = maximumBytes
            writer = ClientConfigFileWriter(fileURL: file, backupDirectory: backups, name: "synthetic",
                                            maximumBytes: maximumBytes)
            if let existing {
                try makeParent()
                try replace(with: existing, mode: mode)
            }
        }

        /// The same writer, with an observer that acts in the swap window.
        func observedWriter(_ observer: @escaping @Sendable (ClientConfigFileWriter.SwapStep) -> Void)
            -> ClientConfigFileWriter {
            ClientConfigFileWriter(fileURL: file, backupDirectory: backups, name: "synthetic",
                                   maximumBytes: maximumBytes, swapObserver: observer)
        }

        func makeParent() throws {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func replace(with text: String, mode: mode_t) throws {
            try Data(text.utf8).write(to: file, options: .atomic)
            XCTAssertEqual(chmod(file.path, mode), 0)
        }

        func contents() throws -> String { try String(contentsOf: file, encoding: .utf8) }

        private func info(_ url: URL) throws -> stat {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            return info
        }

        func mode(of url: URL) throws -> mode_t { try info(url).st_mode & 0o777 }
        func group(of url: URL) throws -> gid_t { try info(url).st_gid }
        func inode(of url: URL) throws -> ino_t { try info(url).st_ino }

        /// Entries in the configuration file's directory, temporaries included.
        func directoryListing() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
        }

        /// Backup files left in the backup directory.
        func backupFiles() throws -> [String] {
            guard FileManager.default.fileExists(atPath: backups.path) else { return [] }
            return try FileManager.default.contentsOfDirectory(atPath: backups.path).filter { $0.hasSuffix(".bak") }
        }
    }
}
