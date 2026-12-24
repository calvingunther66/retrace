import XCTest
import Foundation
import Shared
@testable import Processing

/// Vision refuses images of 2 pixels or less on a side; such frames used to fail OCR forever.
final class TinyFrameOCRTests: XCTestCase {

    func testTwoByTwoFrameYieldsNoTextInsteadOfFailing() async throws {
        let manager = ProcessingManager()
        let frame = CapturedFrame(
            timestamp: Date(),
            imageData: Data(count: 2 * 2 * 4),
            width: 2,
            height: 2,
            bytesPerRow: 8,
            metadata: FrameMetadata(appBundleID: nil, appName: nil, windowName: nil, browserURL: nil)
        )

        let text = try await manager.extractText(from: frame)

        XCTAssertTrue(text.regions.isEmpty)
        XCTAssertTrue(text.chromeRegions.isEmpty)
    }
}
