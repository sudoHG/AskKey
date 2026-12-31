import AskKeyBroker
import Darwin
import Foundation

@MainActor
struct InstallOffer {
    enum Alert {
        case install, update, updateRunning, differentApp, stillRunning, openFromApplications, failed
    }

    enum SignaturePolicy { case sameApp, exactCopy }
    enum QuitResult { case notRunning, quit, stillRunning }

    let applications: URL
    let runningBundle: URL
    let runningVersion: String
    var validSignature: (URL, SignaturePolicy) -> Bool
    var isRunning: () -> Bool
    var quit: @MainActor (Duration) async -> QuitResult
    var open: @MainActor (URL) async throws -> Void
    var copy: (URL, URL) throws -> Void = FileManager.default.copyItem(at:to:)
    var swap: (URL, URL, Bool) throws -> Void = { from, to, replacing in
        let flags = UInt32(replacing ? RENAME_SWAP : RENAME_EXCL)
        guard renamex_np(from.path, to.path, flags) == 0 else { throw Failure.install }
    }

    private enum Failure: Error { case install, stillRunning, differentApp }

    private struct Installed: Equatable {
        let entry: Entry
        let version: [UInt]
    }

    private var destination: URL {
        applications.appendingPathComponent("Ask Key.app", isDirectory: true)
    }

    private func installedApp() throws -> Installed? {
        guard let entry = try Entry(at: destination) else { return nil }
        guard entry.isDirectory, let version = verifiedVersion(at: destination, policy: .sameApp) else {
            throw Failure.differentApp
        }
        return Installed(entry: entry, version: version)
    }

    func run(openedByInstaller: Bool = false, present: (Alert) -> Bool) async {
        do {
            guard let version = Self.version(runningVersion) else { throw Failure.install }
            let existing = try installedApp()
            var prompt = Alert.install
            if let existing {
                if existing.version.lexicographicallyPrecedes(version) {
                    prompt = isRunning() ? .updateRunning : .update
                } else if !openedByInstaller {
                    do { try await open(destination) }
                    catch { _ = present(.openFromApplications) }
                    return
                } else if existing.version != version {
                    _ = present(.openFromApplications)
                    return
                }
                // A marked, translocated launch can reinstall its own version with consent.
            }
            guard present(prompt) else { return }
            try await install(version, replacing: existing, mayQuit: prompt == .updateRunning)
        } catch Failure.differentApp {
            _ = present(.differentApp)
        } catch Failure.stillRunning {
            _ = present(.stillRunning)
        } catch {
            _ = present(.failed)
        }
    }

    private func install(_ version: [UInt], replacing existing: Installed?, mayQuit: Bool) async throws {
        let folder = applications.appendingPathComponent(".askkey-install-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else { throw Failure.install }
        var cleanUp = true
        defer { if cleanUp { try? FileManager.default.removeItem(at: folder) } }

        let staged = folder.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
        try copy(runningBundle, staged)
        guard let replacement = try Entry(at: staged), replacement.isDirectory,
              verifiedCopy(staged, version: version) else { throw Failure.install }
        try removeQuarantine(at: staged)
        var didQuit = false
        if mayQuit {
            guard try installedApp() == existing else { throw Failure.install }
            switch await quit(.seconds(10)) {
            case .notRunning: break
            case .quit: didQuit = true
            case .stillRunning: throw Failure.stillRunning
            }
        }

        do {
            // A copy that started after the alert has no consent to quit.
            guard try Entry(at: staged) == replacement, verifiedCopy(staged, version: version),
                  try installedApp() == existing else { throw Failure.install }
            guard !isRunning() else { throw Failure.stillRunning }
            try swap(staged, destination, existing != nil)
            do {
                guard try Entry(at: staged) == existing?.entry else { throw Failure.install }
                try await open(destination)
            } catch {
                // Keep both apps if the exchange cannot safely be undone.
                cleanUp = existing == nil
                guard try Entry(at: destination) == replacement else { throw Failure.install }
                try swap(destination, staged, existing != nil)
                cleanUp = try Entry(at: staged) == replacement
                throw error
            }
        } catch {
            if didQuit, let existing, (try? installedApp()) == existing {
                try? await open(destination)
            }
            throw error
        }
    }

    private func verifiedCopy(_ url: URL, version: [UInt]) -> Bool {
        verifiedVersion(at: url, policy: .exactCopy) == version
            && FileManager.default.contentsEqual(atPath: runningBundle.path, andPath: url.path)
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
