import Darwin
import Foundation
import XCTest
@testable import AskKeyIntegrations

final class ClientConfigFileWriterTests: XCTestCase {
    private typealias Failure = ClientConfigFileWriter.Failure

    func testCreatesMissingFilePrivatelyInNewPrivateDirectories() throws {
        let harness = try Harness(relativePath: ".config/opencode/opencode.json")
        XCTAssertNil(try harness.writer.read())
        let receipt = try harness.writer.write(Data("{}\n".utf8), expecting: nil)
        XCTAssertNil(receipt.before)
        XCTAssertNil(receipt.backup)
        XCTAssertEqual(receipt.after, .init(bytes: Data("{}\n".utf8), mode: 0o600))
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
            let receipt = try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned)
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

    func testChangeAfterPlanningIsRejectedWithoutWriting() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n")
        let planned = try XCTUnwrap(harness.writer.read())
        try harness.replace(with: "{\"user\": true}\n", mode: 0o600)
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: planned) }, .concurrentModification)
        XCTAssertEqual(try harness.contents(), "{\"user\": true}\n")

        try harness.replace(with: "{\"a\": 1}\n", mode: 0o644)
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: planned) }, .concurrentModification,
                       "A mode change is a change")
        XCTAssertEqual(failure { try harness.writer.write(Data("{}".utf8), expecting: nil) }, .concurrentModification)
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])

        let missing = try Harness()
        XCTAssertEqual(failure { try missing.writer.write(Data("{}".utf8), expecting: planned) }, .concurrentModification)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.file.path))
    }

    func testWriterThatRacesTheSwapGetsItsFileBack() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        var writer = harness.writer
        let file = harness.file
        let swaps = SwapCounter()
        writer.swapObserver = { step in
            guard step == .willSwap, swaps.next() == 1 else { return }
            try? Data("other writer\n".utf8).write(to: file, options: .atomic)
        }
        XCTAssertEqual(failure { try writer.write(Data("ask key\n".utf8), expecting: planned) }, .concurrentModification)
        XCTAssertEqual(swaps.count, 2, "Ask Key's file was swapped in and back out")
        XCTAssertEqual(try harness.contents(), "other writer\n")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
    }

    func testSaveBetweenRecoveryCheckAndSwapIsKept() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        var writer = harness.writer
        let file = harness.file
        let swaps = SwapCounter()
        writer.swapObserver = { step in
            guard step == .willSwap else { return }
            // The first save races the swap; the second lands after the
            // recovery check has seen Ask Key's bytes, before the swap back.
            let text = swaps.next() == 1 ? "second writer\n" : "newest save\n"
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
        guard case .interveningWriter(let preserved)? = failure({
            try writer.write(Data("ask key\n".utf8), expecting: planned)
        }) else { return XCTFail("Expected the newest save to be kept") }
        XCTAssertEqual(swaps.count, 2)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "newest save\n")
        XCTAssertEqual(try harness.contents(), "second writer\n")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent, preserved.lastPathComponent].sorted())
    }

    func testTwoInterveningWritersKeepBothFilesAndReportWhere() throws {
        let harness = try Harness(existing: "original\n")
        let planned = try XCTUnwrap(harness.writer.read())
        var writer = harness.writer
        let file = harness.file
        writer.swapObserver = { step in
            let text = step == .willSwap ? "second writer\n" : "third writer\n"
            try? Data(text.utf8).write(to: file, options: .atomic)
        }
        guard case .interveningWriter(let preserved)? = failure({
            try writer.write(Data("ask key\n".utf8), expecting: planned)
        }) else { return XCTFail("Expected both files to be kept") }
        XCTAssertEqual(preserved.deletingLastPathComponent().standardizedFileURL,
                       harness.file.deletingLastPathComponent().standardizedFileURL)
        XCTAssertEqual(try String(contentsOf: preserved, encoding: .utf8), "second writer\n")
        XCTAssertEqual(try harness.contents(), "third writer\n")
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
        XCTAssertEqual(failure { try throughLink.write(Data("{}".utf8), expecting: nil) }, .unsafeDirectory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])

        let shared = harness.root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: false)
        XCTAssertEqual(chmod(shared.path, 0o770), 0)
        let groupWritable = ClientConfigFileWriter(fileURL: shared.appendingPathComponent("config.json"),
                                                   backupDirectory: harness.backups, name: "synthetic")
        XCTAssertEqual(failure { try groupWritable.read() }, .unsafeDirectory)
        XCTAssertEqual(failure { try groupWritable.write(Data("{}".utf8), expecting: nil) }, .unsafeDirectory)

        let backups = try Harness(existing: "{}")
        try FileManager.default.createSymbolicLink(at: backups.backups, withDestinationURL: real)
        let planned = try XCTUnwrap(backups.writer.read())
        XCTAssertEqual(failure { try backups.writer.write(Data("[]".utf8), expecting: planned) }, .unsafeBackupDirectory)
        XCTAssertEqual(try backups.contents(), "{}")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])
    }

    func testOversizedFilesAreRejected() throws {
        let harness = try Harness(existing: String(repeating: "x", count: 17), maximumBytes: 16)
        XCTAssertEqual(failure { try harness.writer.read() }, .fileTooLarge)
        let small = try Harness(maximumBytes: 16)
        XCTAssertEqual(failure { try small.writer.write(Data(repeating: 0x20, count: 17), expecting: nil) }, .fileTooLarge)
        XCTAssertFalse(FileManager.default.fileExists(atPath: small.file.path))
    }

    func testRollbackRestoresOriginalBytesAndMode() throws {
        let harness = try Harness(existing: "{\"a\": 1}\n", mode: 0o644)
        let planned = try XCTUnwrap(harness.writer.read())
        let receipt = try harness.writer.write(Data("{\"a\": 2}\n".utf8), expecting: planned)
        try harness.writer.rollback(receipt)
        XCTAssertEqual(try harness.contents(), "{\"a\": 1}\n")
        XCTAssertEqual(try harness.mode(of: harness.file), 0o644)
        XCTAssertNoThrow(try harness.writer.rollback(receipt), "Rolling back twice changes nothing")
        XCTAssertEqual(try harness.directoryListing(), [harness.file.lastPathComponent])
    }

    func testRollbackRemovesAFileAskKeyCreated() throws {
        let harness = try Harness()
        let receipt = try harness.writer.write(Data("{}\n".utf8), expecting: nil)
        try harness.writer.rollback(receipt)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.file.path))
        XCTAssertEqual(try harness.directoryListing(), [])
    }

    func testRollbackLeavesALaterEditAloneAndReportsRestoreFailed() throws {
        let edited = try Harness(existing: "{\"a\": 1}\n")
        let receipt = try edited.writer.write(Data("{\"a\": 2}\n".utf8), expecting: try edited.writer.read())
        try edited.replace(with: "{\"a\": 2, \"user\": true}\n", mode: 0o600)
        XCTAssertEqual(failure { try edited.writer.rollback(receipt) }, .restoreFailed)
        XCTAssertEqual(try edited.contents(), "{\"a\": 2, \"user\": true}\n")

        let created = try Harness()
        let creation = try created.writer.write(Data("{}\n".utf8), expecting: nil)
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

    private final class Harness {
        let root: URL
        let file: URL
        let backups: URL
        let writer: ClientConfigFileWriter

        init(relativePath: String = "client/config.json", existing: String? = nil, mode: mode_t = 0o600,
             maximumBytes: Int = 1_048_576) throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("askkey-writer-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            file = root.appendingPathComponent(relativePath)
            backups = root.appendingPathComponent("backups", isDirectory: true)
            writer = ClientConfigFileWriter(fileURL: file, backupDirectory: backups, name: "synthetic",
                                            maximumBytes: maximumBytes)
            if let existing {
                try makeParent()
                try replace(with: existing, mode: mode)
            }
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

        func mode(of url: URL) throws -> mode_t {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            return info.st_mode & 0o777
        }

        /// Entries in the configuration file's directory, temporaries included.
        func directoryListing() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).sorted()
        }
    }
}
