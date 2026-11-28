import Foundation
import os

/// How keychain and device storage failures are logged (#368): the error's
/// type and case, with the OSStatus of a keychain failure. A log line never
/// carries an item's value, a credential or device name, or a path.
package enum AppKeyStoreLog {
    static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "AskKeyVault", category: "Keychain")

    package static func summary(of error: Error) -> String {
        switch error {
        case let error as AppKeyStoreError:
            // Every payload is an OSStatus or an item kind.
            return "AppKeyStoreError.\(error)"
        case let error as DeviceStorageError:
            return "DeviceStorageError.\(error)"
        default:
            // Other payloads may hold names, so only the domain and code.
            let bridged = error as NSError
            return "\(bridged.domain) \(bridged.code)"
        }
    }
}
