import XCTest
import Foundation
import Shared
import Database
@testable import Search

/// End-to-end checks for the dense-vector side of `SearchManager` using a real temp SQLite
/// database, the real FTS engine and real NaturalLanguage embeddings: the query that gets
/// embedded, the off-by-default vector-only entry, and the post-filter against `SearchFilters`.
final class VectorSearchFilteringTests: XCTestCase {

    private static let content = "quarterly budget spreadsheet forecast"

    private var tempDir: URL!
    private var database: DatabaseManager!
    private var ftsEngine: FTSManager!
    private var vectorEngine: AcceleratedVectorEngine!

    private var chromeFrame: Int64 = 0
    private var xcodeFrame: Int64 = 0
    private var redactedFrame: Int64 = 0
    private var capturedAt: Date!

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("vector-search-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dbPath = tempDir.appendingPathComponent("test.db").path
        database = DatabaseManager(databasePath: dbPath)
        try await database.initialize()
        ftsEngine = FTSManager(databasePath: dbPath)
        try await ftsEngine.initialize()
        vectorEngine = AcceleratedVectorEngine(database: database, storageDirectory: tempDir)

        capturedAt = Date().addingTimeInterval(-3600)
        let video = try await database.insertVideoSegment(VideoSegment(
            id: VideoSegmentID(value: 0), startTime: capturedAt, endTime: capturedAt.addingTimeInterval(300),
            frameCount: 3, fileSizeBytes: 1_000_000, relativePath: "segments/test.mp4", width: 1920, height: 1080
        ))
        chromeFrame = try await insertFrame(video: video, bundleID: "com.google.Chrome", appName: "Chrome", window: "Budget - Google Sheets")
        xcodeFrame = try await insertFrame(video: video, bundleID: "com.apple.dt.Xcode", appName: "Xcode", window: "Budget.swift")
        redactedFrame = try await insertFrame(video: video, bundleID: "com.google.Chrome", appName: "Chrome", window: "Budget - Private", redactionReason: "private_window")

        let embedding = await vectorEngine.embedTextOnDevice(Self.content)
        try XCTSkipIf(!embedding.contains { $0 != 0 }, "NaturalLanguage English embedding unavailable on this machine")
        for frame in [chromeFrame, xcodeFrame, redactedFrame] {
            try await vectorEngine.addVector(frameID: FrameID(value: frame), vector: embedding)
        }
    }

    override func tearDown() async throws {
        try? await vectorEngine?.clear()
        try await ftsEngine?.close()
        try await database?.close()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func insertFrame(video: Int64, bundleID: String, appName: String, window: String, redactionReason: String? = nil) async throws -> Int64 {
        let segment = try await database.insertSegment(
            bundleID: bundleID, startDate: capturedAt, endDate: capturedAt.addingTimeInterval(60),
            windowName: window, browserUrl: nil, type: 0
        )
        return try await database.insertFrame(FrameReference(
            id: FrameID(value: 0),
            timestamp: capturedAt,
            segmentID: AppSegmentID(value: segment),
            videoID: VideoSegmentID(value: video),
            frameIndexInSegment: 0,
            metadata: FrameMetadata(appBundleID: bundleID, appName: appName, windowName: window, browserURL: nil, redactionReason: redactionReason)
        ))
    }

    private func makeSearch(vectorOnly: Bool) async throws -> SearchManager {
        let manager = SearchManager(database: database, ftsEngine: ftsEngine, vectorEngine: vectorEngine, vectorOnlyEntryEnabled: vectorOnly)
        try await manager.initialize(config: SearchConfig())
        return manager
    }

    private func ids(_ results: SearchResults) -> Set<Int64> {
        Set(results.results.map(\.id.value))
    }

    // MARK: - Query text

    func testVectorQueryEmbedsParsedTermsNotOperators() throws {
        let parser = QueryParser()
        let parsed = try parser.parse(rawQuery: "app:Chrome budget \"quarterly forecast\" -draft after:2024-01-01")
        XCTAssertEqual(SearchManager.vectorQueryText(for: parsed), "budget quarterly forecast")

        // The parser rejects these itself, so build one directly.
        let operatorsOnly = ParsedQuery(
            searchTerms: [], phrases: [], excludedTerms: ["draft"], appFilter: "Chrome", dateRange: (start: nil, end: nil))
        XCTAssertNil(SearchManager.vectorQueryText(for: operatorsOnly), "No content words means no vector query")
    }

    // MARK: - Vector-only entry

    func testVectorOnlyEntryIsOffByDefault() async throws {
        let manager = try await makeSearch(vectorOnly: false)
        let results = try await manager.search(query: SearchQuery(text: Self.content, filters: SearchFilters(hiddenFilter: .showAll)))
        XCTAssertTrue(results.results.isEmpty, "Vector hits must not create results on their own unless the flag is on")
    }

    func testVectorOnlyEntryFailsClosedWhenFiltersCannotBeEvaluated() async throws {
        let manager = try await makeSearch(vectorOnly: true)
        // Default filters hide hidden segments, which are stored as a tag a FrameReference cannot show.
        let defaultFilters = try await manager.search(query: SearchQuery(text: Self.content))
        XCTAssertTrue(defaultFilters.results.isEmpty)

        let tagFilter = try await manager.search(query: SearchQuery(
            text: Self.content, filters: SearchFilters(selectedTagIds: [1], hiddenFilter: .showAll)
        ))
        XCTAssertTrue(tagFilter.results.isEmpty)
    }

    func testVectorOnlyEntryAdmitsUnfilteredCandidatesButNeverRedactedFrames() async throws {
        let manager = try await makeSearch(vectorOnly: true)
        let results = try await manager.search(query: SearchQuery(text: Self.content, filters: SearchFilters(hiddenFilter: .showAll)))
        XCTAssertEqual(ids(results), [chromeFrame, xcodeFrame])
        XCTAssertFalse(ids(results).contains(redactedFrame))
        XCTAssertTrue(results.results.allSatisfy { $0.matchSource == .semantic })
    }

    func testAppOperatorInQueryFiltersVectorCandidates() async throws {
        let manager = try await makeSearch(vectorOnly: true)
        let results = try await manager.search(query: SearchQuery(
            text: "\(Self.content) app:Chrome", filters: SearchFilters(hiddenFilter: .showAll)
        ))
        XCTAssertEqual(ids(results), [chromeFrame], "app:Chrome must match com.google.Chrome and exclude the Xcode frame")
    }

    func testExcludedAppAndDateFiltersApplyToVectorCandidates() async throws {
        let manager = try await makeSearch(vectorOnly: true)

        let excluded = try await manager.search(query: SearchQuery(
            text: Self.content, filters: SearchFilters(excludedAppBundleIDs: ["Xcode"], hiddenFilter: .showAll)
        ))
        XCTAssertEqual(ids(excluded), [chromeFrame])

        let afterCapture = try await manager.search(query: SearchQuery(
            text: Self.content, filters: SearchFilters(startDate: capturedAt.addingTimeInterval(60), hiddenFilter: .showAll)
        ))
        XCTAssertTrue(afterCapture.results.isEmpty, "Frames captured before startDate must not enter via the vector path")

        let window = try await manager.search(query: SearchQuery(
            text: Self.content, filters: SearchFilters(hiddenFilter: .showAll, windowNameFilter: "budget.swift")
        ))
        XCTAssertEqual(ids(window), [xcodeFrame])
    }

    func testVectorOnlyEntryIsFirstPageOnly() async throws {
        let manager = try await makeSearch(vectorOnly: true)
        let secondPage = try await manager.search(query: SearchQuery(
            text: Self.content, filters: SearchFilters(hiddenFilter: .showAll), limit: 10, offset: 10
        ))
        XCTAssertTrue(secondPage.results.isEmpty, "Vector-only matches would duplicate across pages, so they only fill page one")
    }
}
