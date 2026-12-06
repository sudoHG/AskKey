import Foundation
import XCTest
@testable import AskKeyiOSKit

/// The system hears back exactly once per background push, and at the deadline even while the main
/// actor is busy (review round 4 of ADR 0015's push handling).
final class BackgroundPushCompletionTests: XCTestCase {
    func testTheOutcomeCompletesThePushOnceAndTheTimerThenDoesNothing() {
        let log = OutcomeLog()
        let completion = BackgroundPushCompletion(budget: 0.05) { log.append($0) }
        completion.finish(.newData)
        completion.finish(.noData)
        let pastDeadline = expectation(description: "past the deadline")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { pastDeadline.fulfill() }
        wait(for: [pastDeadline], timeout: 2)
        XCTAssertEqual(log.all, [.newData])
    }

    @MainActor
    func testTheDeadlineCompletesThePushWhileTheMainActorIsBusy() {
        let log = OutcomeLog()
        let completion = BackgroundPushCompletion(budget: 0.05) { log.append($0) }
        // A slow synchronous call, such as a keychain read, holds the main actor past the deadline.
        let start = Date()
        while log.all.isEmpty, Date().timeIntervalSince(start) < 2 {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertEqual(log.all, [.failed])
        completion.finish(.newData)
        XCTAssertEqual(log.all, [.failed], "an outcome after the deadline is dropped")
    }
}

private final class OutcomeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var outcomes: [BackgroundPushOutcome] = []

    var all: [BackgroundPushOutcome] { lock.withLock { outcomes } }

    func append(_ outcome: BackgroundPushOutcome) {
        lock.withLock { outcomes.append(outcome) }
    }
}
