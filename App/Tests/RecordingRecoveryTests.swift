import CoreGraphics
import Database
import Foundation
import ImageIO
import Shared
import SQLCipher
import Storage
import XCTest
@testable import App

/// Drives the production recording loop with real storage, encoding and SQLite in a temporary folder.
/// Failures are real too: SQLite triggers, folder permissions and a cancelled writer.
final class RecordingRecoveryTests: XCTestCase {
    private let autoStartKey = "shouldAutoStartRecording"
    private var root: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var services: ServiceContainer!
    private var coordinator: AppCoordinator!
    private var runs: [(continuation: AsyncStream<CapturedFrame>.Continuation, task: Task<Void, Never>)] = []

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("RecordingRecovery_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defaultsSuite = "io.retrace.tests.recording-recovery.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))

        let config = StorageConfig(storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil, segmentDurationSeconds: 300)
        services = ServiceContainer(
            databasePath: root.appendingPathComponent("test.db").path,
            storageConfig: config,
            storageCrashReportDirectory: root.appendingPathComponent("crash_reports").path
        )
        try await services.database.initialize()
        try await services.storage.initialize(config: config)
        await services.prepareProcessingQueueForTesting()
        coordinator = AppCoordinator(
            services: services,
            recordingDefaults: defaults,
            timelineStillDirectory: root.appendingPathComponent("stills")
        )
    }

    override func tearDown() async throws {
        try? await coordinator.stopPipeline()
        for run in runs {
            run.continuation.finish()
            run.task.cancel()
            await run.task.value
        }
        runs = []
        StorageHealthMonitor.shared.stopMonitoring()
        try? await services.database.close()
        restorePermissionsUnderRoot()
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: defaultsSuite)
        coordinator = nil
        services = nil
    }

    // MARK: - Database failures

    func testFailedFrameInsertLosesOnlyThatFrame() async throws {
        try await execute("""
            CREATE TABLE injected_failure(attempts INTEGER);
            INSERT INTO injected_failure VALUES(0);
            CREATE TRIGGER fail_first_frame BEFORE INSERT ON frame
            WHEN (SELECT attempts FROM injected_failure) = 0
            BEGIN
                UPDATE injected_failure SET attempts = 1;
                SELECT RAISE(FAIL, 'injected frame insert failure');
            END;
            """)
        let start = Date(timeIntervalSince1970: 1_775_300_000)

        await coordinator.runPipeline(frameStream: try stream(of: 3, from: start))

        let frames = try await services.database.getFrames(from: start.addingTimeInterval(-1), to: start.addingTimeInterval(10), limit: 10)
        XCTAssertEqual(frames.map(\.frameIndexInSegment).sorted(), [1, 2])
        XCTAssertEqual(Set(frames.map(\.videoID.value)).count, 1, "The writer must survive the failed insert")
        let videoID = try XCTUnwrap(frames.first).videoID
        let video = try await services.database.getVideoSegment(id: videoID)
        XCTAssertEqual(video?.frameCount, 3)
    }

    func testDeletedFrameDoesNotBlockTheFramesBehindIt() async throws {
        // The first frame disappears right after it is saved, as when the user deletes it.
        try await execute("""
            CREATE TRIGGER delete_first_frame AFTER INSERT ON frame WHEN NEW.videoFrameIndex = 0
            BEGIN DELETE FROM frame WHERE id = NEW.id; END;
            """)

        await coordinator.runPipeline(frameStream: try stream(of: 3, from: Date(timeIntervalSince1970: 1_775_300_000)))

        let queued = try await services.database.getProcessingQueueDepth()
        XCTAssertEqual(queued, 2)
    }

    // MARK: - Storage and encoder failures

    func testStorageOutageKeepsRecordingOnAndSavesTheHeldFrame() async throws {
        let capture = await startRecording()
        capture.yield(try makeFrame())
        try await waitUntil("first frame saved") { await self.coordinator.getStatus().framesProcessed >= 1 }

        let stopNotification = expectation(forNotification: RecordingUnexpectedStopNotification.didStop, object: nil)
        stopNotification.isInverted = true

        try setPermissions(0o555, at: walRoot)
        await coordinator.debugInterruptEncodingPipeline()
        capture.yield(try makeFrame())
        try await waitUntil("retries are running") { self.coordinator.statusHolder.status.errors >= 3 }

        XCTAssertTrue(coordinator.statusHolder.status.isRunning)
        XCTAssertTrue(coordinator.statusHolder.status.isInterrupted)
        XCTAssertTrue(defaults.bool(forKey: autoStartKey))
        let countDuringOutage = try await services.database.getFrameCount()
        XCTAssertEqual(countDuringOutage, 1)

        try setPermissions(0o755, at: walRoot)
        try await waitUntil("held frame saved") { await self.coordinator.getStatus().framesProcessed >= 2 }
        try await waitUntil("interruption cleared") { !self.coordinator.statusHolder.status.isInterrupted }
        capture.yield(try makeFrame())
        try await waitUntil("next frame saved") { await self.coordinator.getStatus().framesProcessed >= 3 }

        let countAfterRecovery = try await services.database.getFrameCount()
        XCTAssertEqual(countAfterRecovery, 3, "The held frame must be saved exactly once")
        let unexpectedStop = await coordinator.getUnexpectedRecordingStopState()
        XCTAssertNil(unexpectedStop)
        let sessions = try await services.storage.getWALManager().listActiveSessions()
        XCTAssertEqual(sessions.count, 2, "The replaced writer's WAL must be kept for crash recovery")
        let events = try await services.database.getRecentMetricEvents(limit: 50)
            .filter { $0.metricType == .recordingRecoveryAction }
        XCTAssertEqual(events.count, 2, "One event per transition, not per retry")

        await fulfillment(of: [stopNotification], timeout: 0.2)
    }

    func testBrokenEncoderNeitherBlocksNewFramesNorLeavesDebris() async throws {
        let capture = await startRecording()
        capture.yield(try makeFrame())
        try await waitUntil("first frame saved") { await self.coordinator.getStatus().framesProcessed >= 1 }

        // The WAL still works, but no new video file can be created.
        let videoFolder = try await currentVideoFolder()
        try setPermissions(0o555, at: videoFolder)
        await coordinator.debugInterruptEncodingPipeline()
        capture.yield(try makeFrame())
        capture.yield(try makeFrame())
        // The second frame fails once and is retried three times; a fifth error is the third frame.
        try await waitUntil("third frame reached") { self.coordinator.statusHolder.status.errors >= 5 }
        XCTAssertTrue(coordinator.statusHolder.status.isInterrupted)

        try await waitUntil("failed writers cleaned up") {
            let sessions = try? await self.services.storage.getWALManager().listActiveSessions()
            let videos = try? await self.services.database.getAllUnfinalisedVideos()
            return sessions?.count == 1 && videos?.count == 1
        }

        try setPermissions(0o755, at: videoFolder)
        try await waitUntil("third frame saved") { await self.coordinator.getStatus().framesProcessed >= 2 }
        let count = try await services.database.getFrameCount()
        XCTAssertEqual(count, 2)
    }

    func testMalformedFrameIsSkippedWithoutReplacingTheWriter() async throws {
        let capture = await startRecording()
        let good = try makeFrame()
        capture.yield(good)
        capture.yield(CapturedFrame(
            timestamp: Date(), imageData: Data(count: 16), width: good.width, height: good.height,
            bytesPerRow: good.bytesPerRow, metadata: good.metadata
        ))
        capture.yield(try makeFrame())
        try await waitUntil("both good frames saved") { await self.coordinator.getStatus().framesProcessed >= 2 }

        XCTAssertFalse(coordinator.statusHolder.status.isInterrupted)
        let sessions = try await services.storage.getWALManager().listActiveSessions()
        XCTAssertEqual(sessions.count, 1)
    }

    // MARK: - Stopping and pausing during an outage

    func testUserStopEndsRetries() async throws {
        let capture = try await startOutage()

        try await coordinator.stopPipeline()

        XCTAssertFalse(coordinator.statusHolder.status.isRunning)
        XCTAssertFalse(coordinator.statusHolder.status.isInterrupted)
        XCTAssertFalse(defaults.bool(forKey: autoStartKey))
        try setPermissions(0o755, at: walRoot)
        capture.finish()
        await runs[0].task.value
        let count = try await services.database.getFrameCount()
        XCTAssertEqual(count, 1, "A stopped recording must not save the frame it was holding")
        let unexpectedStop = await coordinator.getUnexpectedRecordingStopState()
        XCTAssertNil(unexpectedStop)
    }

    func testSleepAndWakeDuringOutageResumesRecording() async throws {
        _ = try await startOutage()

        // What the app does on sleep: stop, but remember that recording was on.
        try await coordinator.stopPipeline(persistState: false)
        XCTAssertTrue(defaults.bool(forKey: autoStartKey))
        await runs[0].task.value
        try setPermissions(0o755, at: walRoot)

        let processedBeforeWake = await coordinator.getStatus().framesProcessed
        let capture = await startRecording()
        capture.yield(try makeFrame())
        try await waitUntil("frame saved after wake") {
            await self.coordinator.getStatus().framesProcessed > processedBeforeWake
        }
        XCTAssertTrue(coordinator.statusHolder.status.isRunning)
        XCTAssertFalse(coordinator.statusHolder.status.isInterrupted)
    }

    func testOpeningTheTimelineDropsTheHeldFrame() async throws {
        let capture = try await startOutage()

        await coordinator.setTimelineVisible(true)
        try await Task.sleep(for: .seconds(1), clock: .continuous)
        try setPermissions(0o755, at: walRoot)
        await coordinator.setTimelineVisible(false)

        let latest = try makeFrame()
        capture.yield(latest)
        try await waitUntil("frame saved after timeline closed") { await self.coordinator.getStatus().framesProcessed >= 2 }
        let count = try await services.database.getFrameCount()
        XCTAssertEqual(count, 2)
    }

    // MARK: - Policy

    func testOnlyANearlyFullDiskPausesRecording() {
        XCTAssertTrue(AppCoordinator.isDiskNearlyFull(availableBytes: 100 * 1024 * 1024))
        XCTAssertFalse(AppCoordinator.isDiskNearlyFull(availableBytes: 2 * 1024 * 1024 * 1024))
        XCTAssertFalse(AppCoordinator.isDiskNearlyFull(availableBytes: nil), "An unreadable folder is not a full disk")
    }

    func testRetryDelayGrowsAndIsCapped() {
        XCTAssertEqual(AppCoordinator.recordingRetryDelay(afterFailures: 1), 0.25)
        XCTAssertEqual(AppCoordinator.recordingRetryDelay(afterFailures: 4), 2)
        XCTAssertEqual(AppCoordinator.recordingRetryDelay(afterFailures: 5_000), 30)
    }

    // MARK: - Helpers

    private var walRoot: URL { root.appendingPathComponent("wal") }

    private func startRecording() async -> AsyncStream<CapturedFrame>.Continuation {
        let (stream, continuation) = AsyncStream<CapturedFrame>.makeStream()
        let task = await coordinator.startPipelineForTesting(frameStream: stream)
        runs.append((continuation, task))
        return continuation
    }

    /// Saves one frame, then makes storage unwritable and leaves the pipeline retrying a second frame.
    private func startOutage() async throws -> AsyncStream<CapturedFrame>.Continuation {
        let capture = await startRecording()
        capture.yield(try makeFrame())
        try await waitUntil("first frame saved") { await self.coordinator.getStatus().framesProcessed >= 1 }
        try setPermissions(0o555, at: walRoot)
        await coordinator.debugInterruptEncodingPipeline()
        capture.yield(try makeFrame())
        try await waitUntil("retries are running") { self.coordinator.statusHolder.status.errors >= 3 }
        return capture
    }

    private func waitUntil(_ what: String, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(30)
        while !(await condition()) {
            guard Date() < deadline else {
                XCTFail("Timed out waiting for: \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20), clock: .continuous)
        }
    }

    private func execute(_ sql: String) async throws {
        let connection = await services.database.getConnection()
        let db = try XCTUnwrap(connection)
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(db)))
    }

    private func setPermissions(_ mode: Int, at url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    private func restorePermissionsUnderRoot() {
        let folders = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey])
        while let url = folders?.nextObject() as? URL {
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                try? setPermissions(0o755, at: url)
            }
        }
    }

    private func currentVideoFolder() async throws -> URL {
        let videos = try await services.database.getAllUnfinalisedVideos()
        let path = try XCTUnwrap(videos.first).relativePath
        return root.appendingPathComponent(path).deletingLastPathComponent()
    }

    private func stream(of count: Int, from start: Date) throws -> AsyncStream<CapturedFrame> {
        let frames = try (0..<count).map { try makeFrame(at: start.addingTimeInterval(Double($0))) }
        return AsyncStream { continuation in
            frames.forEach { continuation.yield($0) }
            continuation.finish()
        }
    }

    /// A real screenshot from the repository, scaled down.
    private func makeFrame(at timestamp: Date = Date()) throws -> CapturedFrame {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let imageURL = repository.appendingPathComponent(
            "UI/Assets.xcassets/InPageURLInstructions.imageset/safari_instructions.png"
        )
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(imageURL as CFURL, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let width = 320, height = 240, bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        try pixels.withUnsafeMutableBytes { bytes in
            let context = try XCTUnwrap(CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return CapturedFrame(
            timestamp: timestamp, imageData: pixels, width: width, height: height, bytesPerRow: bytesPerRow,
            metadata: FrameMetadata(appBundleID: "com.example.recording", appName: "Example", windowName: "Test")
        )
    }
}
