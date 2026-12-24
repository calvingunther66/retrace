import XCTest
import Foundation
import CoreGraphics
import Shared
import Database
@testable import Processing

private actor BacklogNoopSearch: SearchProtocol {
    func initialize(config: SearchConfig) async throws {}
    func search(query: SearchQuery) async throws -> SearchResults {
        SearchResults(query: query, results: [], searchTimeMs: 0)
    }
    func search(text: String, limit: Int) async throws -> SearchResults {
        SearchResults(query: SearchQuery(text: text, limit: limit), results: [], searchTimeMs: 0)
    }
    func getSuggestions(prefix: String, limit: Int) async throws -> [String] { [] }
    func index(text: ExtractedText, segmentId: Int64, frameId: Int64) async throws -> Int64 { 0 }
    func removeFromIndex(frameID: FrameID) async throws {}
    func rebuildIndex() async throws {}
    func getStatistics() async -> SearchStatistics {
        SearchStatistics(totalDocuments: 0, totalSearches: 0, averageSearchTimeMs: 0)
    }
}

/// A finalized video that is on disk but has lost the requested frame: every read fails the same way.
private actor UnreadableFrameStorage: StorageProtocol {
    private(set) var readCount = 0
    private let root: URL

    init(root: URL) {
        self.root = root
    }

    func initialize(config: StorageConfig) async throws {}
    func createSegmentWriter() async throws -> SegmentWriter { throw CancellationError() }

    func readFrame(segmentID: VideoSegmentID, frameIndex: Int) async throws -> Data {
        readCount += 1
        throw StorageError.fileReadFailed(path: segmentID.stringValue, underlying: "Timestamp mismatch")
    }

    func getSegmentPath(id: VideoSegmentID) async throws -> URL { root.appendingPathComponent(id.stringValue) }
    func deleteSegment(id: VideoSegmentID) async throws {}
    func segmentExists(id: VideoSegmentID) async throws -> Bool { true }
    func countFramesInSegment(id: VideoSegmentID) async throws -> Int { 0 }
    func readFrameFromWAL(segmentID: VideoSegmentID, frameID: Int64, fallbackFrameIndex: Int) async throws -> CapturedFrame? { nil }
    func applySegmentRewrite(segmentID: VideoSegmentID, plan: SegmentRewritePlan, secret: String?) async throws {}
    func recoverInterruptedSegmentRewrites() async throws -> [SegmentRewriteRecoveryAction] { [] }
    func finishInterruptedSegmentRewriteRecovery(segmentID: VideoSegmentID) async throws {}
    func isVideoValid(id: VideoSegmentID) async throws -> Bool { true }
    func getTotalStorageUsed(includeRewind: Bool) async throws -> Int64 { 0 }
    func getStorageUsedForDateRange(from startDate: Date, to endDate: Date) async throws -> Int64 { 0 }
    func getAvailableDiskSpace() async throws -> Int64 { 0 }
    func cleanupOldSegments(olderThan date: Date) async throws -> [VideoSegmentID] { [] }
    func getStorageDirectory() -> URL { root }
}

final class FailedBacklogRetryPolicyTests: XCTestCase {

    private func makePolicy() -> FailedBacklogRetryPolicy {
        FailedBacklogRetryPolicy(maxAttemptsPerFrame: 2, activeCooldown: 5, exhaustedCooldown: 600)
    }

    func testEachFrameIsClaimedAtMostMaxTimes() {
        var policy = makePolicy()
        XCTAssertEqual(policy.claim(from: [1, 2]), [1, 2])
        XCTAssertEqual(policy.claim(from: [1, 2, 3]), [1, 2, 3])
        XCTAssertEqual(policy.claim(from: [1, 2, 3]), [3])
        XCTAssertEqual(policy.claim(from: [1, 2, 3]), [])
    }

    func testBacksOffOnlyAfterARotationThatFoundNothing() {
        var policy = makePolicy()
        _ = policy.claim(from: [1])
        policy.completeRotation()
        XCTAssertEqual(policy.cooldown, 5)
        _ = policy.claim(from: [1])
        policy.completeRotation()
        XCTAssertEqual(policy.cooldown, 5)
        _ = policy.claim(from: [1])
        policy.completeRotation()
        XCTAssertEqual(policy.cooldown, 600)

        // A newly failed frame brings the cadence back.
        XCTAssertEqual(policy.claim(from: [1, 2]), [2])
        XCTAssertEqual(policy.cooldown, 5)
    }

    func testResetGivesEveryFrameAFreshBudget() {
        var policy = makePolicy()
        _ = policy.claim(from: [1])
        _ = policy.claim(from: [1])
        policy.completeRotation()
        policy.completeRotation()
        policy.reset()

        XCTAssertEqual(policy.cooldown, 5)
        XCTAssertEqual(policy.claim(from: [1]), [1])
    }
}

/// The real queue against a real in-memory database.
final class FailedBacklogRetryBoundTests: XCTestCase {
    private var database: DatabaseManager!
    private var queue: FrameProcessingQueue!
    private var storage: UnreadableFrameStorage!
    private var root: URL!

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("backlog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: "file:memdb_backlog_\(UUID().uuidString)?mode=memory&cache=private")
        try await database.initialize()
        storage = UnreadableFrameStorage(root: root)
        queue = FrameProcessingQueue(
            database: database,
            storage: storage,
            processing: ProcessingManager(),
            search: BacklogNoopSearch(),
            config: ProcessingQueueConfig(
                workerCount: 1,
                failedBacklogMaxAttempts: 2,
                failedBacklogCooldownSeconds: 0.05,
                failedBacklogExhaustedCooldownSeconds: 0.2
            )
        )
    }

    override func tearDown() async throws {
        await queue.stopWorkers()
        try? await Task.sleep(for: .milliseconds(300), clock: .continuous)
        try await database.close()
        try? FileManager.default.removeItem(at: root)
    }

    func testPermanentlyUnreadableFrameStopsBeingRequeued() async throws {
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let videoPath = "1700000000000"
        try Data([0]).write(to: root.appendingPathComponent(videoPath))
        let videoID = try await database.insertVideoSegment(
            VideoSegment(
                id: VideoSegmentID(value: 0), startTime: timestamp, endTime: timestamp.addingTimeInterval(10),
                frameCount: 1, fileSizeBytes: 1, relativePath: videoPath, width: 100, height: 100, source: .native
            )
        )
        try await database.markVideoFinalized(id: videoID, frameCount: 1, fileSize: 1)
        let segmentID = try await database.insertSegment(
            bundleID: "com.apple.Safari", startDate: timestamp, endDate: timestamp.addingTimeInterval(10),
            windowName: "Example", browserUrl: nil, type: 0
        )
        let frameID = try await database.insertFrame(
            FrameReference(
                id: FrameID(value: 0), timestamp: timestamp, segmentID: AppSegmentID(value: segmentID),
                videoID: VideoSegmentID(value: videoID), frameIndexInSegment: 1,
                metadata: FrameMetadata(appBundleID: "com.apple.Safari", appName: "Safari", browserURL: nil, displayID: 1),
                source: .native
            )
        )
        try await database.updateFrameProcessingStatus(frameID: frameID, status: FrameProcessingStatus.failed.rawValue)

        await queue.startWorkers()

        // Two backlog attempts, one read each. Before the cap this grew for as long as the queue ran.
        for _ in 0..<100 {
            if await storage.readCount >= 2 { break }
            try await Task.sleep(for: .milliseconds(50), clock: .continuous)
        }
        try await Task.sleep(for: .seconds(1), clock: .continuous)

        let reads = await storage.readCount
        XCTAssertEqual(reads, 2)
        let statuses = try await database.getFrameProcessingStatuses(frameIDs: [frameID])
        XCTAssertEqual(statuses[frameID], FrameProcessingStatus.failed.rawValue)
    }
}
