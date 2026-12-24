import Foundation

/// Why an Ask-AI retrieval came back with nothing, as a closed set of causes instead of one generic
/// "nothing matched" sentence. Each cause tells the model (and the user) something different about what can
/// and cannot be concluded: "you never opened X" is only a fair conclusion for `.noMatch`.
public struct AIEmptyResultDiagnosis: Sendable, Equatable {
    public enum Cause: String, Sendable, CaseIterable {
        /// The search was cut off by its deadline/budget, so nothing can be ruled out.
        case searchTimedOut
        /// Retrace captured no frames at all in the question's time window (recording off, paused, locked, asleep).
        case noCaptureInWindow
        /// Frames exist for the window but none while the named app(s) were in front.
        case appNotCaptured
        /// A large share of the window's frames have not been text-indexed yet; the answer may exist but is not searchable.
        case indexBacklog
        /// Frames matched in the index but their stored text had none of the question's words (redacted/replaced text).
        case matchedWithoutPassage
        /// Capture, scope and index are healthy and every relaxation tier ran; the words are simply not in the history.
        case noMatch
    }

    public let cause: Cause
    public let windowStart: Date
    public let windowEnd: Date
    /// Frames found in the window (a sample, capped at `AIEmptyResultDiagnosis.sampleLimit`); nil if the lookup failed.
    public let framesInWindow: Int?
    public let framesCapped: Bool
    /// True when the question named an app; `appSeenInWindow` then says whether that app was ever captured in the window.
    public let appScoped: Bool
    public let appSeenInWindow: Bool?
    /// Of the sampled frames, how many are still waiting for OCR/indexing.
    public let backlogFrames: Int?
    public let sampledFrames: Int?
    public let lastCaptureAt: Date?
    /// Deepest relaxation tier that actually ran (0 = strict AND ... last = any-term OR) and how many tiers exist.
    public let deepestTier: Int?
    public let tierCount: Int?
    public let timedOut: Bool

    /// Window used when the question does not name a time range (matches the widest recency span the retriever tries).
    public static let defaultWindow: TimeInterval = 30 * 86_400
    public static let sampleLimit = 200

    /// Everything the classifier looks at, separated so the decision is a pure, table-testable function.
    struct Inputs {
        var timedOut: Bool
        var framesInWindow: Int?
        var appScoped: Bool
        var appSeenInWindow: Bool?
        var backlogFrames: Int?
        var sampledFrames: Int?
        var anyCandidates: Bool
    }

    /// At least this share of the sampled frames (and at least `minBacklogFrames`) must be un-indexed to blame the backlog.
    static let backlogShare = 0.25
    static let minBacklogFrames = 3

    static func classify(_ i: Inputs) -> Cause {
        if i.timedOut { return .searchTimedOut }
        if let n = i.framesInWindow, n == 0 { return .noCaptureInWindow }
        if i.appScoped, i.appSeenInWindow == false { return .appNotCaptured }
        if let backlog = i.backlogFrames, let sampled = i.sampledFrames, sampled > 0,
           backlog >= minBacklogFrames, Double(backlog) / Double(sampled) >= backlogShare {
            return .indexBacklog
        }
        if i.anyCandidates { return .matchedWithoutPassage }
        return .noMatch
    }

    /// One deterministic sentence for the prompt preamble / exported `notes`. Never contains the question text.
    public func note(timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "EEE MMM d, h:mm a"
        let span = "\(f.string(from: windowStart)) to \(f.string(from: windowEnd))"

        switch cause {
        case .searchTimedOut:
            return "The history search ran out of time before it could finish, so nothing was ruled out; do not conclude that it never appeared on screen."
        case .noCaptureInWindow:
            var s = "Retrace has no captured frames between \(span)"
            if let last = lastCaptureAt { s += " (its newest capture before that is \(f.string(from: last)))" }
            return s + ". Recording may have been off, paused, locked or asleep, so the answer cannot be in the history."
        case .appNotCaptured:
            return "Retrace captured \(framesInWindow.map { framesCapped ? "at least \($0)" : "\($0)" } ?? "some") frames between \(span), but none while the named app was in front, so there is nothing from it to read."
        case .indexBacklog:
            return "\(backlogFrames ?? 0) of \(sampledFrames ?? 0) sampled frames between \(span) are not text-indexed yet, so the answer may exist but cannot be searched until indexing catches up."
        case .matchedWithoutPassage:
            return "Some frames matched in the search index, but their stored text did not contain the question's words (the text may be redacted or replaced), so there is no passage to quote."
        case .noMatch:
            let tiers = tierCount.map { "\($0) progressively looser" } ?? "progressively looser"
            return "Capture and indexing look healthy for \(span) and \(tiers) searches (strict match down to any-word match) found no matching text, so it is probably not in the captured history."
        }
    }

    /// Metadata for `MetricType.aiSearchEmptyDiagnosis`: counts and a closed-enum cause, never question or screen text.
    public func metricMetadata() -> String {
        var obj: [String: Any] = ["cause": cause.rawValue, "timedOut": timedOut, "appScoped": appScoped]
        if let framesInWindow { obj["framesInWindow"] = framesInWindow }
        if let backlogFrames { obj["backlog"] = backlogFrames }
        if let deepestTier { obj["relaxationTier"] = deepestTier }
        if let tierCount { obj["tierCount"] = tierCount }
        if let appSeenInWindow { obj["appSeen"] = appSeenInWindow }
        return Self.json(obj)
    }

    static func json(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let s = String(data: data, encoding: .utf8) else { return "{}" }
        return s
    }
}

/// A metric the caller should record for a finished retrieval (`name` is a `DailyMetricsQueries.MetricType` raw value).
public struct AIRetrievalMetricEvent: Sendable, Equatable {
    public let name: String
    public let metadata: String
}

extension AIEvidencePack {
    /// Timeout / diagnosis metrics for this retrieval, ready for `recordMetricEvent`. Empty when there is nothing to report.
    public var metricEvents: [AIRetrievalMetricEvent] {
        var events: [AIRetrievalMetricEvent] = []
        if health.isDegraded {
            let kind = health.timedOutQueries > 0 ? "query" : "budget"
            events.append(AIRetrievalMetricEvent(
                name: "ai_search_timeout",
                metadata: AIEmptyResultDiagnosis.json([
                    "kind": kind,
                    "timedOutQueries": health.timedOutQueries,
                    "skippedQueries": health.skippedQueries,
                    "budgetMs": health.totalBudgetMs,
                    "queryDeadlineMs": health.queryTimeoutMs,
                    "ms": Int(timingsMs["total"] ?? 0)
                ])
            ))
        }
        if let diagnosis {
            events.append(AIRetrievalMetricEvent(name: "ai_search_empty_diagnosis", metadata: diagnosis.metricMetadata()))
        }
        return events
    }
}
