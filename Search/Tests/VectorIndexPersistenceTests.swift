import XCTest
import Foundation
import Shared
import Database
@testable import Search

/// Covers `AcceleratedVectorEngine`'s on-disk contract against a real temp SQLite database and real
/// files: the vector file must survive restarts, the registry (`keyframe_vector_metadata`) must
/// never claim a vector the file lost, and a mismatch must heal instead of discarding the index.
/// Every engine here is pointed at a temp directory, never the live storage root.
final class VectorIndexPersistenceTests: XCTestCase {

    private static let dims = 16

    private var tempDir: URL!
    private var database: DatabaseManager!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("vector-index-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        database = DatabaseManager(databasePath: tempDir.appendingPathComponent("test.db").path)
        try await database.initialize()
    }

    override func tearDown() async throws {
        try await database.close()
        try? FileManager.default.removeItem(at: tempDir)
        database = nil
    }

    private func makeEngine(database: DatabaseManager? = nil, directory: URL? = nil) -> AcceleratedVectorEngine {
        AcceleratedVectorEngine(
            database: database ?? self.database,
            dimensions: Self.dims,
            modelName: "test-model",
            storageDirectory: directory ?? tempDir
        )
    }

    /// Unit vector along `axis`, so similarity between different axes is exactly 0.
    private func axisVector(_ axis: Int) -> [Float] {
        var v = [Float](repeating: 0, count: Self.dims)
        v[axis] = 1
        return v
    }

    private func insertRealFrame(into db: DatabaseManager, offset: TimeInterval = 0) async throws -> Int64 {
        let now = Date().addingTimeInterval(offset)
        let segmentID = try await db.insertSegment(
            bundleID: "com.apple.dt.Xcode", startDate: now, endDate: now,
            windowName: "Vectors.swift", browserUrl: nil, type: 0
        )
        return try await db.insertFrame(FrameReference(
            id: FrameID(value: 0),
            timestamp: now,
            segmentID: AppSegmentID(value: segmentID),
            frameIndexInSegment: 0,
            metadata: FrameMetadata(appBundleID: "com.apple.dt.Xcode", appName: "Xcode", windowName: "Vectors.swift", browserURL: nil)
        ))
    }

    // MARK: - Journal

    private var vectorFile: URL { tempDir.appendingPathComponent("vectors.bin") }
    private var journalFile: URL { tempDir.appendingPathComponent("vectors.journal") }

    private func flush(_ engine: AcceleratedVectorEngine) async {
        await engine.flushPendingPersist()
        await engine.waitForMetadataCommits()
    }

    private func add(_ axis: Int, id: Int64, to engine: AcceleratedVectorEngine) async throws {
        try await engine.addVector(frameID: FrameID(value: id), vector: axisVector(axis))
    }

    /// The point of the journal: a flush of one new vector must not rewrite the whole index.
    func testLaterFlushesAppendToTheJournalInsteadOfRewritingTheIndex() async throws {
        let engine = makeEngine()
        for axis in 0..<8 { try await add(axis, id: Int64(400 + axis), to: engine) }
        await flush(engine)
        let indexAfterFirstFlush = try Data(contentsOf: vectorFile)

        for axis in 8..<12 {
            try await add(axis, id: Int64(400 + axis), to: engine)
            await flush(engine)
        }

        XCTAssertEqual(try Data(contentsOf: vectorFile), indexAfterFirstFlush)
        let rewrites = await engine.fullRewriteCount
        XCTAssertEqual(rewrites, 1)
        let journalBytes = try Data(contentsOf: journalFile).count
        XCTAssertEqual(journalBytes, VectorIndexJournal.headerSize + 4 * (16 + Self.dims * 4))
    }

    func testJournaledAddsReplacementsAndRemovalsSurviveRestart() async throws {
        let engine = makeEngine()
        var ids: [Int64] = []
        for _ in 0..<3 { ids.append(try await insertRealFrame(into: database)) }
        try await add(0, id: ids[0], to: engine)
        try await add(1, id: ids[1], to: engine)
        await flush(engine)

        try await add(2, id: ids[2], to: engine)
        try await add(5, id: ids[0], to: engine)
        try await engine.removeVector(frameID: FrameID(value: ids[1]))
        await flush(engine)

        let reopened = makeEngine()
        try await reopened.initialize()
        let count = await reopened.vectorCount
        XCTAssertEqual(count, 2)
        let replaced = try await reopened.searchNearest(queryVector: axisVector(5), limit: 1)
        XCTAssertEqual(replaced.first?.frameID, FrameID(value: ids[0]))
        XCTAssertEqual(try XCTUnwrap(replaced.first).similarity, 1.0, accuracy: 0.0001)
        let appended = try await reopened.searchNearest(queryVector: axisVector(2), limit: 1)
        XCTAssertEqual(appended.first?.frameID, FrameID(value: ids[2]))
    }

    func testRecordCutOffByACrashIsIgnoredAndLaterAppendsStayAligned() async throws {
        let engine = makeEngine()
        try await add(0, id: 500, to: engine)
        await flush(engine)
        try await add(1, id: 501, to: engine)
        await flush(engine)
        try await add(2, id: 502, to: engine)
        await flush(engine)
        let journal = try Data(contentsOf: journalFile)
        try journal.dropLast(7).write(to: journalFile)

        let reopened = makeEngine()
        try await reopened.initialize()
        var count = await reopened.vectorCount
        XCTAssertEqual(count, 2)
        let missing = await reopened.missingVectorFrameIDs
        XCTAssertEqual(missing, [502], "The lost vector must be queued for re-embedding")

        try await add(3, id: 503, to: reopened)
        await flush(reopened)
        let third = makeEngine()
        try await third.initialize()
        count = await third.vectorCount
        XCTAssertEqual(count, 3)
        let nearest = try await third.searchNearest(queryVector: axisVector(3), limit: 1)
        XCTAssertEqual(nearest.first?.frameID, FrameID(value: 503))
    }

    func testJournalIsFoldedIntoTheIndexOnceItReachesTheThreshold() async throws {
        let engine = AcceleratedVectorEngine(
            database: database, dimensions: Self.dims, modelName: "test-model",
            storageDirectory: tempDir, minimumCompactionRecords: 3
        )
        try await add(0, id: 600, to: engine)
        await flush(engine)
        for axis in 1..<3 {
            try await add(axis, id: Int64(600 + axis), to: engine)
            await flush(engine)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: journalFile.path))

        try await add(3, id: 603, to: engine)
        await flush(engine)

        XCTAssertFalse(FileManager.default.fileExists(atPath: journalFile.path))
        let decoded = try VectorIndexFile.decode(try Data(contentsOf: vectorFile), expectedDimensions: Self.dims)
        XCTAssertEqual(decoded.frameIDs, [600, 601, 602, 603])
    }

    func testStreamedIndexFileIsByteIdenticalToTheEncodedForm() throws {
        let ids: [Int64] = [7, 9, 11]
        let vectors = (0..<(3 * Self.dims)).map { Float($0) / 100 }
        try VectorIndexFile.write(frameIDs: ids, vectors: vectors, dimensions: Self.dims, to: vectorFile)
        XCTAssertEqual(
            try Data(contentsOf: vectorFile),
            VectorIndexFile.encode(frameIDs: ids, vectors: vectors, dimensions: Self.dims)
        )
    }

    // MARK: - Persistence

    func testVectorsSurviveRestart() async throws {
        let engine = makeEngine()
        for axis in 0..<3 {
            try await engine.addVector(frameID: FrameID(value: Int64(100 + axis)), vector: axisVector(axis))
        }
        await engine.flushPendingPersist()
        await engine.waitForMetadataCommits()

        let reopened = makeEngine()
        try await reopened.initialize()

        let count = await reopened.vectorCount
        XCTAssertEqual(count, 3)
        let nearest = try await reopened.searchNearest(queryVector: axisVector(1), limit: 1)
        XCTAssertEqual(nearest.first?.frameID, FrameID(value: 101))
        XCTAssertEqual(try XCTUnwrap(nearest.first).similarity, 1.0, accuracy: 0.0001)
        let report = await reopened.lastReconcileReport
        XCTAssertEqual(report?.source, .selfDescribing)
        XCTAssertEqual(report?.isNoteworthy, false, "A clean restart must not raise a reconcile event")
    }

    func testRegistryRowIsNotWrittenBeforeTheFileHoldingItsVector() async throws {
        let engine = makeEngine()
        for axis in 0..<3 {
            try await engine.addVector(frameID: FrameID(value: Int64(200 + axis)), vector: axisVector(axis))
        }
        await engine.flushPendingPersist()
        await engine.waitForMetadataCommits()
        // Two more vectors that never reach disk (simulates a crash inside the debounce window).
        try await engine.addVector(frameID: FrameID(value: 203), vector: axisVector(3))
        try await engine.addVector(frameID: FrameID(value: 204), vector: axisVector(4))

        let registry = try await database.getAllKeyframeVectorMetadata().map(\.frameId).sorted()
        XCTAssertEqual(registry, [200, 201, 202], "Unpersisted vectors must have no registry row")

        // "Crash": a new engine sees exactly what is on disk.
        let reopened = makeEngine()
        try await reopened.initialize()
        let count = await reopened.vectorCount
        XCTAssertEqual(count, 3)
        let missing = await reopened.missingVectorFrameIDs
        XCTAssertTrue(missing.isEmpty)
        try? await engine.clear()
    }

    func testRegistryRowsWithoutVectorsAreReportedForReembedding() async throws {
        let engine = makeEngine()
        try await engine.addVector(frameID: FrameID(value: 300), vector: axisVector(0))
        await engine.flushPendingPersist()
        await engine.waitForMetadataCommits()
        // What the old engine left behind after a crash: a registry row, no vector.
        try await database.recordKeyframeVectorMetadata(
            frameId: 301, vectorOffset: 1, dimensions: Self.dims, modelName: "test-model", createdAt: Date()
        )

        let reopened = makeEngine()
        try await reopened.initialize()

        let count = await reopened.vectorCount
        XCTAssertEqual(count, 1, "The surviving vector must be kept, not thrown away over the mismatch")
        let missing = await reopened.missingVectorFrameIDs
        XCTAssertEqual(missing, [301])
        let report = await reopened.takeReconcileReport()
        XCTAssertEqual(report?.missingVectors, 1)
        let second = await reopened.takeReconcileReport()
        XCTAssertNil(second, "The report is delivered once per process")

        await reopened.acknowledgeMissingVectors([301])
        let afterAck = await reopened.missingVectorFrameIDs
        XCTAssertTrue(afterAck.isEmpty)
    }

    func testFileOnlyVectorsForDeletedFramesAreDroppedAndLiveOnesHealed() async throws {
        // Registry database that lost its rows (e.g. retention cleanup), holding one real frame.
        let otherDir = tempDir.appendingPathComponent("other-db")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        let otherDB = DatabaseManager(databasePath: otherDir.appendingPathComponent("other.db").path)
        try await otherDB.initialize()
        defer { Task { try? await otherDB.close() } }
        let liveFrame = try await insertRealFrame(into: otherDB)
        let goneFrame: Int64 = liveFrame + 9_999

        let writer = makeEngine()
        try await writer.addVector(frameID: FrameID(value: liveFrame), vector: axisVector(0))
        try await writer.addVector(frameID: FrameID(value: goneFrame), vector: axisVector(1))
        await writer.flushPendingPersist()

        let reader = makeEngine(database: otherDB)
        try await reader.initialize()
        await reader.waitForMetadataCommits()

        let count = await reader.vectorCount
        XCTAssertEqual(count, 1)
        let nearest = try await reader.searchNearest(queryVector: axisVector(0), limit: 5)
        XCTAssertEqual(nearest.first?.frameID, FrameID(value: liveFrame))
        XCTAssertEqual(nearest.count, 1)
        let report = await reader.lastReconcileReport
        XCTAssertEqual(report?.droppedGoneFrames, 1)
        XCTAssertEqual(report?.healedMetadataRows, 1)

        let registry = try await otherDB.getAllKeyframeVectorMetadata().map(\.frameId)
        XCTAssertEqual(registry, [liveFrame], "The live frame's registry row is re-recorded")

        // The compacted file was rewritten: a third engine loads it without further changes.
        let again = makeEngine(database: otherDB)
        try await again.initialize()
        let againCount = await again.vectorCount
        XCTAssertEqual(againCount, 1)
        let againReport = await again.lastReconcileReport
        XCTAssertEqual(againReport?.isNoteworthy, false)
        try? await writer.clear()
    }

    // MARK: - Legacy and damaged files

    /// Raw floats exactly as the previous engine version wrote them (no header).
    private func writeLegacyFile(rows: [[Float]]) throws {
        var floats: [Float] = []
        rows.forEach { floats.append(contentsOf: $0) }
        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        try data.write(to: tempDir.appendingPathComponent("vectors.bin"))
    }

    func testLegacyHeaderlessFileMatchingRegistryIsMigrated() async throws {
        try writeLegacyFile(rows: [axisVector(0), axisVector(1)])
        for (offset, frame) in [Int64(400), 401].enumerated() {
            try await database.recordKeyframeVectorMetadata(
                frameId: frame, vectorOffset: offset, dimensions: Self.dims, modelName: "test-model", createdAt: Date()
            )
        }

        let engine = makeEngine()
        try await engine.initialize()

        let report = await engine.lastReconcileReport
        XCTAssertEqual(report?.source, .legacyMigrated)
        let nearest = try await engine.searchNearest(queryVector: axisVector(1), limit: 1)
        XCTAssertEqual(nearest.first?.frameID, FrameID(value: 401))

        let bytes = try Data(contentsOf: tempDir.appendingPathComponent("vectors.bin"))
        XCTAssertEqual(Array(bytes.prefix(8)), Array("RTVECv02".utf8), "Migrated file must be rewritten in the self-describing format")
    }

    func testLegacyFileThatDisagreesWithRegistryIsDiscardedAndEveryFrameIsReportedMissing() async throws {
        try writeLegacyFile(rows: [axisVector(0), axisVector(1), axisVector(2)])
        try await database.recordKeyframeVectorMetadata(
            frameId: 500, vectorOffset: 0, dimensions: Self.dims, modelName: "test-model", createdAt: Date()
        )

        let engine = makeEngine()
        try await engine.initialize()

        let count = await engine.vectorCount
        XCTAssertEqual(count, 0, "Row order cannot be trusted, so nothing is loaded")
        let report = await engine.lastReconcileReport
        XCTAssertEqual(report?.source, .legacyDiscarded)
        let missing = await engine.missingVectorFrameIDs
        XCTAssertEqual(missing, [500])
    }

    func testTruncatedFileIsDiscardedWithoutCrashingAndIndexStaysUsable() async throws {
        let engine = makeEngine()
        for axis in 0..<4 {
            try await engine.addVector(frameID: FrameID(value: Int64(600 + axis)), vector: axisVector(axis))
        }
        await engine.flushPendingPersist()
        await engine.waitForMetadataCommits()

        let url = tempDir.appendingPathComponent("vectors.bin")
        let full = try Data(contentsOf: url)
        try full.prefix(full.count - 7).write(to: url)

        let reopened = makeEngine()
        try await reopened.initialize()

        let report = await reopened.lastReconcileReport
        XCTAssertEqual(report?.source, .unreadableDiscarded)
        let missing = await reopened.missingVectorFrameIDs
        XCTAssertEqual(missing, [600, 601, 602, 603])
        try await reopened.addVector(frameID: FrameID(value: 604), vector: axisVector(5))
        let count = await reopened.vectorCount
        XCTAssertEqual(count, 1)
    }

    func testFileBuiltForADifferentDimensionalityIsNotMisread() async throws {
        let wide = AcceleratedVectorEngine(database: database, dimensions: 32, modelName: "wide", storageDirectory: tempDir)
        try await wide.addVector(frameID: FrameID(value: 700), vector: [Float](repeating: 1, count: 32))
        await wide.flushPendingPersist()

        let narrow = makeEngine()
        try await narrow.initialize()

        let count = await narrow.vectorCount
        XCTAssertEqual(count, 0)
        let report = await narrow.lastReconcileReport
        XCTAssertEqual(report?.source, .unreadableDiscarded)
    }

    // MARK: - Dimension validation

    func testWrongSizedAndDegenerateVectorsAreRejectedNotReshaped() async throws {
        let engine = makeEngine()
        try await engine.addVector(frameID: FrameID(value: 800), vector: axisVector(0))

        do {
            try await engine.addVector(frameID: FrameID(value: 801), vector: [1, 0, 0])
            XCTFail("A short vector must be rejected")
        } catch let error as VectorIndexError {
            XCTAssertEqual(error, .dimensionMismatch(expected: Self.dims, actual: 3))
        }
        do {
            try await engine.addVector(frameID: FrameID(value: 802), vector: [Float](repeating: 1, count: Self.dims + 4))
            XCTFail("A long vector must be rejected")
        } catch let error as VectorIndexError {
            XCTAssertEqual(error, .dimensionMismatch(expected: Self.dims, actual: Self.dims + 4))
        }
        do {
            try await engine.addVector(frameID: FrameID(value: 803), vector: [Float](repeating: 0, count: Self.dims))
            XCTFail("An all-zero vector must be rejected")
        } catch let error as VectorIndexError {
            XCTAssertEqual(error, .degenerateVector)
        }
        do {
            _ = try await engine.searchNearest(queryVector: [1, 2], limit: 5)
            XCTFail("A wrong-sized query must be rejected")
        } catch let error as VectorIndexError {
            XCTAssertEqual(error, .dimensionMismatch(expected: Self.dims, actual: 2))
        }

        let count = await engine.vectorCount
        XCTAssertEqual(count, 1, "Rejected vectors must not be stored")
        let registry = try await database.getAllKeyframeVectorMetadata()
        XCTAssertTrue(registry.isEmpty, "Rejected vectors must not get registry rows")
    }
}
