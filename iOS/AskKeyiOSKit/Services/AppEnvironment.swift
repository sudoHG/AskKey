import AskKeyDevices
import Foundation

/// Face ID or Touch ID, as the welcome screen checks it.
public enum BiometryKind: Hashable, Sendable {
    case faceID
    case touchID
}

public enum BiometryStatus: Hashable, Sendable {
    case enrolled(BiometryKind)
    case notEnrolled(BiometryKind)
    /// The iPhone has no passcode, so Face ID or Touch ID cannot be set up.
    case passcodeNotSet
    /// The person turned Face ID or Touch ID off for Ask Key in Settings.
    case deniedForApp(BiometryKind)
    /// This iPhone has neither Face ID nor Touch ID.
    case unavailable
}

public protocol BiometryChecking: Sendable {
    func status() -> BiometryStatus
}

public enum CameraAccess: Hashable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    /// No camera, as in the iOS Simulator.
    case unavailable
}

public protocol CameraAccessChecking: Sendable {
    func access() -> CameraAccess
    /// Shows the system's camera prompt once; returns whether access was granted.
    func requestAccess() async -> Bool
}

/// Whether Ask Key may show notifications, as Settings → Ask Key →
/// Notifications says.
public enum NotificationAuthorization: Hashable, Sendable {
    /// Allowed, including delivered quietly or provisionally.
    case allowed
    /// The person turned notifications off for Ask Key.
    case denied
    /// The person was not asked yet.
    case notDetermined
}

/// The system notification center as the app uses it. A push is only a
/// hint to fetch the inbox: nothing here acts on a notification's text,
/// category or action.
public protocol NotificationCenterAccess: Sendable {
    /// Asks for alert and sound permission and registers for remote notifications.
    func requestAuthorizationAndRegister() async
    /// At a later launch: registers again, and asks only if the person was never asked.
    func registerAtLaunch() async
    /// Reads the current authorization; asks for nothing.
    func authorization() async -> NotificationAuthorization
    /// The pushes for this device's own inbox that are still in Notification Center.
    func deliveredPushHints(for device: DeviceID) async -> [PushHint]
    func removeDeliveredNotifications(identifiers: [String])
}

/// Creates and restores the device identity with the iPhone's key protection.
public protocol DeviceIdentityFactory: Sendable {
    var isSecureEnclaveAvailable: Bool { get }
    func upgrade(_ legacy: DeviceIdentityKeyBlobs) throws -> DeviceIdentityKeyBlobs
    /// Creates six new keys and returns them with their blobs. Throws `DeviceIdentityError`.
    func create() throws -> (identity: any DeviceIdentity, blobs: DeviceIdentityKeyBlobs)
    /// Throws `DeviceIdentityError`.
    func restore(_ blobs: DeviceIdentityKeyBlobs) throws -> any DeviceIdentity
}

/// The inbox transport with the account and inbox calls of the CloudKit transport.
public protocol InboxTransport: DeviceTransport, DeviceInboxRemoval {
    func accountState(storedUserRecordName: String?, onAuthenticationFailure: @escaping @Sendable () -> Void) async -> CloudKitAccountState
    func prepareInbox(permit: DeviceSendPermit) async throws -> InboxPreparation
}

extension CloudKitDeviceTransport: InboxTransport {}

/// Creates the transport. Creating a CloudKit container terminates an app
/// whose signed entitlements lack it, so the app asks for a transport only
/// after the welcome checks passed (or an identity created after them
/// exists) and only when `isConfigured` is true.
public protocol InboxTransportFactory: Sendable {
    /// Whether this build names a CloudKit container in its Info.plist. Only
    /// the Ad Hoc export of `scripts/build-ios.sh` does, together with the
    /// iCloud entitlement.
    var isConfigured: Bool { get }
    /// Nil when the build is not configured.
    func makeTransport(for device: DeviceID) -> (any InboxTransport)?
    /// Yields whenever the system reports an iCloud account change.
    func accountChanges(invalidate: @escaping @Sendable () -> Void) -> AsyncStream<Void>
}

/// Everything the app reaches outside its own memory. `live()` is the only
/// production wiring; tests pass fakes.
public struct AppEnvironment {
    public var identities: any DeviceIdentityFactory
    public var keychain: any SecureItemStore
    public var localState: any LocalStateStore
    public var biometry: any BiometryChecking
    public var camera: any CameraAccessChecking
    public var notifications: any NotificationCenterAccess
    public var cloud: any InboxTransportFactory
    public var clock: any DeviceClock
    /// The stored requests, decisions and markers of the approver.
    public var approvals: any ApprovalStateStore
    /// The history's encrypted file and its key (#349); the notification
    /// extension reaches neither.
    public var historyFiles: any HistoryFileStore
    public var historyKeys: any HistoryKeyStore
    /// The name proposed to the Mac, which can rename the device.
    public var deviceName: @MainActor () -> String
    /// Device traffic notices; the unified log unless a caller supplies its own.
    public var log: @Sendable (DeviceTrafficEvent) -> Void

    public init(identities: any DeviceIdentityFactory, keychain: any SecureItemStore, localState: any LocalStateStore,
                biometry: any BiometryChecking, camera: any CameraAccessChecking,
                notifications: any NotificationCenterAccess, cloud: any InboxTransportFactory,
                clock: any DeviceClock, approvals: any ApprovalStateStore, historyFiles: any HistoryFileStore,
                historyKeys: any HistoryKeyStore, deviceName: @escaping @MainActor () -> String,
                log: (@Sendable (DeviceTrafficEvent) -> Void)? = nil) {
        self.log = log ?? AppLog.traffic
        self.identities = identities
        self.keychain = keychain
        self.localState = localState
        self.biometry = biometry
        self.camera = camera
        self.notifications = notifications
        self.cloud = cloud
        self.clock = clock
        self.approvals = approvals
        self.historyFiles = historyFiles
        self.historyKeys = historyKeys
        self.deviceName = deviceName
    }
}
