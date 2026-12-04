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
        public let statusChangeSeconds: Int64
        public let statusChangeNanoseconds: Int64

        public init(device: Int64, inode: UInt64, size: Int64,
                    modificationSeconds: Int64, modificationNanoseconds: Int64,
                    statusChangeSeconds: Int64, statusChangeNanoseconds: Int64) {
            self.device = device
            self.inode = inode
            self.size = size
            self.modificationSeconds = modificationSeconds
            self.modificationNanoseconds = modificationNanoseconds
            self.statusChangeSeconds = statusChangeSeconds
            self.statusChangeNanoseconds = statusChangeNanoseconds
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
    /// first executable regular file wins, as in a shell; directories and
    /// files the user cannot execute are skipped. That file must start with
    /// `#!` or be a Mach-O executable, since it is spawned without a shell.
    public static func resolve(
        _ name: String,
        searchPath: String?,
        workingDirectory: String?
    ) throws -> BrokerRunExecutable {
        guard isValidProgramName(name), !name.contains("\0") else {
            throw BrokerTextRuntimeError.invalidProgram
        }
        let directory = workingDirectory.flatMap { $0.hasPrefix("/") ? $0 : nil }
        var candidates: [String] = []
        if name.contains("/") {
            if let candidate = name.hasPrefix("/") ? name : directory.map({ $0 + "/" + name }) {
                candidates = [candidate]
            }
        } else {
            for entry in (searchPath ?? defaultSearchPath).split(separator: ":", omittingEmptySubsequences: false) {
                if entry.isEmpty {
                    directory.map { candidates.append($0 + "/" + name) }
                } else if entry.hasPrefix("/") {
                    candidates.append(entry + "/" + name)
                } else {
                    directory.map { candidates.append($0 + "/" + entry + "/" + name) }
                }
            }
        }
        for candidate in candidates {
            guard let executable = executable(at: candidate) else { continue }
            guard startsLikeAProgram(executable.path) else { throw BrokerTextRuntimeError.programNotRunnable }
            return executable
        }
        throw BrokerTextRuntimeError.programNotFound
    }

    /// The identity of the file `path` names now, following links; nil
    /// unless it is a regular file. The status-change time catches content
    /// rewritten in place with its modification time restored.
    public static func identity(of path: String) -> BrokerRunExecutable.Identity? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return .init(device: Int64(info.st_dev), inode: UInt64(info.st_ino), size: Int64(info.st_size),
                     modificationSeconds: Int64(info.st_mtimespec.tv_sec),
                     modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                     statusChangeSeconds: Int64(info.st_ctimespec.tv_sec),
                     statusChangeNanoseconds: Int64(info.st_ctimespec.tv_nsec))
    }

    /// Mach-O and universal-binary magic numbers, read big-endian, in both
    /// byte orders.
    private static let machOMagics: Set<UInt32> = [
        0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe,
        0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca,
    ]

    /// Whether the kernel can start the file without a shell: a `#!` line or
    /// a Mach-O header. A file the user may execute but not read can only
    /// be a binary, so it is left to the spawn.
    static func startsLikeAProgram(_ path: String) -> Bool {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return true }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 4)
        let count = read(descriptor, &header, header.count)
        if count >= 2, header[0] == 0x23, header[1] == 0x21 { return true }
        guard count == 4 else { return false }
        return machOMagics.contains(header.reduce(0) { $0 << 8 | UInt32($1) })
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
