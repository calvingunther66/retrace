import XCTest
import Foundation
@testable import Shared

/// `LogFile` against real files in a temp directory (never the live log).
final class LogFileTests: XCTestCase {

    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("retrace.log") }

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("logfile-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testReadSeesQueuedWritesInOrder() {
        let log = LogFile(fileURL: url)
        for index in 0..<500 { log.append("line \(index)") }

        XCTAssertEqual(log.readLastLines(count: 3), ["line 497", "line 498", "line 499"])
    }

    /// A chunk smaller than a line forces the backwards read to stitch lines, including
    /// multi-byte characters split across a chunk boundary.
    func testTailReadStitchesLinesAcrossChunkBoundaries() {
        let log = LogFile(fileURL: url, tailChunkSize: 5)
        let lines = (0..<40).map { "⚠️ entry \($0) — ümlaut" }
        lines.forEach { log.append($0) }

        XCTAssertEqual(log.readLastLines(count: 4), Array(lines.suffix(4)))
        XCTAssertEqual(log.readLastLines(count: 40), lines)
        XCTAssertEqual(log.readLastLines(count: 1_000), lines)
        XCTAssertEqual(log.readLastLines(count: 0), [])
    }

    func testAppendKeepsExistingContent() {
        LogFile(fileURL: url).append("before restart", durably: true)
        let log = LogFile(fileURL: url)
        log.append("after restart")

        XCTAssertEqual(log.readLastLines(count: 10), ["before restart", "after restart"])
    }

    func testDurableAppendIsOnDiskWhenItReturns() throws {
        let log = LogFile(fileURL: url)
        log.append("queued")
        log.append("critical", durably: true)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "queued\ncritical\n")
    }

    func testRotatesOncePastTheSizeLimit() throws {
        let log = LogFile(fileURL: url, maxFileSize: 64)
        for index in 0..<20 { log.append("rotation line \(index)") }
        log.flush()

        let old = directory.appendingPathComponent("retrace.old.log")
        XCTAssertTrue(FileManager.default.fileExists(atPath: old.path))
        XCTAssertLessThan(try Data(contentsOf: url).count, 128)
        XCTAssertEqual(log.readLastLines(count: 1), ["rotation line 19"])
    }

    func testAppendDoesNotWaitForTheDisk() {
        let log = LogFile(fileURL: url)
        let line = String(repeating: "x", count: 1_000_000)
        let start = Date()
        for _ in 0..<50 { log.append(line) }
        let enqueueSeconds = Date().timeIntervalSince(start)
        log.flush()

        XCTAssertLessThan(enqueueSeconds, 0.5, "50 MB of appends must be queued, not written inline")
    }
}
