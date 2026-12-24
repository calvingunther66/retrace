import XCTest
import CoreGraphics
import Shared
@testable import Processing

/// Layout fixtures mirror what Vision returns for a code editor: one observation per
/// gutter number (right-aligned) plus one observation per code line, in pixel space with
/// Y growing downward.
final class GutterNoiseFilterTests: XCTestCase {
    private let frameID = FrameID(value: 7)

    private func region(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat = 40, height: CGFloat = 16) -> TextRegion {
        TextRegion(frameID: frameID, text: text, bounds: CGRect(x: x, y: y, width: width, height: height), confidence: 0.9)
    }

    private func joined(_ regions: [TextRegion]) -> String {
        regions.map(\.text).joined(separator: " ")
    }

    func testBlanksEditorLineNumberGutterAndKeepsCode() {
        let code = [
            "func flushPending() async {",
            "    guard !pending.isEmpty else { return }",
            "    let token = try await readToken()",
            "    await uploader.send(token, count: 3)",
            "    pending.removeAll()",
            "}"
        ]
        var regions: [TextRegion] = []
        for (offset, line) in code.enumerated() {
            let y = 200 + CGFloat(offset) * 20
            // Right-aligned gutter: 2- and 3-digit numbers share a right edge at x=60.
            let number = String(98 + offset)
            let width: CGFloat = number.count == 3 ? 30 : 20
            regions.append(region(number, x: 60 - width, y: y, width: width))
            regions.append(region(line, x: 80, y: y, width: 420))
        }

        let result = GutterNoiseFilter.blankingGutterNoise(in: regions)

        XCTAssertEqual(result.count, regions.count)
        XCTAssertEqual(result.map(\.text.count), regions.map(\.text.count), "offsets depend on per-region lengths")
        XCTAssertEqual(result.map(\.bounds), regions.map(\.bounds))
        let indexed = joined(result)
        for number in 98..<104 {
            XCTAssertFalse(indexed.contains(String(number)), "gutter \(number) should be blanked")
        }
        for line in code {
            XCTAssertTrue(indexed.contains(line), "code line must survive: \(line)")
        }
        // The invariant FrameProcessingQueue relies on for node offsets.
        XCTAssertEqual(joined(result).count, joined(regions).count)
    }

    func testBlanksLeftAlignedTerminalGutterWithTrailingPunctuation() {
        let regions = [
            region("41:", x: 10, y: 100, width: 24),
            region("42:", x: 10, y: 118, width: 24),
            region("43:", x: 10, y: 136, width: 24),
            region("44:", x: 10, y: 154, width: 24),
            region("error: cannot find 'Foo' in scope", x: 50, y: 118, width: 300)
        ]
        let result = GutterNoiseFilter.blankingGutterNoise(in: regions)
        XCTAssertEqual(result.prefix(4).map { $0.text.trimmingCharacters(in: .whitespaces) }, ["", "", "", ""])
        XCTAssertEqual(result[4].text, "error: cannot find 'Foo' in scope")
    }

    func testBlanksGutterThatVisionMergedIntoOneMultilineRegion() {
        let gutter = region("201\n202\n203\n204\n205", x: 10, y: 100, width: 30, height: 100)
        let code = region("let x = 1", x: 60, y: 100, width: 200)
        let result = GutterNoiseFilter.blankingGutterNoise(in: [gutter, code])
        XCTAssertEqual(result[0].text.count, gutter.text.count)
        XCTAssertTrue(result[0].text.filter { !$0.isNewline }.allSatisfy { $0 == " " })
        XCTAssertEqual(result[0].text.filter(\.isNewline).count, 4)
        XCTAssertEqual(result[1].text, "let x = 1")
    }

    func testLeavesColumnOfPricesAndQuantitiesAlone() {
        // Aligned numeric column, but not counting up in unit steps.
        let prices = ["10", "20", "30", "40", "50"]
        var regions = prices.enumerated().map { region($1, x: 300, y: 100 + CGFloat($0) * 20) }
        regions.append(region("Subtotal", x: 100, y: 100, width: 120))
        let result = GutterNoiseFilter.blankingGutterNoise(in: regions)
        XCTAssertEqual(result.map(\.text), regions.map(\.text))
    }

    func testLeavesShortColumnsAndStrayNumbersAlone() {
        let regions = [
            region("1", x: 20, y: 40),
            region("2", x: 20, y: 60),
            region("3", x: 20, y: 80),       // only three in the column
            region("2024", x: 400, y: 300),  // lone year
            region("Page 3 of 12", x: 200, y: 500, width: 120),
            region("v1.2.3", x: 20, y: 120)
        ]
        let result = GutterNoiseFilter.blankingGutterNoise(in: regions)
        XCTAssertEqual(result.map(\.text), regions.map(\.text))
    }

    func testLeavesNumbersThatDoNotShareAnEdge() {
        // Counting 1...5 but scattered across the screen (e.g. badges): not a gutter.
        let positions: [(CGFloat, CGFloat)] = [(20, 40), (300, 90), (90, 170), (500, 260), (210, 400)]
        let regions = positions.enumerated().map { region(String($0 + 1), x: $1.0, y: $1.1, width: 12) }
        let result = GutterNoiseFilter.blankingGutterNoise(in: regions)
        XCTAssertEqual(result.map(\.text), regions.map(\.text))
    }
}
