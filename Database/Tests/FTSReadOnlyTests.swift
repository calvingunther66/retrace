import XCTest
import Foundation
import Shared
@testable import Database

// ╔══════════════════════════════════════════════════════════════════════════════╗
// ║                       FTS READ-ONLY ACCESS TESTS                             ║
// ║                                                                              ║
// ║  Search-only callers (the CLI on a snapshot) open FTSManager read-only:      ║
// ║  no SQLITE_OPEN_CREATE, so a wrong path fails instead of silently creating   ║
// ║  an empty database, and write maintenance is refused with a clear error.     ║
// ╚══════════════════════════════════════════════════════════════════════════════╝

final class FTSReadOnlyTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetraceFTSReadOnlyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testReadOnlyOpenOfMissingFileFailsAndDoesNotCreateIt() async {
        let path = root.appendingPathComponent("missing.sqlite").path
        let fts = FTSManager(databasePath: path, accessMode: .readOnly)

        do {
            try await fts.initialize()
            XCTFail("opening a missing database read-only must fail")
        } catch let error as DatabaseError {
            guard case .connectionFailed = error else { return XCTFail("unexpected error \(error)") }
        } catch {
            XCTFail("unexpected error \(error)")
        }

        for suffix in ["", "-wal", "-shm", "-journal"] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path + suffix), "read-only open created \(path + suffix)")
        }
    }

    func testDefaultAccessModeStillCreatesMissingFile() async throws {
        // Existing read-write callers (ServiceContainer) must be unaffected by the new option.
        let path = root.appendingPathComponent("created-by-default.sqlite").path
        let fts = FTSManager(databasePath: path)
        try await fts.initialize()
        try await fts.close()
        XCTAssertTrue(FileManager.default.fileExists(atPath: path))
    }

    func testReadOnlyManagerSearchesRealIndexAndRefusesMaintenanceWrites() async throws {
        let path = root.appendingPathComponent("retrace.sqlite").path
        let database = DatabaseManager(databasePath: path, storageRootPath: root.path, safety: .inert)
        try await database.initialize()

        let now = Date()
        let videoID = try await database.insertVideoSegment(VideoSegment(
            id: VideoSegmentID(value: 0), startTime: now, endTime: now.addingTimeInterval(60),
            frameCount: 1, fileSizeBytes: 1024, relativePath: "segments/ro.mp4",
            width: 1920, height: 1080, source: .native
        ))
        let segmentID = try await database.insertSegment(
            bundleID: "com.apple.Safari", startDate: now, endDate: now.addingTimeInterval(30),
            windowName: "Docs", browserUrl: nil, type: 0
        )
        let frameID = FrameID(value: try await database.insertFrame(FrameReference(
            id: FrameID(value: 0), timestamp: now, segmentID: AppSegmentID(value: segmentID),
            videoID: VideoSegmentID(value: videoID), frameIndexInSegment: 0,
            metadata: FrameMetadata(appName: "Safari", windowName: "Docs")
        )))
        _ = try await database.insertDocument(IndexedDocument(
            id: 0, frameID: frameID, timestamp: now,
            content: "quarterly zeppelin forecast", appName: "Safari", windowName: "Docs"
        ))

        let fts = FTSManager(databasePath: path, accessMode: .readOnly)
        try await fts.initialize()

        let matches = try await fts.search(query: "zeppelin", limit: 10, offset: 0)
        XCTAssertEqual(matches.count, 1)
        XCTAssertEqual(matches.first?.frameID, frameID)

        do {
            try await fts.rebuildIndex()
            XCTFail("rebuild must be refused on a read-only handle")
        } catch let error as DatabaseError {
            guard case .queryFailed(_, let underlying) = error else { return XCTFail("unexpected \(error)") }
            XCTAssertTrue(underlying.contains("read-only"), underlying)
        }
        do {
            try await fts.optimizeIndex()
            XCTFail("optimize must be refused on a read-only handle")
        } catch is DatabaseError {}

        try await fts.close()
        try await database.close()
    }
}
