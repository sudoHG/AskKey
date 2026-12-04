import Foundation
import CoreFoundation
import AskKeyBroker

enum HelperError: Error, LocalizedError {
    case usage
    case approvalRequired
    case invalidProgram

    static let invalidProgramMessage = "Start the command with the program to run: a name found in PATH, or a path. It cannot be empty, start with \"-\" or contain \"=\"."

    var errorDescription: String? {
        switch self {
        case .invalidProgram:
            return Self.invalidProgramMessage
        case .usage:
            return "Usage: askkey health | version | status | mcp | open | run --credential <name> [--credential <name> ...] [--wait-for-approval] [--operation-id <id>] [--caller-name <name>] [--caller-purpose <purpose>] -- <command> [args...]\nrun uses the terminal's current directory, which is shown in approval."
        case .approvalRequired:
            return "Ask Key approval is required. Retry with the same --operation-id after approval."
        }
    }
}
