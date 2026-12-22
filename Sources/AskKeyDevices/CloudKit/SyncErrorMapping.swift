import CloudKit
import Foundation

/// Maps CloudKit's errors to `SyncTransportError`, one item's error as well as a whole operation's.
enum SyncErrorMapping {
    static func transportError(for error: any Error) -> SyncTransportError {
        if let error = error as? SyncTransportError { return error }
        if error is CancellationError { return .cancelled }
        if CloudKitErrorMapping.isAuthenticationFailure(error) { return .accountUnavailable }
        guard let error = CloudKitErrorMapping.cloudKitError(error) else {
            return (error as NSError).domain == NSURLErrorDomain ? .networkUnavailable : .other
        }
        switch error.code {
        case .networkUnavailable, .networkFailure, .serverResponseLost:
            return .networkUnavailable
        case .requestRateLimited, .zoneBusy:
            return .rateLimited(retryAfter: error.retryAfterSeconds)
        case .serviceUnavailable where error.retryAfterSeconds != nil:
            return .rateLimited(retryAfter: error.retryAfterSeconds)
        case .quotaExceeded:
            return .quotaExceeded
        case .zoneNotFound, .userDeletedZone:
            return .zoneMissing
        case .unknownItem:
            return .recordMissing
        case .limitExceeded:
            return .tooLarge
        default:
            return .other
        }
    }

    static func isTokenExpired(_ error: any Error) -> Bool {
        CloudKitErrorMapping.cloudKitError(error)?.code == .changeTokenExpired
    }
}

/// The right of a plain operation, or of an engine's call, to have an effect.
protocol SyncTransportAuthority: Sendable {
    func checked<T>(_ body: () throws -> T) throws -> T
}

extension SyncTransportAttempt: SyncTransportAuthority {}
extension SyncEngineDelivery: SyncTransportAuthority {}

extension SyncTransportAuthority {
    /// For every error CloudKit reports, as soon as it arrives. One that says nobody is signed in
    /// closes the gate, whatever the call ends with (ADR 0015 → Device-state gate).
    func observe(_ error: (any Error)?, _ permit: SyncAccountPermit) {
        guard let error, CloudKitErrorMapping.isAuthenticationFailure(error) else { return }
        func close() { permit.send.access.reportAuthenticationFailure(in: permit.send.epoch) }
        // The call ends for this reason, not with the permit that the closed gate makes stale.
        try? checked {
            close()
            throw SyncTransportError.accountUnavailable
        }
        // The call may have ended before. An epoch that is over stays as it is.
        close()
    }
}

extension Result {
    var failure: Failure? {
        if case .failure(let error) = self { error } else { nil }
    }
}
