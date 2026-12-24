import XCTest
import Foundation
@testable import Processing

final class RedactionPolicyTests: XCTestCase {
    // MARK: - Missing master key

    func testUnreadableKeyIsRetriedButAbsentKeyIsMasked() {
        // Key item exists in the Keychain but could not be loaded: retrying keeps data.
        XCTAssertEqual(MissingMasterKeyDisposition.resolve(keychainHasMasterKey: true), .retryFrameLater)
        // No key at all: waiting cannot help, so fail closed by masking.
        XCTAssertEqual(MissingMasterKeyDisposition.resolve(keychainHasMasterKey: false), .maskWithoutRecovery)
    }

    // MARK: - Metric aggregation

    func testAccumulatorCollapsesPerFrameHitsIntoOneFlushPerMinute() {
        var accumulator = RedactionMetricAccumulator()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        XCTAssertNil(accumulator.drainIfDue(now: t0), "nothing pending -> nothing to report")

        // A token sitting on screen for 30 captures.
        for _ in 0..<30 {
            accumulator.recordScrubberSpans(["jwt": 1], recoverable: true)
        }
        accumulator.recordScrubberSpans(["card": 2], recoverable: false)

        let first = accumulator.drainIfDue(now: t0)
        XCTAssertEqual(first?.scrubberSpans[.init(label: "jwt", recoverable: true)], 30)
        XCTAssertEqual(first?.scrubberFrames[.init(label: "jwt", recoverable: true)], 30)
        XCTAssertEqual(first?.scrubberSpans[.init(label: "card", recoverable: false)], 2)

        // More hits inside the minute are held back...
        accumulator.recordScrubberSpans(["jwt": 1], recoverable: true)
        XCTAssertNil(accumulator.drainIfDue(now: t0.addingTimeInterval(59)))
        // ...and reported, undiminished, once the minute has passed.
        let second = accumulator.drainIfDue(now: t0.addingTimeInterval(61))
        XCTAssertEqual(second?.scrubberSpans[.init(label: "jwt", recoverable: true)], 1)
        XCTAssertTrue(accumulator.isEmpty)
    }

    func testAccumulatorTracksPhraseNodesMaskedWithoutKey() {
        var accumulator = RedactionMetricAccumulator()
        accumulator.recordPhraseMaskedWithoutKey(nodes: 0)
        XCTAssertTrue(accumulator.isEmpty, "zero nodes is not an event")
        accumulator.recordPhraseMaskedWithoutKey(nodes: 3)
        accumulator.recordPhraseMaskedWithoutKey(nodes: 1)
        let drained = accumulator.drainIfDue(now: Date())
        XCTAssertEqual(drained?.phraseNodesMaskedWithoutKey, 4)
        XCTAssertEqual(drained?.phraseFramesMaskedWithoutKey, 2)
    }

    // MARK: - Live OCR timeout gate

    func testLiveOCRGateTripsPausesAndProbesAfterCooldown() {
        let clock = TestClock(Date(timeIntervalSince1970: 1_700_000_000))
        let gate = LiveOCRTimeoutGate(threshold: 2, cooldown: 300, now: { clock.now })

        XCTAssertTrue(gate.allowsAttempt())
        XCTAssertFalse(gate.recordTimeout(), "one slow screenshot must not pause live OCR")
        XCTAssertTrue(gate.allowsAttempt())
        XCTAssertTrue(gate.recordTimeout(), "second consecutive timeout trips the gate")

        XCTAssertFalse(gate.allowsAttempt())
        clock.advance(299)
        XCTAssertFalse(gate.allowsAttempt())

        clock.advance(2)
        XCTAssertTrue(gate.allowsAttempt(), "first call after cooldown is a probe")
        XCTAssertFalse(gate.allowsAttempt(), "concurrent callers must not all probe")

        // The probe times out again: immediately re-tripped for a full cooldown.
        XCTAssertTrue(gate.recordTimeout())
        clock.advance(10)
        XCTAssertFalse(gate.allowsAttempt())

        // A later successful probe fully resets it.
        clock.advance(300)
        XCTAssertTrue(gate.allowsAttempt())
        gate.recordSuccess()
        XCTAssertFalse(gate.isTripped)
        XCTAssertFalse(gate.recordTimeout(), "streak restarts from zero after a success")
    }

    func testLiveOCRGateDoesNotShareStateWithThePipelineBreaker() {
        let breaker = OCRCircuitBreaker(threshold: 2)
        let gate = LiveOCRTimeoutGate(threshold: 1)
        gate.recordTimeout()
        XCTAssertTrue(gate.isTripped)
        XCTAssertFalse(breaker.isOpen)
        XCTAssertEqual(breaker.consecutiveTimeoutCount, 0)
    }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    init(_ start: Date) { current = start }
    var now: Date { lock.lock(); defer { lock.unlock() }; return current }
    func advance(_ seconds: TimeInterval) { lock.lock(); current = current.addingTimeInterval(seconds); lock.unlock() }
}
