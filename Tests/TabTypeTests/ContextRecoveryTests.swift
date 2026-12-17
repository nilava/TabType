import XCTest
@testable import TabType

final class ContextRecoveryTests: XCTestCase {
    func testRecognitionRetriesOnlyOnErrors() {
        var calls: [Bool] = []
        let recovered = OCRRecovery.recognize { fast in
            calls.append(fast)
            if !fast { throw CancellationError() }
            return "This is a readable synthetic sentence."
        }
        XCTAssertEqual(recovered, .text("This is a readable synthetic sentence.", fast: true))
        XCTAssertEqual(calls, [false, true])
        calls.removeAll()
        XCTAssertEqual(OCRRecovery.recognize { fast in calls.append(fast); return nil }, .empty)
        XCTAssertEqual(calls, [false])
        XCTAssertEqual(OCRRecovery.recognize { _ in throw CancellationError() }, .failed)
    }

    func testFailuresBackOffAndSuccessfulReadsRecover() {
        let now = Date(timeIntervalSince1970: 1000)
        var recovery = OCRRecovery()
        recovery.record(.failed, now: now)
        XCTAssertTrue(recovery.canAttempt(at: now))
        recovery.record(.empty, now: now)
        recovery.record(.failed, now: now)
        XCTAssertTrue(recovery.canAttempt(at: now))
        recovery.record(.failed, now: now)
        XCTAssertFalse(recovery.canAttempt(at: now))
        XCTAssertTrue(recovery.canAttempt(at: now.addingTimeInterval(61)))
        recovery.record(.text("Recovered", fast: false), now: now)
        XCTAssertTrue(recovery.canAttempt(at: now))
    }

    @MainActor func testDiagnosticsClearAndContainOnlyFixedLabelsAndCounts() {
        let stats = PickerDiagnostics()
        stats.record(.automatic)
        stats.opened(after: 0.125)
        stats.chose(2)
        stats.record(.confirmed)
        XCTAssertTrue(stats.report.contains("0 / 1 / 0 / 0"))
        XCTAssertTrue(stats.report.contains("125 / 125"))
        stats.clear()
        XCTAssertTrue(stats.counts.isEmpty)
        XCTAssertTrue(stats.waits.isEmpty)
        XCTAssertEqual(stats.slots, [0, 0, 0, 0])
    }
}
