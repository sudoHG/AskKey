import UserNotifications
import XCTest
@testable import AskKeyAppKit

/// A login or helper launch keeps Ask Key in the menu bar (#307); a problem
/// the person has to act on is posted once as a notification (#377, F9).
final class LaunchProblemReminderTests: AskKeyAppTestCase {
    private var previousLanguage = AppLanguage.current

    override func setUp() {
        super.setUp()
        previousLanguage = AppLanguage.current
    }

    override func tearDown() {
        AppLanguage.current = previousLanguage
        super.tearDown()
    }

    func testOnlyALaunchKeptInTheMenuBarTellsAboutAProblem() {
        for launch in [AppLaunchSource.loginItem, .helper] {
            XCTAssertEqual(problem(launch, brokerRunning: false), .agentAccessNotStarted)
            XCTAssertEqual(problem(launch, keychainConflict: true), .keychainConflict)
            XCTAssertEqual(problem(launch, needsResume: true), .agentAccessNeedsResume)
            XCTAssertNil(problem(launch), "nothing to tell")
        }
        XCTAssertNil(problem(.active, brokerRunning: false, keychainConflict: true, needsResume: true),
                     "a launch the person asked for opens the window, which shows the problem")
    }

    func testTheMostPressingProblemIsTheOneNotification() {
        XCTAssertEqual(problem(.loginItem, brokerRunning: false, keychainConflict: true, needsResume: true),
                       .agentAccessNotStarted)
        XCTAssertEqual(problem(.loginItem, keychainConflict: true, needsResume: true), .keychainConflict,
                       "a conflict needs more than Resume")
    }

    func testTheNotificationNamesTheProblemAndOpensManagement() {
        let expected: [(LaunchProblemReminder, String, String)] = [
            (.agentAccessNotStarted, "Ask Key could not start Agent access.",
             "请旨无法启动 Agent 访问。"), // i18n-literal: Expected Simplified Chinese catalog value.
            (.keychainConflict, "Ask Key found conflicting keychain items.",
             "请旨发现钥匙串项目冲突。"), // i18n-literal: Expected Simplified Chinese catalog value.
            (.agentAccessNeedsResume, "Agent access is paused until you confirm its settings.",
             "Agent 访问已暂停，等待确认设置。"), // i18n-literal: Expected Simplified Chinese catalog value.
        ]
        for (problem, english, chinese) in expected {
            AppLanguage.current = "en"
            let request = problem.request
            XCTAssertEqual(request.identifier, LaunchProblemReminder.identifier)
            XCTAssertNil(request.trigger)
            XCTAssertEqual(request.content.title, "Ask Key")
            XCTAssertEqual(request.content.body, english)
            XCTAssertNil(request.content.badge)
            XCTAssertEqual(request.content.userInfo as NSDictionary, [:] as NSDictionary)
            XCTAssertEqual(NotificationRoute(userInfo: request.content.userInfo), .main)
            AppLanguage.current = "zh-Hans"
            XCTAssertEqual(problem.request.content.title, "请旨") // i18n-literal: Expected Simplified Chinese brand name.
            XCTAssertEqual(problem.request.content.body, chinese)
        }
    }

    @MainActor
    func testClickingTheNotificationOpensManagementInAnyState() {
        for entryState in [SettingsEntryState.locked, .management] {
            let navigation = ManagementNavigation()
            var opened = 0
            navigation.handleNotificationResponse(
                actionIdentifier: UNNotificationDefaultActionIdentifier,
                userInfo: LaunchProblemReminder.agentAccessNeedsResume.request.content.userInfo,
                entryState: entryState,
                openManagement: { opened += 1 },
                checkForUpdates: { XCTFail("A launch problem is not an update") }
            )
            XCTAssertEqual(opened, 1, "\(entryState)")
        }
    }

    func testAnUndecidedPermissionIsAskedForAndARefusedOneIsKept() {
        XCTAssertEqual(LaunchProblemReminder.delivery(for: .authorized), .post)
        XCTAssertEqual(LaunchProblemReminder.delivery(for: .provisional), .post)
        XCTAssertEqual(LaunchProblemReminder.delivery(for: .notDetermined), .askFirst)
        XCTAssertEqual(LaunchProblemReminder.delivery(for: .denied), .skip)
    }

    private func problem(_ launch: AppLaunchSource, brokerRunning: Bool = true, keychainConflict: Bool = false,
                         needsResume: Bool = false) -> LaunchProblemReminder? {
        LaunchProblemReminder.problem(launch: launch, brokerRunning: brokerRunning,
                                      keychainConflict: keychainConflict, needsResume: needsResume)
    }
}
