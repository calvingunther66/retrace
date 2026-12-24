import Foundation
import Shared

/// Post-filter for dense-vector candidates.
///
/// The vector engine knows nothing about `SearchFilters`: `searchNearest` ranks every vector in the
/// index. FTS candidates are filtered in SQL (`FTSManager`), so a vector candidate that enters the
/// result set on its own (vector-only entry) must pass the same app / date / window / URL criteria
/// here or it would leak frames the user filtered out.
///
/// Semantics mirror `FTSManager`'s filter SQL so a frame is admitted by exactly the criteria that
/// would admit it on the FTS path:
/// - app include: case-insensitive substring of bundle ID OR window name, any of the listed values
/// - app exclude: case-insensitive substring of neither bundle ID nor window name, for every value
/// - window / URL filters: case-insensitive substring
/// - dates: `effectiveDateRanges` (any range matches; bounds inclusive)
///
/// Fail closed: criteria that cannot be evaluated from a `FrameReference` (tags, comment presence,
/// hidden-segment state) cause every candidate to be rejected, never silently admitted. Hidden
/// segments are stored as a tag, so the default `.hide` setting is unevaluable here; callers that
/// want vector-only entry must resolve hidden state elsewhere or pass `.showAll`.
public enum VectorCandidateFilter {

    /// True when every active criterion in `filters` can be checked against a `FrameReference`.
    public static func canEvaluate(_ filters: SearchFilters) -> Bool {
        if filters.hiddenFilter != .showAll { return false }
        if filters.commentFilter != .allFrames { return false }
        if let tags = filters.selectedTagIds, !tags.isEmpty { return false }
        if let tags = filters.excludedTagIds, !tags.isEmpty { return false }
        return true
    }

    /// Whether `frame` passes `filters`. Returns false for any filter set `canEvaluate` rejects.
    public static func admits(_ frame: FrameReference, filters: SearchFilters) -> Bool {
        guard canEvaluate(filters) else { return false }

        // A frame captured under a redaction rule must never surface through a side channel.
        if frame.metadata.redactionReason != nil { return false }

        let ranges = filters.effectiveDateRanges
        if !ranges.isEmpty {
            let inAnyRange = ranges.contains { range in
                (range.start.map { frame.timestamp >= $0 } ?? true)
                    && (range.end.map { frame.timestamp <= $0 } ?? true)
            }
            if !inAnyRange { return false }
        }

        let bundle = frame.metadata.appBundleID ?? ""
        let window = frame.metadata.windowName ?? ""

        if let included = filters.appBundleIDs, !included.isEmpty {
            let matchesAny = included.contains { value in
                contains(bundle, value) || contains(window, value)
            }
            if !matchesAny { return false }
        }

        if let excluded = filters.excludedAppBundleIDs, !excluded.isEmpty {
            let hitsExclusion = excluded.contains { value in
                contains(bundle, value) || contains(window, value)
            }
            if hitsExclusion { return false }
        }

        if let needle = trimmedNonEmpty(filters.windowNameFilter), !contains(window, needle) {
            return false
        }
        if let needle = trimmedNonEmpty(filters.browserUrlFilter),
           !contains(frame.metadata.browserURL ?? "", needle) {
            return false
        }
        return true
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func contains(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return true }
        return haystack.range(of: needle, options: [.caseInsensitive]) != nil
    }
}
