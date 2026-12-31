import AskKeyBroker
import Darwin
import Foundation

@MainActor
struct InstallOffer {
    enum Alert {
        case install, update, differentApp, stillRunning, failed
    }

    enum SignaturePolicy { case sameApp, exactCopy }

    let applications: URL
    let runningBundle: URL
    let runningVersion: String
    var validSignature: (URL, SignaturePolicy) -> Bool
    var quit: @MainActor (URL, Duration) async -> Bool
    var open: @MainActor (URL) async throws -> Void
    var copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:)
    var swap: (URL, URL, Bool) throws -> Void = { from, to, replacing in
        let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(from.path, to.path, flags) == 0 else { throw Failure.install }
    }

    private enum Failure: Error { case install, stillRunning }

    private var destination: URL {
        applications.appendingPathComponent("Ask Key.app", isDirectory: true)
    }

    func run(present: (Alert) -> Bool) async {
        do {
            guard let version = Self.version(runningVersion) else { throw Failure.install }
            let existing = try Entry(at: destination)
            if let existing {
                guard existing.isDirectory, let installed = verifiedVersion(at: destination, policy: .sameApp) else {
                    _ = present(.differentApp)
                    return
                }
                if !installed.lexicographicallyPrecedes(version) {
                    try await open(destination)
                    return
                }
            }
            guard present(existing == nil ? .install : .update) else { return }
            try await install(version, replacing: existing)
        } catch Failure.stillRunning {
            _ = present(.stillRunning)
        } catch {
            _ = present(.failed)
        }
    }

    private func install(_ version: [UInt], replacing existing: Entry?) async throws {
        let folder = applications.appendingPathComponent(".askkey-install-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw Failure.install }
        var cleanUp = true
        defer { if cleanUp { try? FileManager.default.removeItem(at: folder) } }

        let staged = folder.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
        try copy(runningBundle, staged)
        guard let replacement = try Entry(at: staged), replacement.isDirectory,
              verifiedVersion(at: staged, policy: .exactCopy) == version else { throw Failure.install }
        try removeQuarantine(at: staged)
        if existing != nil {
            guard try Entry(at: destination) == existing else { throw Failure.install }
            guard await quit(destination, .seconds(10)) else { throw Failure.stillRunning }
        }

        // The prompt and graceful quit both give another writer time to intervene.
        guard try Entry(at: staged) == replacement,
              verifiedVersion(at: staged, policy: .exactCopy) == version,
              try Entry(at: destination) == existing else { throw Failure.install }
        if existing != nil {
            guard let installed = verifiedVersion(at: destination, policy: .sameApp),
                  installed.lexicographicallyPrecedes(version) else { throw Failure.install }
        }
        try swap(staged, destination, existing != nil)
        do {
            guard try Entry(at: staged) == existing else { throw Failure.install }
            try await open(destination)
        } catch {
            // Never discard a displaced app if a concurrent change prevents rollback.
            cleanUp = existing == nil
            guard try Entry(at: destination) == replacement else { throw Failure.install }
            try swap(destination, staged, existing != nil)
            cleanUp = try Entry(at: staged) == replacement
            throw error
        }
    }

    private func verifiedVersion(at url: URL, policy: SignaturePolicy) -> [UInt]? {
        // Bundle caches Info.plist by URL across replacements. Read it afresh.
        guard validSignature(url, policy),
              let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundlePackageType"] as? String == "APPL",
              info["CFBundleIdentifier"] as? String == OfficialInstallTopology.productionBundleIdentifier,
              let short = info["CFBundleShortVersionString"] as? String,
              let version = Self.version(short) else { return nil }
        if policy == .exactCopy {
            guard let build = info["CFBundleVersion"] as? String, Self.version(build) == version else { return nil }
        }
        return version
    }

    // Release packaging requires X.Y.Z (scripts/product-version.sh).
    private static func version(_ value: String) -> [UInt]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, value.allSatisfy({ $0 == "." || ($0.isASCII && $0.isNumber) }) else { return nil }
        let numbers = parts.compactMap { UInt($0) }
        return numbers.count == 3 ? numbers : nil
    }

    private func removeQuarantine(at root: URL) throws {
        func clear(_ url: URL) throws {
            guard removexattr(url.path, "com.apple.quarantine", XATTR_NOFOLLOW) == 0 || errno == ENOATTR else {
                throw Failure.install
            }
        }
        try clear(root)
        var failed = false
        guard let entries = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil, errorHandler: { _, _ in
                failed = true
                return false
            }
        ) else { throw Failure.install }
        for case let url as URL in entries { try clear(url) }
        if failed { throw Failure.install }
    }

    private struct Entry: Equatable {
        let device: dev_t
        let inode: ino_t
        let isDirectory: Bool

        init?(at url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else {
                if errno == ENOENT { return nil }
                throw Failure.install
            }
            device = info.st_dev
            inode = info.st_ino
            isDirectory = info.st_mode & S_IFMT == S_IFDIR
        }
    }
}
