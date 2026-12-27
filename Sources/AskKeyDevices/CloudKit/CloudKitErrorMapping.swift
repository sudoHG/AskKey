import CloudKit
import Foundation

/// Maps CloudKit's errors to `DeviceTransportError`. Nothing here retries:
/// a failed send is retried only by the caller.
enum CloudKitErrorMapping {
    /// The CloudKit error itself, or the single item's error inside a
    /// partial failure; nil for anything that is not a CloudKit error.
    static func cloudKitError(_ error: Error) -> CKError? {
        guard let error = error as? CKError else { return nil }
        if error.code == .partialFailure, let items = error.partialErrorsByItemID, items.count == 1,
           let item = items.values.first as? CKError {
            return item
        }
        return error
    }

    /// The zone does not exist, or the person deleted it.
    static func isZoneMissing(_ error: Error) -> Bool {
        let code = cloudKitError(error)?.code
        return code == .zoneNotFound || code == .userDeletedZone
    }

    /// The item does not exist.
    static func isUnknownItem(_ error: Error) -> Bool {
        cloudKitError(error)?.code == .unknownItem
    }

    /// `NSURLErrorNetworkConnectionLost` (-1005), as the error itself or one
    /// of the errors underneath it, the way a `networkFailure` carries it.
    static func isConnectionLost(_ error: Error) -> Bool {
        var current: NSError? = (cloudKitError(error) ?? error) as NSError
        for _ in 0..<4 {
            guard let error = current else { return false }
            if error.domain == NSURLErrorDomain, error.code == NSURLErrorNetworkConnectionLost { return true }
            current = (error.userInfo[NSUnderlyingErrorKey] as? Error).map { $0 as NSError }
        }
        return false
    }

    static func isAuthenticationFailure(_ error: Error) -> Bool {
        if let error = error as? DeviceTransportError { return error == .notAuthenticated }
        guard let error = error as? CKError else { return false }
        if error.code == .partialFailure {
            return error.partialErrorsByItemID?.values.contains(where: isAuthenticationFailure) == true
        }
        return error.code == .notAuthenticated || error.code == .accountTemporarilyUnavailable
    }

    static func transportError(for error: Error, permit: DeviceSendPermit) -> Error {
        if isAuthenticationFailure(error) {
            permit.access.reportAuthenticationFailure(in: permit.epoch)
            return DeviceTransportError.notAuthenticated
        }
        if error is DeviceMessageRefusal || error is CancellationError { return error }
        if error is DeviceTransportError { return error }
        guard let ckError = cloudKitError(error) else {
            guard (error as NSError).domain == NSURLErrorDomain else { return DeviceTransportError.serviceUnavailable }
            return isConnectionLost(error) ? DeviceTransportError.connectionLost : DeviceTransportError.networkUnavailable
        }
        switch ckError.code {
        case .serverResponseLost:
            return DeviceTransportError.connectionLost
        case .networkFailure where isConnectionLost(ckError):
            return DeviceTransportError.connectionLost
        case .networkUnavailable, .networkFailure:
            return DeviceTransportError.networkUnavailable
        case .requestRateLimited, .zoneBusy:
            return DeviceTransportError.rateLimited(retryAfter: ckError.retryAfterSeconds)
        case .serviceUnavailable where ckError.retryAfterSeconds != nil:
            // CloudKit also throttles with this code and a retry-after (TN3162).
            return DeviceTransportError.rateLimited(retryAfter: ckError.retryAfterSeconds)
        case .quotaExceeded:
            return DeviceTransportError.quotaExceeded
        case .zoneNotFound, .userDeletedZone:
            return DeviceTransportError.recipientUnreachable
        case .changeTokenExpired:
            return DeviceTransportError.changeTokenExpired
        default:
            return DeviceTransportError.serviceUnavailable
        }
    }
}
