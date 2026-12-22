import CloudKit

/// The one database subscription of a member (credential-sync spec → CloudKit layout →
/// Subscriptions). The engine usually saves it itself.
public enum SyncSubscription {
    static let id: CKSubscription.ID = "askkey_sync"

    /// Content-available only.
    static func make() -> CKDatabaseSubscription {
        let subscription = CKDatabaseSubscription(subscriptionID: id)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        return subscription
    }

    /// Whether a push is a hint to fetch the library. An inbox push is a query notification.
    public static func isPush(_ notification: CKNotification) -> Bool {
        notification is CKDatabaseNotification && notification.subscriptionID == id
    }
}
