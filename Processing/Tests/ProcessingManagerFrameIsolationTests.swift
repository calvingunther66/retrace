import AppKit
import CoreText
import XCTest
import Shared
@testable import Processing

/// Runs real Vision OCR through `ProcessingManager` from two concurrent loops, the way two
/// `FrameProcessingQueue` workers do. The manager reuses text cached from the previous frame, so
/// a frame that starts while another is still in Vision must not pick up that frame's words.
final class ProcessingManagerFrameIsolationTests: XCTestCase {
    private static let leftWords = ["Harbor", "Meadow", "Window", "Copper"]
    private static let rightWords = ["Planet", "Garden", "Silver", "Rocket"]
    /// Accessibility text comes from whatever app is frontmost, not from the frame. The app turns
    /// it off for the same reason.
    private static let config = ProcessingConfig(accessibilityEnabled: false)

    func testConcurrentExtractionsNeverReturnAnotherFramesText() async throws {
        let manager = ProcessingManager(config: Self.config)
        // The two loops walk the same screens in different orders. Most steps change only one
        // half, so the manager re-reads that half and takes the other half from its cache.
        let firstLoop = (0..<24).map { (left: ($0 / 2) % 4, right: (($0 + 1) / 2) % 4) }
        let secondLoop = (0..<24).map { (left: (($0 + 1) / 2 + 2) % 4, right: ($0 / 2 + 2) % 4) }

        async let firstReads = Self.readWords(steps: firstLoop, manager: manager)
        async let secondReads = Self.readWords(steps: secondLoop, manager: manager)
        let reads: [Read] = try await firstReads + secondReads

        // Vision may misread a word now and then; only another frame's word is a leak.
        let leaks = reads.filter { !$0.found.isSubset(of: $0.shown) }
        XCTAssertTrue(leaks.isEmpty, "\(leaks)")
        let seen = reads.reduce(into: Set<String>()) { $0.formUnion($1.found) }
        XCTAssertEqual(seen, Set(Self.leftWords + Self.rightWords), "OCR must have read every test word")
    }

    func testClearingTheCacheDuringExtractionsKeepsResultsIntact() async throws {
        let manager = ProcessingManager(config: Self.config)
        let frame = try Self.makeFrame(left: "Harbor", right: "Planet")
        async let first = manager.extractText(from: frame)
        async let cleared: Void = manager.invalidateTileCache()
        async let second = manager.extractText(from: frame)
        let texts = try await [first.fullText, second.fullText]
        await cleared
        await manager.setRegionBasedOCR(enabled: false)
        let withoutCache = try await manager.extractText(from: frame).fullText

        for text in texts + [withoutCache] {
            XCTAssertTrue(text.contains("Harbor") && text.contains("Planet"), text)
        }
    }

    private struct Read: Sendable {
        let shown: Set<String>
        let found: Set<String>
    }

    private static func readWords(
        steps: [(left: Int, right: Int)],
        manager: ProcessingManager
    ) async throws -> [Read] {
        var reads: [Read] = []
        for step in steps {
            let left = leftWords[step.left], right = rightWords[step.right]
            let text = try await manager.extractText(from: makeFrame(left: left, right: right)).fullText
            let found = (leftWords + rightWords).filter { text.contains($0) }
            reads.append(Read(shown: [left, right], found: Set(found)))
        }
        return reads
    }

    private static func makeFrame(left: String, right: String) throws -> CapturedFrame {
        let width = 1280, height = 600, bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        try pixels.withUnsafeMutableBytes { raw in
            let context = try XCTUnwrap(CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            // Each word stays clear of the 128 px tile edges the manager re-reads by.
            for (x, word) in [(20, left), (780, right)] {
                let line = NSAttributedString(string: word, attributes: [
                    .font: NSFont.systemFont(ofSize: 48),
                    .foregroundColor: NSColor.black
                ])
                context.textPosition = CGPoint(x: x, y: 300)
                CTLineDraw(CTLineCreateWithAttributedString(line), context)
            }
        }
        return CapturedFrame(
            imageData: pixels,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            metadata: FrameMetadata(appBundleID: "com.example.editor")
        )
    }
}
