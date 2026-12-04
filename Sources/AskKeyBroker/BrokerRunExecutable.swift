import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The file a run's `command[0]` names, found inside the App before any
/// approval exists. Its absolute path is what the approval shows and binds,
/// and the Broker spawns exactly that path.
public struct BrokerRunExecutable: Codable, Equatable, Sendable {
    /// The canonical directory followed by the name as found. A final
    /// symbolic link keeps its own name, so programs that look next to the
    /// path they were started from (such as a virtualenv's `python`) behave
    /// as they do in a shell.
    public let path: String
    /// What `path` referred to when it was resolved, following links.
    public let identity: Identity

    public struct Identity: Codable, Equatable, Sendable {
        public let device: Int64
        public let inode: UInt64
        public let size: Int64
        public let modificationSeconds: Int64
        public let modificationNanoseconds: Int64

        public init(device: Int64, inode: UInt64, size: Int64,
                    modificationSeconds: Int64, modificationNanoseconds: Int64) {
            self.device = device
            self.inode = inode
            self.size = size
            self.modificationSeconds = modificationSeconds
            self.modificationNanoseconds = modificationNanoseconds
        }
    }

    public init(path: String, identity: Identity) {
        self.path = path
        self.identity = identity
    }

    public var name: String { (path as NSString).lastPathComponent }
}

/// Finds `command[0]` the way a shell does, using the request's own `PATH`
/// and working directory. The helper never resolves; only the App does.
public enum BrokerRunExecutableResolver {
    /// execvp(3) searches this when the environment has no `PATH`.
    static let defaultSearchPath = "/usr/bin:/bin"

    /// A first word that is empty, starts with `-` or contains `=` is never a
    /// program: `env` would have read it as its own option or an assignment.
    public static func isValidProgramName(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix("-") && !name.contains("=")
    }

    public static func resolve(_ request: BrokerTextRunRequest) throws -> BrokerRunExecutable {
        guard let name = request.command.first else { throw BrokerTextRuntimeError.missingCommand }
        let environment = BrokerTextRunRequest.filteredInheritedEnvironment(request.inheritedEnvironment)
        return try resolve(name, searchPath: environment["PATH"], workingDirectory: request.workingDirectory)
    }

    /// A name containing `/` is a path, relative ones against the working
    /// directory. Any other name is looked up in each `PATH` entry in order;
    /// an empty or relative entry is relative to the working directory. The
    /// first executable regular file wins; directories and files the user
    /// cannot execute are skipped.
    public static func resolve(
        _ name: String,
        searchPath: String?,
        workingDirectory: String?
    ) throws -> BrokerRunExecutable {
        guard isValidProgramName(name), !name.contains("\0") else {
            throw BrokerTextRuntimeError.invalidProgram
        }
        let directory = workingDirectory.flatMap { $0.hasPrefix("/") ? $0 : nil }
        if name.contains("/") {
            let candidate = name.hasPrefix("/") ? name : directory.map { $0 + "/" + name }
            guard let candidate, let executable = executable(at: candidate) else {
                throw BrokerTextRuntimeError.programNotFound
            }
            return executable
        }
        for entry in (searchPath ?? defaultSearchPath).split(separator: ":", omittingEmptySubsequences: false) {
            let base: String?
            if entry.isEmpty {
                base = directory
            } else if entry.hasPrefix("/") {
                base = String(entry)
            } else {
                base = directory.map { $0 + "/" + entry }
            }
            if let base, let executable = executable(at: base + "/" + name) { return executable }
        }
        throw BrokerTextRuntimeError.programNotFound
    }

    /// The identity of the file `path` names now, following links; nil
    /// unless it is a regular file.
    public static func identity(of path: String) -> BrokerRunExecutable.Identity? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return .init(device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
                     modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                     modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec))
    }

    /// The one line a shell would print to the caller's standard error.
    /// Otherwise the Broker never writes to the caller's streams.
    static func reportNotFound(_ name: String, to descriptor: Int32) {
        let printable = String(String.UnicodeScalarView(name.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? "?" : $0
        }))
        let message = Array("askkey: \(printable): executable file not found\n".utf8)
        _ = message.withUnsafeBufferPointer { write(descriptor, $0.baseAddress, $0.count) }
    }

    private static func executable(at candidate: String) -> BrokerRunExecutable? {
        guard let slash = candidate.lastIndex(of: "/") else { return nil }
        let leaf = String(candidate[candidate.index(after: slash)...])
        guard !leaf.isEmpty, leaf != ".", leaf != ".." else { return nil }
        let parent = slash == candidate.startIndex ? "/" : String(candidate[..<slash])
        guard let resolved = realpath(parent, nil) else { return nil }
        let canonicalParent = String(cString: resolved)
        free(resolved)
        let path = canonicalParent == "/" ? "/" + leaf : canonicalParent + "/" + leaf
        guard let identity = identity(of: path), access(path, X_OK) == 0 else { return nil }
        return BrokerRunExecutable(path: path, identity: identity)
    }
}
