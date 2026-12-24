import Foundation
import CoreGraphics
import Shared

/// Blanks line-number gutters (code editors, terminals, diff views, spreadsheets' row
/// headers) out of OCR regions before they are joined into the FTS text.
///
/// Why this works on regions and not on the final full-text string: node text is not
/// stored separately. A node is `SUBSTR(c0 || c1, textOffset + 1, textLength)` into the
/// indexed text, and `FrameProcessingQueue` computes those offsets from
/// `region.text.count + 1` over `ExtractedText.regions`. The invariant
/// `fullText == regions.map(\.text).joined(separator: " ")` must therefore hold, and
/// any edit applied to `fullText` alone would shift every node after it. This filter
/// keeps the region count and every region's character count unchanged (digits become
/// spaces), so offsets, node ordering and bounding boxes are untouched; only the
/// indexed/searchable characters of the gutter disappear.
///
/// Detection is geometric, never "this looks like a number": a lone `42` or a `2024`
/// elsewhere on screen stays searchable. A region is only blanked when it belongs to a
/// vertical column of at least `minimumColumnLength` numeric-only regions that share a
/// left or right edge and count up by 1...`maximumStep` going down the screen with
/// roughly even spacing. Columns of prices, quantities or IDs do not count up in
/// near-unit steps, so they are left alone.
enum GutterNoiseFilter {
    /// Fewest consecutive line numbers that make a gutter. Two numbers in a column is
    /// far too common in ordinary UI (page 1 of 2, step 1 / step 2).
    static let minimumColumnLength = 4
    /// Largest jump between neighbouring gutter numbers. Allows folded or wrapped lines
    /// and a line the OCR missed, but not a column of arbitrary values.
    static let maximumStep = 3
    /// Longest numeric token treated as a line number (files with >99,999 lines are not
    /// realistic on screen).
    static let maximumDigits = 5

    /// Returns `regions` with gutter digits replaced by spaces. Region count, order,
    /// bounds and per-region character counts are preserved.
    static func blankingGutterNoise(in regions: [TextRegion]) -> [TextRegion] {
        guard regions.count >= minimumColumnLength else { return regions }

        var blanked: Set<Int> = []

        // (a) Gutters OCR'd as one multi-line region ("12\n13\n14\n15").
        for (index, region) in regions.enumerated() where isNumericOnlyBlock(region.text) {
            blanked.insert(index)
        }

        // (b) Gutters OCR'd as one region per number: find aligned, counting-up columns.
        let candidates: [Candidate] = regions.enumerated().compactMap { index, region in
            guard !blanked.contains(index),
                  let value = lineNumberValue(of: region.text),
                  region.bounds.height > 0 else { return nil }
            return Candidate(index: index, value: value, bounds: region.bounds)
        }
        if candidates.count >= minimumColumnLength {
            for edge in [Edge.leading, Edge.trailing] {
                for column in alignedColumns(of: candidates, edge: edge) {
                    for run in countingRuns(in: column) {
                        blanked.formUnion(run.map(\.index))
                    }
                }
            }
        }

        guard !blanked.isEmpty else { return regions }

        return regions.enumerated().map { index, region in
            guard blanked.contains(index) else { return region }
            return TextRegion(
                id: region.databaseID,
                frameID: region.frameID,
                text: blankedPreservingNewlines(region.text),
                bounds: region.bounds,
                confidence: region.confidence,
                createdAt: region.createdAt
            )
        }
    }

    // MARK: - Detection

    private struct Candidate {
        let index: Int
        let value: Int
        let bounds: CGRect
    }

    private enum Edge {
        case leading
        case trailing

        func position(of rect: CGRect) -> CGFloat {
            switch self {
            case .leading: return rect.minX
            case .trailing: return rect.maxX
            }
        }
    }

    /// `12`, `12:`, `12.`, `12|`, `12)` -> 12. Anything else (words, mixed tokens,
    /// currency, decimals, dates) is not a line number.
    private static func lineNumberValue(of text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var digits = Substring(trimmed)
        if let last = digits.last, ":.|)".contains(last) {
            digits = digits.dropLast()
        }
        guard !digits.isEmpty,
              digits.count <= maximumDigits,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int(digits)
    }

    /// A single region whose every line is a counting-up line number (>= minimum lines).
    private static func isNumericOnlyBlock(_ text: String) -> Bool {
        guard text.contains(where: \.isNewline) else { return false }
        let lines = text.split(whereSeparator: \.isNewline)
        guard lines.count >= minimumColumnLength else { return false }
        var previous: Int?
        var stepsOfOne = 0
        for line in lines {
            guard let value = lineNumberValue(of: String(line)) else { return false }
            if let previous {
                let step = value - previous
                guard (1...maximumStep).contains(step) else { return false }
                if step == 1 { stepsOfOne += 1 }
            }
            previous = value
        }
        return stepsOfOne * 2 >= lines.count - 1
    }

    /// Groups candidates whose chosen edge lies within a tolerance of its neighbour's,
    /// walking in edge order. Tolerance scales with text height so it holds at any
    /// capture resolution.
    private static func alignedColumns(of candidates: [Candidate], edge: Edge) -> [[Candidate]] {
        let sorted = candidates.sorted { edge.position(of: $0.bounds) < edge.position(of: $1.bounds) }
        var columns: [[Candidate]] = []
        var current: [Candidate] = []
        for candidate in sorted {
            if let last = current.last {
                let tolerance = max(3, 0.6 * min(last.bounds.height, candidate.bounds.height))
                let gap = abs(edge.position(of: candidate.bounds) - edge.position(of: last.bounds))
                if gap > tolerance {
                    columns.append(current)
                    current = []
                }
            }
            current.append(candidate)
        }
        if !current.isEmpty { columns.append(current) }
        return columns.filter { $0.count >= minimumColumnLength }
    }

    /// Splits a column (top to bottom) into runs whose values count up in near-unit
    /// steps with even vertical spacing; returns runs of at least the minimum length.
    private static func countingRuns(in column: [Candidate]) -> [[Candidate]] {
        let ordered = column.sorted { $0.bounds.minY < $1.bounds.minY }
        var runs: [[Candidate]] = []
        var run: [Candidate] = []

        func flush() {
            if run.count >= minimumColumnLength, isEvenlySpaced(run), mostlyUnitSteps(run) {
                runs.append(run)
            }
            run = []
        }

        for candidate in ordered {
            if let last = run.last {
                let step = candidate.value - last.value
                if !(1...maximumStep).contains(step) {
                    flush()
                }
            }
            run.append(candidate)
        }
        flush()
        return runs
    }

    private static func mostlyUnitSteps(_ run: [Candidate]) -> Bool {
        var unit = 0
        for pair in zip(run, run.dropFirst()) where pair.1.value - pair.0.value == 1 {
            unit += 1
        }
        return unit * 2 >= run.count - 1
    }

    /// Line numbers sit one text line apart. Reject columns whose row pitch varies by
    /// more than 2x (e.g. numbers scattered through a form). Skipped values (step > 1)
    /// legitimately span several rows, so compare the per-step pitch, not the raw distance.
    private static func isEvenlySpaced(_ run: [Candidate]) -> Bool {
        let perStep: [CGFloat] = zip(run, run.dropFirst()).map { previous, next in
            (next.bounds.minY - previous.bounds.minY) / CGFloat(max(1, next.value - previous.value))
        }
        guard let minPerStep = perStep.min(), let maxPerStep = perStep.max(), minPerStep > 0 else {
            return false
        }
        return maxPerStep <= 2 * minPerStep
    }

    private static func blankedPreservingNewlines(_ text: String) -> String {
        String(text.map { $0.isNewline ? $0 : " " })
    }
}
