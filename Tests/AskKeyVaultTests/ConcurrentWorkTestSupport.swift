import Foundation
import XCTest

/// Runs `body` on another thread for concurrency tests. Every wait is bounded,
/// so a broken test fails instead of hanging, and the worker's start is
/// observable, so a negative check never passes because the worker had not
/// run yet.
final class ConcurrentWork<T>: @unchecked Sendable {
    private let running = DispatchSemaphore(value: 0)
    private let done = DispatchGroup()
    private var result: Result<T, Error>?

    init(_ body: @escaping () throws -> T) {
        done.enter()
        DispatchQueue.global().async {
            self.running.signal()
            self.result = Result { try body() }
            self.done.leave()
        }
    }

    /// Whether the worker thread has started `body`. Call it once.
    func started(within seconds: TimeInterval = 5) -> Bool {
        running.wait(timeout: .now() + seconds) == .success
    }

    func finished(within seconds: TimeInterval) -> Bool {
        done.wait(timeout: .now() + seconds) == .success
    }

    /// The result, read only after the worker finished.
    func get(within seconds: TimeInterval = 10) throws -> T {
        guard finished(within: seconds) else { throw ConcurrentWorkError.unfinished }
        return try XCTUnwrap(result).get()
    }
}

enum ConcurrentWorkError: Error {
    case unfinished
}
