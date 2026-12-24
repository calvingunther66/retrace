import Foundation

/// Bounds how many times VisionOCR will spin up a new watchdog thread for a
/// hung Vision call before giving up (until `reset()` or a process restart).
///
/// Context: `VisionOCR.performWithWatchdog` runs `handler.perform([request])`
/// on a dedicated `DispatchQueue` so a hang can't wedge the cooperative
/// thread pool. But that underlying call is a synchronous, uncancellable
/// call into Vision's own internal capacity-limited queue
/// (`VNControlledCapacityTasksQueue`). Once that internal queue wedges,
/// every subsequent OCR call also blocks trying to enter it -- observed in
/// production as 300+ leaked `processing.ocr.vision_watchdog` threads, each
/// still holding its retained frame image, consuming tens of GB. Cancelling
/// the request on timeout does not free the blocked thread; only abandoning
/// the attempt does, and each abandoned attempt is a permanent leak.
///
/// This breaker makes that leak bounded instead of unbounded: after
/// `threshold` *consecutive* timeouts, it trips, and every OCR call fails
/// immediately without touching Vision (no new thread, no new leak) until
/// the breaker is explicitly `reset()`. A reset happens via the user's
/// "Restart OCR" action or automatically through
/// `FrameProcessingQueue.attemptOCRAutoRecoveryIfEligible()` once resource
/// pressure has stayed nominal (bounded attempts); otherwise it stays open until
/// the process restarts. A threshold of 1 would also stop the leak but risks
/// disabling OCR for the rest of the session over a single isolated slow
/// frame; requiring consecutive failures (any success resets the counter)
/// distinguishes "Vision is globally wedged" (every call hangs) from
/// "one frame was unusually slow" (rare, self-resolving).
///
/// It also trips after `errorThreshold` consecutive *errors*. Vision can get stuck so that
/// every call returns at once with the same internal error (seen in production:
/// `CRImageReaderError 1` for six days, until relaunch). That leaks nothing, but without a
/// pause every new frame spends its retries and is marked failed.
final class OCRCircuitBreaker: @unchecked Sendable {
    private let lock = NSLock()
    private var consecutiveTimeouts = 0
    private var consecutiveErrors = 0
    private var tripped = false

    let threshold: Int
    let errorThreshold: Int

    init(threshold: Int = 2, errorThreshold: Int = 10) {
        precondition(threshold >= 1, "threshold must be at least 1")
        precondition(errorThreshold >= 1, "errorThreshold must be at least 1")
        self.threshold = threshold
        self.errorThreshold = errorThreshold
    }

    /// Whether the breaker has tripped, i.e. new Vision calls are being refused
    /// ("open" circuit). False means calls are allowed.
    var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tripped
    }

    /// Number of consecutive timeouts recorded so far (for diagnostics/logging).
    var consecutiveTimeoutCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return consecutiveTimeouts
    }

    /// Call after a Vision request succeeds -- resets both streaks.
    func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts = 0
        consecutiveErrors = 0
    }

    /// Call after a Vision request returns an error. Returning at all shows Vision is not hung,
    /// so this ends the timeout streak. Returns true if this call is the one that trips the breaker.
    @discardableResult
    func recordError() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts = 0
        consecutiveErrors += 1
        guard !tripped, consecutiveErrors >= errorThreshold else { return false }
        tripped = true
        return true
    }

    /// Call after a Vision request's watchdog fires. Returns true if this
    /// call is the one that trips the breaker.
    @discardableResult
    func recordTimeout() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts += 1
        if consecutiveTimeouts >= threshold {
            tripped = true
        }
        return tripped
    }

    /// Opens the breaker immediately, without waiting for `threshold` consecutive
    /// timeouts. Used when a warm-up probe has already proven Vision is unresponsive, so
    /// issuing real frames (each of which would leak a thread) can't help.
    func trip() {
        lock.lock()
        defer { lock.unlock() }
        tripped = true
    }

    /// Restores a fresh, untripped state. Used by tests, by the user-initiated
    /// "Restart OCR" recovery action, and by
    /// `FrameProcessingQueue.attemptOCRAutoRecoveryIfEligible()` (via
    /// `VisionOCR.resetCircuitBreaker()`) once system resource pressure has been
    /// nominal for a sustained period. Deliberately never resets on a bare timer —
    /// the underlying Vision wedge this breaker guards against doesn't self-heal on
    /// its own, so retrying on a fixed schedule regardless of system state would just
    /// reproduce the original unbounded leak; gating on pressure having actually
    /// recovered is what makes the automatic retry safe.
    func reset() {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts = 0
        consecutiveErrors = 0
        tripped = false
    }
}

/// Bounds the thread/image leak from *live-screenshot* OCR timeouts without letting
/// them touch the shared pipeline breaker.
///
/// Decision (live OCR vs. the shared `OCRCircuitBreaker`): a live timeout leaks a
/// watchdog thread plus its retained image exactly like a pipeline timeout, so it must
/// be bounded. It deliberately does NOT feed the shared breaker, because (1) a live
/// timeout is as likely to be one oversized screenshot as a global Vision wedge, and
/// tripping the shared breaker would pause background indexing for it, and (2) a live
/// *success* must not reset the pipeline's consecutive-timeout streak. Instead the live
/// path (a) fails fast whenever the shared breaker is already open (a proven wedge) and
/// (b) counts its own consecutive timeouts here. After `threshold` of them live OCR is
/// refused for `cooldown`, then a single probe attempt is allowed again (half-open), so
/// the worst-case leak is bounded by one thread per `cooldown` rather than one per click.
final class LiveOCRTimeoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private var consecutiveTimeouts = 0
    private var trippedAt: Date?

    let threshold: Int
    let cooldown: TimeInterval

    init(threshold: Int = 2, cooldown: TimeInterval = 300, now: @escaping @Sendable () -> Date = { Date() }) {
        precondition(threshold >= 1, "threshold must be at least 1")
        self.threshold = threshold
        self.cooldown = cooldown
        self.now = now
    }

    /// Whether a live OCR attempt may start. While tripped this is false until `cooldown`
    /// has elapsed; the first call after that is allowed through as a probe.
    func allowsAttempt() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let trippedAt else { return true }
        if now().timeIntervalSince(trippedAt) >= cooldown {
            // Half-open: let one probe through. Re-arm the clock so concurrent callers
            // don't all probe; a success resets, a timeout re-trips immediately.
            self.trippedAt = now()
            consecutiveTimeouts = threshold - 1
            return true
        }
        return false
    }

    /// Returns true if this timeout tripped the gate.
    @discardableResult
    func recordTimeout() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts += 1
        if consecutiveTimeouts >= threshold {
            trippedAt = now()
            return true
        }
        return false
    }

    func recordSuccess() {
        lock.lock()
        defer { lock.unlock() }
        consecutiveTimeouts = 0
        trippedAt = nil
    }

    func reset() { recordSuccess() }

    var isTripped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return trippedAt != nil
    }
}
