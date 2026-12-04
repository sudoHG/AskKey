import Foundation
import AskKeyBroker

/// What the helper says when the App could not start a run's program. The
/// App only returns the typed result; it never writes to the caller's streams.
enum RunProgramProblem {
    /// The one line the CLI prints, as a shell would (exit 127).
    static func notFoundLine(_ name: String) -> String {
        "askkey: \(printable(name)): executable file not found"
    }

    /// The one line the CLI prints for a file that cannot start (exit 126).
    static func notRunnableLine(_ name: String, _ reason: BrokerUnrunnableProgram) -> String {
        "askkey: \(printable(name)): \(cause(reason))"
    }

    static let notFoundNextStep = """
        No executable file matches the command's first item in PATH or cwd. Nothing ran and no approval was requested. \
        Check the name, or pass an absolute path, then retry with a new operation_id.
        """

    static func nextStep(_ reason: BrokerUnrunnableProgram) -> String {
        "Ask Key cannot start the program: \(cause(reason)). Nothing ran. Fix the file, or run it through its interpreter, "
            + "such as [\"/bin/sh\", \"script.sh\"], then retry with a new operation_id."
    }

    static func cause(_ reason: BrokerUnrunnableProgram) -> String {
        switch reason {
        case .noInterpreterLine:
            return "it has no #! line and is not a binary; add a #! line or run it through its interpreter"
        case .unterminatedInterpreterLine:
            return "its #! line has no line break within the first 512 bytes"
        case .carriageReturnInInterpreterLine:
            return "its #! line ends with a carriage return (CRLF line endings); save it with LF line endings"
        case .interpreterUnavailable(let interpreter) where interpreter.isEmpty:
            return "its #! line names no interpreter"
        case .interpreterUnavailable(let interpreter):
            return "its #! interpreter \(printable(interpreter)) is missing or not an executable file given by absolute path"
        case .interpreterNotBinary(let interpreter):
            return "its #! interpreter \(printable(interpreter)) is not a binary; macOS runs only binaries as #! interpreters"
        case .execFormatError:
            return "macOS refused to start it (exec format error)"
        }
    }

    /// The requester's own word or file text, with control characters
    /// replaced so they can't rewrite the terminal line.
    private static func printable(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? "?" : $0
        }))
    }
}
