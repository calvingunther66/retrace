import CoreGraphics
import Foundation

/// Identifies one on-screen browser window, as reported by CGWindowList.
struct BrowserWindowTarget: Sendable, Equatable {
    let title: String?
    let bounds: CGRect?
}

/// Matches a CGWindowList window to one of the owning app's Accessibility windows.
///
/// CGWindowList and Accessibility share no public window identifier, so a match needs title and
/// frame evidence. Anything less than a single unambiguous window is reported as `.ambiguous`:
/// callers must not attribute a URL from it, but redaction still checks every window it could be.
enum BrowserWindowMatcher {
    struct Candidate: Equatable {
        let title: String?
        let bounds: CGRect?
    }

    enum Match: Equatable {
        case unique(Int)
        /// Indices of the windows the target could be. Empty only when there are no candidates.
        case ambiguous([Int])
    }

    private static let boundsTolerance: CGFloat = 2

    static func match(_ target: BrowserWindowTarget, in candidates: [Candidate]) -> Match {
        let requestedTitle = canonicalTitle(target.title)
        let titleMatches = candidates.indices.filter {
            requestedTitle != nil && canonicalTitle(candidates[$0].title) == requestedTitle
        }
        let boundsMatches = candidates.indices.filter {
            boundsMatch(candidates[$0].bounds, target.bounds)
        }
        let matchesBoth = titleMatches.filter(boundsMatches.contains)

        if matchesBoth.count == 1 { return .unique(matchesBoth[0]) }
        if matchesBoth.count > 1 { return .ambiguous(matchesBoth) }

        // No window sits at the target's frame (it is moving, or a frame is unreadable).
        if titleMatches.count == 1, boundsMatches.isEmpty { return .unique(titleMatches[0]) }

        // The title changed between the two reads. Trust the frame only if every frame is known;
        // otherwise the real window could be the one whose frame could not be read.
        if titleMatches.isEmpty, boundsMatches.count == 1,
           candidates.allSatisfy({ $0.bounds != nil }) {
            return .unique(boundsMatches[0])
        }

        let plausible = candidates.indices.filter {
            titleMatches.contains($0) || boundsMatches.contains($0)
        }
        return .ambiguous(plausible.isEmpty ? Array(candidates.indices) : plausible)
    }

    /// Lowercased page title without the browser name, profile and tab-state text that browsers
    /// append to the Accessibility title but not always to the CGWindowList title.
    static func canonicalTitle(_ title: String?) -> String? {
        strippingBrowserDecorations(title)?.lowercased()
    }

    static func strippingBrowserDecorations(_ title: String?) -> String? {
        guard var result = normalizedTitle(title) else { return nil }
        for pattern in decorationPatterns {
            let stripped = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: [.regularExpression, .caseInsensitive]
            )
            if !stripped.isEmpty { result = stripped }
        }
        return result
    }

    static func normalizedTitle(_ title: String?) -> String? {
        // Microsoft Edge puts a zero-width space inside its own name.
        let collapsed = (title ?? "")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.isEmpty ? nil : collapsed
    }

    private static let decorationPatterns = [
        #" [-–—] (?:google chrome(?: canary)?|safari|microsoft edge|brave|arc|vivaldi|opera|chromium|dia|comet|sigmaos)(?: [-–—] .*)?$"#,
        #" [-–—] (?:audio playing|audio muted|high memory usage|camera recording|microphone recording|camera and microphone recording|tab content shared|incognito)(?: [-–—] .*)?$"#,
    ]

    private static func boundsMatch(_ lhs: CGRect?, _ rhs: CGRect?) -> Bool {
        guard let lhs, let rhs else { return false }
        return abs(lhs.minX - rhs.minX) <= boundsTolerance &&
            abs(lhs.minY - rhs.minY) <= boundsTolerance &&
            abs(lhs.width - rhs.width) <= boundsTolerance &&
            abs(lhs.height - rhs.height) <= boundsTolerance
    }
}
