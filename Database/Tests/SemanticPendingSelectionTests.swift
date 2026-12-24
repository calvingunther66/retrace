import XCTest
import Foundation
import SQLCipher
@testable import Database

/// `SemanticIndexQueries.selectPending` against a real, fully migrated SQLite database.
final class SemanticPendingSelectionTests: XCTestCase {

    private var db: OpaquePointer!
    private let cutoff: Int64 = 5_000

    override func setUp() async throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &handle), SQLITE_OK)
        db = handle
        try await MigrationRunner(db: db).runMigrations()
        // Only `frame` rows matter here; skip building the video rows they would reference.
        try exec("PRAGMA foreign_keys = OFF;")
        try exec("INSERT INTO segment (id, bundleID, startDate, endDate, windowName, type) VALUES (1, 'app', 0, 0, 'w', 0);")
    }

    override func tearDown() {
        sqlite3_close(db)
        db = nil
    }

    /// The tiered seeks must return exactly what the single sorted query they replaced returned.
    func testMatchesTheSortedQueryItReplaced() throws {
        var generator = SeededGenerator(seed: 42)
        // Distinct createdAt values: ties have no defined order in either query.
        let timestamps = (1...3_000).map { Int64($0 * 3) }.shuffled(using: &generator)
        for (index, createdAt) in timestamps.enumerated() {
            try insertFrame(
                id: Int64(index + 1),
                createdAt: createdAt,
                status: [0, 1, 2, 3, 4, 5].randomElement(using: &generator)!,
                retryCount: Int.random(in: 0...4, using: &generator),
                encoded: Int.random(in: 0..<10, using: &generator) > 0,
                redacted: Int.random(in: 0..<10, using: &generator) == 0
            )
        }

        for limit in [1, 7, 50, 400, 5_000] {
            let selected = try SemanticIndexQueries.selectPending(db: db, limit: limit, freshCutoffMs: cutoff)
            XCTAssertEqual(selected.map(\.frameID), try referenceSelection(limit: limit), "limit \(limit)")
        }
        XCTAssertEqual(try SemanticIndexQueries.selectPending(db: db, limit: 0, freshCutoffMs: cutoff).count, 0)
    }

    func testEachTierSeeksTheIndexWithoutScanningOrSorting() throws {
        for comparison in [">=", "<"] {
            let plan = try queryPlan(SemanticIndexQueries.pendingTierSQL(createdAtComparison: comparison))

            XCTAssertTrue(plan.contains("idx_frame_semantic_queue"), plan)
            XCTAssertFalse(plan.contains("SCAN"), plan)
            XCTAssertFalse(plan.contains("TEMP B-TREE"), plan)
        }
    }

    // MARK: - Helpers

    private func referenceSelection(limit: Int) throws -> [Int64] {
        let sql = """
            SELECT f.id FROM frame f JOIN segment s ON f.segmentId = s.id
            WHERE f.semanticStatus IN (0, 3, 5)
              AND f.encodedAt IS NOT NULL
              AND f.redactionReason IS NULL
              AND f.semanticRetryCount < 3
            ORDER BY
              CASE WHEN f.semanticStatus = 0 THEN 0 WHEN f.semanticStatus = 5 THEN 1 ELSE 2 END,
              CASE WHEN f.createdAt >= \(cutoff) THEN 0 ELSE 1 END,
              f.semanticRetryCount,
              f.createdAt DESC
            LIMIT \(limit);
            """
        var ids: [Int64] = []
        try forEachRow(sql) { ids.append(sqlite3_column_int64($0, 0)) }
        return ids
    }

    private func queryPlan(_ sql: String) throws -> String {
        var steps: [String] = []
        try forEachRow("EXPLAIN QUERY PLAN " + sql) {
            steps.append(String(cString: sqlite3_column_text($0, 3)))
        }
        return steps.joined(separator: "\n")
    }

    private func forEachRow(_ sql: String, _ body: (OpaquePointer) -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw NSError(domain: "sqlite", code: 1, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        while sqlite3_step(statement) == SQLITE_ROW { body(statement) }
    }

    private func insertFrame(
        id: Int64, createdAt: Int64, status: Int, retryCount: Int, encoded: Bool, redacted: Bool
    ) throws {
        try exec("""
            INSERT INTO frame (id, createdAt, imageFileName, segmentId, videoFrameIndex, semanticStatus, semanticRetryCount, encodedAt, redactionReason)
            VALUES (\(id), \(createdAt), '', 1, 0, \(status), \(retryCount), \(encoded ? "1" : "NULL"), \(redacted ? "'private'" : "NULL"));
            """)
    }

    private func exec(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "sqlite", code: 2, userInfo: [NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? sql])
        }
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
