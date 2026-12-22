import CloudKit
import Foundation

/// Maps CloudKit's errors to `SyncTransportError`, one item's error as well as a whole operation's.
enum SyncErrorMapping {
    /// An error that says nobody is signed in also closes the gate, as it does for the inbox.
    static func transportError(for error: any Error, permit: SyncAccountPermit) -> SyncTransportError {
        if let error = error as? SyncTransportError { return error }
        if error is CancellationError { return .cancelled }
        if CloudKitErrorMapping.isAuthenticationFailure(error) {
            permit.send.access.reportAuthenticationFailure(in: permit.send.epoch)
            return .accountUnavailable
        }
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
