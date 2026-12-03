import Foundation
import UserNotifications

/// A login or helper launch shows only the menu bar icon (#307). When that
/// launch finds a problem the person has to act on, it posts one
/// notification; clicking it opens the management window, which shows the
/// problem. Nothing opens by itself.
enum LaunchProblemReminder: Equatable {
    case agentAccessNotStarted
    case keychainConflict
    case agentAccessNeedsResume

    /// One fixed identifier, so a later launch replaces an earlier reminder.
    static let identifier = "com.sudohg.askkey.launch-problem"

    /// The most pressing problem of a launch kept in the menu bar, or nil.
    static func problem(launch: AppLaunchSource, brokerRunning: Bool, keychainConflict: Bool,
                        needsResume: Bool) -> Self? {
        guard AppLaunchPresentation.plan(for: launch).hidesMainWindow else { return nil }
        if !brokerRunning { return .agentAccessNotStarted }
        if keychainConflict { return .keychainConflict }
        return needsResume ? .agentAccessNeedsResume : nil
    }

    var message: String {
        switch self {
        case .agentAccessNotStarted: appLocalized("Ask Key could not start Agent access.")
        case .keychainConflict: appLocalized("Ask Key found conflicting keychain items.")
        case .agentAccessNeedsResume: appLocalized("Agent access is paused until you confirm its settings.")
        }
    }

    /// The notification in the App's language; clicking it opens management.
    var request: UNNotificationRequest {
        let content = UNMutableNotificationContent()
        content.title = appLocalized("Ask Key")
        content.body = message
        content.userInfo = NotificationRoute.main.userInfo
        return UNNotificationRequest(identifier: Self.identifier, content: content, trigger: nil)
    }

    enum Delivery: Equatable {
        case post
        case askFirst
        case skip
    }

    /// Notifications already allowed post at once; an undecided permission
    /// is asked for first, as an expiry reminder does.
    static func delivery(for status: UNAuthorizationStatus) -> Delivery {
        switch status {
        case .authorized, .provisional, .ephemeral: .post
        case .notDetermined: .askFirst
        default: .skip
        }
    }

    func post(center: UNUserNotificationCenter = .current()) {
        let request = request
        let add = {
            center.add(request) { error in
                if error != nil { NSLog("AskKey: launch problem notification failed") }
            }
        }
        center.getNotificationSettings { settings in
            switch Self.delivery(for: settings.authorizationStatus) {
            case .post:
                add()
            case .askFirst:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { add() }
                }
            case .skip:
                NSLog("AskKey: notifications are off; a launch problem shows only in the menu bar")
            }
        }
    }
}
