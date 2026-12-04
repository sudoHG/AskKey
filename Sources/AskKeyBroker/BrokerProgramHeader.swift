import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// Why the file a run resolved to cannot be started without a shell. The
/// App checks this before any approval; the helper turns it into a message.
public enum BrokerUnrunnableProgram: Codable, Equatable, Sendable {
    /// Neither a `#!` line nor a Mach-O header.
    case noInterpreterLine
    /// The `#!` line has no line break within the kernel's 512 bytes.
    case unterminatedInterpreterLine
    /// The `#!` line ends with a carriage return (CRLF line endings).
    case carriageReturnInInterpreterLine
    /// The `#!` interpreter is empty, relative, missing, not a regular file
    /// or not executable.
    case interpreterUnavailable(interpreter: String)
    /// The `#!` interpreter is a script or another file that isn't a Mach-O
    /// binary; macOS runs only binaries as interpreters.
    case interpreterNotBinary(interpreter: String)
    /// The kernel refused the file at launch (exec format error).
    case execFormatError
}

extension BrokerRunExecutableResolver {
    /// The kernel reads at most this much of a `#!` line.
    static let interpreterLineLimit = 512

    /// Mach-O and universal-binary magic numbers, read big-endian, in both
    /// byte orders.
    private static let machOMagics: Set<UInt32> = [
        0xfeedface, 0xcefaedfe, 0xfeedfacf, 0xcffaedfe,
        0xcafebabe, 0xbebafeca, 0xcafebabf, 0xbfbafeca,
    ]

    /// Nil when the kernel can start the file without a shell: a Mach-O
    /// binary, or a script whose `#!` line names an executable Mach-O
    /// interpreter by absolute path, parsed as the kernel parses it. A file
    /// the user may execute but not read can only be a binary, so it is left
    /// to the spawn.
    static func unrunnableReason(_ path: String) -> BrokerUnrunnableProgram? {
        guard let header = leadingBytes(of: path, limit: interpreterLineLimit) else { return nil }
        guard header.starts(with: [0x23, 0x21]) else { return isMachO(header) ? nil : .noInterpreterLine }
        guard let newline = header.firstIndex(of: 0x0a) else { return .unterminatedInterpreterLine }
        let line = header[2..<newline]
        if line.last == 0x0d { return .carriageReturnInInterpreterLine }
        let interpreter = String(decoding: line.drop(while: { $0 == 0x20 || $0 == 0x09 })
            .prefix(while: { $0 != 0x20 && $0 != 0x09 }), as: UTF8.self)
        guard interpreter.hasPrefix("/"), identity(of: interpreter) != nil, access(interpreter, X_OK) == 0 else {
            return .interpreterUnavailable(interpreter: interpreter)
        }
        guard let interpreterHeader = leadingBytes(of: interpreter, limit: 4) else { return nil }
        return isMachO(interpreterHeader) ? nil : .interpreterNotBinary(interpreter: interpreter)
    }

    private static func isMachO(_ header: [UInt8]) -> Bool {
        header.count >= 4 && machOMagics.contains(header.prefix(4).reduce(0) { $0 << 8 | UInt32($1) })
    }

    /// Up to `limit` leading bytes; nil if the file can't be opened for reading.
    private static func leadingBytes(of path: String, limit: Int) -> [UInt8]? {
        let descriptor = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var bytes = [UInt8](repeating: 0, count: limit)
        var count = 0
        while count < limit {
            let result = bytes.withUnsafeMutableBytes { read(descriptor, $0.baseAddress! + count, limit - count) }
            if result > 0 {
                count += result
            } else if result < 0, errno == EINTR {
                continue
            } else {
                break
            }
        }
        return Array(bytes.prefix(count))
    }
}
