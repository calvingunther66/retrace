import Foundation

/// What to do when OCR redaction (phrase match or secret scrubber) needs the master key to
/// keep the original recoverable, but `ReversibleOCRScrambler.currentAppWideSecret()` is nil.
///
/// `currentScrambleSecret()` collapses two very different situations into nil:
///  - there is no master key at all (never created, or deleted), and
///  - a key exists in the Keychain but could not be read right now (locked keychain,
///    transient `SecItemCopyMatching` failure).
///
/// Indexing the matched text in the clear is never an option (that was the old fail-open
/// behaviour). For the first case the text is masked in the index with no recoverable
/// original, because waiting cannot help. For the second, masking would destroy text that
/// a retry could have protected AND kept, so the frame is retried instead (bounded by the
/// queue's normal retry limit; frames that exhaust it land in `.failed` and are picked up by
/// the idle failed-frame top-up).
///
/// Deliberately NOT routed through `.deferredSourceNotReady`: that path re-enqueues with a
/// 500ms sleep and fails the frame after 60 attempts with a WAL-specific message, which
/// would hot-loop workers for an indefinitely missing key.
enum MissingMasterKeyDisposition: Equatable {
    case maskWithoutRecovery
    case retryFrameLater

    static func resolve(keychainHasMasterKey: Bool) -> MissingMasterKeyDisposition {
        keychainHasMasterKey ? .retryFrameLater : .maskWithoutRecovery
    }
}

/// Accumulates redaction counters between flushes so that a secret sitting on screen does
/// not write one `daily_metrics` row per captured frame. Pure value type with an injected
/// clock; the caller decides how to persist what `drainIfDue` returns.
struct RedactionMetricAccumulator: Equatable {
    struct Drained: Equatable {
        /// Phrase-matched nodes masked with no master key (originals not kept).
        var phraseNodesMaskedWithoutKey = 0
        var phraseFramesMaskedWithoutKey = 0
        /// Scrubber spans per label, split by whether the original was kept recoverable.
        var scrubberSpans: [Key: Int] = [:]
        var scrubberFrames: [Key: Int] = [:]
    }

    struct Key: Hashable {
        let label: String
        let recoverable: Bool
    }

    static let minimumFlushInterval: TimeInterval = 60

    private var pending = Drained()
    private var lastFlush: Date?

    var isEmpty: Bool { pending == Drained() }

    mutating func recordPhraseMaskedWithoutKey(nodes: Int) {
        guard nodes > 0 else { return }
        pending.phraseNodesMaskedWithoutKey += nodes
        pending.phraseFramesMaskedWithoutKey += 1
    }

    mutating func recordScrubberSpans(_ labelCounts: [String: Int], recoverable: Bool) {
        for (label, count) in labelCounts where count > 0 {
            let key = Key(label: label, recoverable: recoverable)
            pending.scrubberSpans[key, default: 0] += count
            pending.scrubberFrames[key, default: 0] += 1
        }
    }

    /// Returns and clears the pending counters if there is anything to report and at least
    /// `minimumFlushInterval` has passed since the previous flush; otherwise nil.
    mutating func drainIfDue(now: Date) -> Drained? {
        guard !isEmpty else { return nil }
        if let lastFlush, now.timeIntervalSince(lastFlush) < Self.minimumFlushInterval {
            return nil
        }
        lastFlush = now
        let drained = pending
        pending = Drained()
        return drained
    }
}
