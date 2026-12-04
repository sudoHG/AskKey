import AskKeyDevices
import Foundation
import UserNotifications

/// The notification's content. Every push first gets the generic text: the
/// extension's own title and body, no subtitle, no attachments, the app's
/// category and only the record name in the user info, so nothing an
/// attacker's subscription put in a push survives. Only a verified request
/// changes the body, the thread and the interruption level, and only an
/// answered delivery check adds its mark to the user info.
enum NotificationContentBuilder {
    /// The user info key the app reads the record name from (`PushHintReader`).
    static let recordNameKey = "askkey.recordName"
    /// The user info key that marks a delivery check this extension verified
    /// and answered (#361); the app reads it as
    /// `AskKeyAppDelegate.answeredDeliveryCheckKey` and does not present such
    /// a notification while it is in front. Not a category: a subscription's
    /// notification info sets the category of the payload iOS shows when the
    /// extension does not run, while CloudKit's payload has only `aps` and
    /// `ck` at its top level, so this key appears only on content built here.
    static let answeredDeliveryCheckKey = "askkey.answeredDeliveryCheck"

    static func content(_ decision: NotificationDecision, recordName: String?,
                        strings: NotificationStrings) -> UNNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = strings.text(NotificationStrings.title)
        content.body = strings.text(NotificationStrings.genericBody)
        content.sound = .default
        content.categoryIdentifier = CloudKitInboxLayout.notificationCategory
        var userInfo: [String: Any] = recordName.map { [recordNameKey: $0] } ?? [:]
        content.interruptionLevel = .active
        switch decision {
        case .request(let request):
            content.body = request.body
            content.threadIdentifier = request.threadIdentifier
            content.interruptionLevel = request.isTimeSensitive ? .timeSensitive : .active
        case .answeredDeliveryCheck:
            userInfo[answeredDeliveryCheckKey] = true
        case .generic:
            break
        }
        content.userInfo = userInfo
        return content
    }
}

/// The Notification Service Extension. The content handler runs exactly
/// once: with the processor's content, or with the generic text when the
/// system's time runs out first, after which the processor sends nothing.
final class NotificationService: UNNotificationServiceExtension {
    /// Tests replace it before `didReceive`.
    var makeEnvironment: () -> NotificationEnvironment = NotificationEnvironment.live

    private let lock = NSLock()
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var fallback: UNNotificationContent?
    /// The running push, for tests to wait on.
    private(set) var work: Task<Void, Never>?

    override func didReceive(_ request: UNNotificationRequest,
                             withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let push = PushInfo(userInfo: request.content.userInfo)
        let environment = makeEnvironment()
        let generic = NotificationContentBuilder.content(.generic(.notAMessagePush), recordName: push.recordName,
                                                         strings: environment.strings)
        lock.withLock {
            self.contentHandler = contentHandler
            fallback = generic
            // Holds the extension until it delivers; the system keeps it
            // anyway until the handler runs or the time runs out.
            work = Task {
                let decision = await NotificationProcessor(environment: environment).process(push)
                self.deliver(NotificationContentBuilder.content(decision, recordName: push.recordName,
                                                                strings: environment.strings))
            }
        }
    }

    /// Takes the handler in the same step that ends the run, so content
    /// the processor finishes afterwards can no longer replace the generic text.
    override func serviceExtensionTimeWillExpire() {
        let (task, handler, generic) = lock.withLock {
            defer { contentHandler = nil }
            return (work, contentHandler, fallback)
        }
        task?.cancel()
        if let handler, let generic { handler(generic) }
    }

    private func deliver(_ content: UNNotificationContent) {
        let handler: ((UNNotificationContent) -> Void)? = lock.withLock {
            defer { contentHandler = nil }
            return contentHandler
        }
        handler?(content)
    }
}

extension NotificationEnvironment {
    /// The extension's wiring: the shared keychain group and the CloudKit
    /// container from its Info.plist. Only the Ad Hoc export sets the
    /// container, and only that build carries the iCloud entitlement; every
    /// other build never creates a container and keeps the generic text.
    static func live() -> NotificationEnvironment {
        let bundle = Bundle.main
        let container = (bundle.object(forInfoDictionaryKey: "CloudKitContainerIdentifier") as? String)
            .flatMap { $0.isEmpty ? nil : $0 }
        return NotificationEnvironment(
            keychain: ExtensionKeychain(store: DataProtectionKeychain(bundle: bundle)),
            restoreIdentity: { try SecureEnclaveDeviceIdentity.restore(from: $0, operationalOnly: true) },
            makeInbox: { device in
                container.map {
                    CloudKitNotificationInbox(transport: CloudKitDeviceTransport(containerIdentifier: $0, deviceID: device,
                                                                                 platform: .iOS))
                }
            },
            clock: SystemDeviceClock(),
            strings: .bundle())
    }
}
