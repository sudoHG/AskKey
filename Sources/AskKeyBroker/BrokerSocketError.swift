import Foundation

public enum BrokerSocketError: Error, LocalizedError, Equatable {
    case pathTooLong
    case notRunning
    /// `connect` failed with `EPERM` or `EACCES` (the errno): the system,
    /// often a client's sandbox, kept this process from the Broker socket.
    case connectionBlocked(Int32)
    case noResponse
    case frameTooLarge
    case responseTooLarge
    case malformedResponse
    case brokerFailure(BrokerErrorCode)
    case systemError(String, Int32)

    public var errorDescription: String? {
        switch self {
        case .pathTooLong: return "The Broker socket path is too long."
        case .notRunning: return "The Ask Key Broker is not running."
        case .connectionBlocked: return Self.connectionBlockedMessage
        case .noResponse: return "The Ask Key Broker closed the connection without responding."
        case .frameTooLarge: return "The Broker request exceeds its fixed size limit."
        case .responseTooLarge: return "The Broker response exceeds its fixed size limit."
        case .malformedResponse: return "The Ask Key Broker returned a malformed response."
        case .brokerFailure(let code): return "The Ask Key Broker rejected the request (\(code.rawValue))."
        case let .systemError(call, code): return "Socket \(call) failed (errno \(code))."
        }
    }

    /// The English text, also the helper's localization key (ADR 0016).
    public static let connectionBlockedMessage = "The system blocked the connection to Ask Key, often because of a client sandbox; use Ask Key's MCP tools or run outside the sandbox."

    /// Classifies a failed `connect`. Only a permission refusal is reported
    /// as blocked; every other failure keeps meaning the Broker is not running.
    static func connectFailure(errno code: Int32) -> BrokerSocketError {
        code == EPERM || code == EACCES ? .connectionBlocked(code) : .notRunning
    }
}
