import XCTest
@testable import Processing

final class OCRCircuitBreakerTests: XCTestCase {
    func testFreshBreakerIsClosed() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        XCTAssertFalse(breaker.isOpen)
        XCTAssertEqual(breaker.consecutiveTimeoutCount, 0)
    }

    func testSingleTimeoutBelowThresholdDoesNotTrip() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        let tripped = breaker.recordTimeout()
        XCTAssertFalse(tripped)
        XCTAssertFalse(breaker.isOpen)
        XCTAssertEqual(breaker.consecutiveTimeoutCount, 1)
    }

    func testConsecutiveTimeoutsAtThresholdTripTheBreaker() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        XCTAssertFalse(breaker.recordTimeout())
        let tripped = breaker.recordTimeout()
        XCTAssertTrue(tripped)
        XCTAssertTrue(breaker.isOpen)
    }

    func testSuccessBetweenTimeoutsResetsTheStreak() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        XCTAssertFalse(breaker.recordTimeout())
        breaker.recordSuccess()
        XCTAssertEqual(breaker.consecutiveTimeoutCount, 0)

        // A single subsequent timeout should not trip it -- the streak was reset.
        let tripped = breaker.recordTimeout()
        XCTAssertFalse(tripped)
        XCTAssertFalse(breaker.isOpen)
    }

    func testOnceTrippedStaysTrippedEvenAfterSuccess() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        _ = breaker.recordTimeout()
        _ = breaker.recordTimeout()
        XCTAssertTrue(breaker.isOpen)

        // Recovery only happens through an explicit reset() -- a late success
        // must not silently re-enable a Vision pipeline we believe is wedged.
        breaker.recordSuccess()
        XCTAssertTrue(breaker.isOpen)
    }

    func testVisionStuckReturningErrorsTripsTheBreakerAndResetClearsIt() {
        let breaker = OCRCircuitBreaker(threshold: 2, errorThreshold: 3)
        XCTAssertFalse(breaker.recordError())
        XCTAssertFalse(breaker.recordError())
        breaker.recordSuccess()
        // One bad frame among good ones must never add up to a pause.
        XCTAssertFalse(breaker.recordError())
        XCTAssertFalse(breaker.recordError())
        XCTAssertFalse(breaker.isOpen)
        XCTAssertTrue(breaker.recordError())
        XCTAssertTrue(breaker.isOpen)

        breaker.reset()
        XCTAssertFalse(breaker.isOpen)
        XCTAssertFalse(breaker.recordError())
    }

    func testAnErrorEndsATimeoutStreak() {
        let breaker = OCRCircuitBreaker(threshold: 2, errorThreshold: 3)
        breaker.recordTimeout()
        breaker.recordError()
        XCTAssertFalse(breaker.recordTimeout())
        XCTAssertFalse(breaker.isOpen)
    }

    func testThresholdOneTripsOnFirstTimeout() {
        let breaker = OCRCircuitBreaker(threshold: 1)
        let tripped = breaker.recordTimeout()
        XCTAssertTrue(tripped)
        XCTAssertTrue(breaker.isOpen)
    }

    func testResetRestoresFreshState() {
        let breaker = OCRCircuitBreaker(threshold: 1)
        _ = breaker.recordTimeout()
        XCTAssertTrue(breaker.isOpen)

        breaker.reset()
        XCTAssertFalse(breaker.isOpen)
        XCTAssertEqual(breaker.consecutiveTimeoutCount, 0)
    }

    func testConcurrentTimeoutsTripExactlyOnceAndCountAccurately() {
        let iterations = 500
        let breaker = OCRCircuitBreaker(threshold: iterations)
        let expectation = expectation(description: "all timeouts recorded")
        expectation.expectedFulfillmentCount = iterations

        DispatchQueue.concurrentPerform(iterations: iterations) { _ in
            _ = breaker.recordTimeout()
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 5)
        XCTAssertEqual(breaker.consecutiveTimeoutCount, iterations)
        XCTAssertTrue(breaker.isOpen)
    }
}
