import XCTest
import Foundation
import SQLCipher
import Shared
@testable import Database

/// Real SQLite (temp file, real `SQLiteReadConnectionPool`) coverage for the read-pool execution deadline and for
/// the guarantee that a late cancel/deadline can never interrupt the *next* borrower of a reused connection.
/// Lives with the Ask-AI tests because the Ask path is the caller that needs bounded reads.
final class ReadPoolDeadlineTests: XCTestCase {
    private var directory: URL!
    private var dbPath: String!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ReadPoolDeadlineTests_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        dbPath = directory.appendingPathComponent("pool.sqlite").path

        // Create a real database file the read-only pool can open.
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE t(x INTEGER); INSERT INTO t VALUES (1);", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func makePool() -> SQLiteReadConnectionPool {
        let path = dbPath!
        // One connection, so every borrower after the first gets the very same sqlite3* handle back.
        return SQLiteReadConnectionPool(label: "deadline_test", maxConnections: 1, connectionFactory: {
            try SQLiteReadOnlyConnectionFactory.makeConnection(databasePath: path) { db, _ in
                sqlite3_busy_timeout(db, 1_000)
            }
        })
    }

    /// Steps `sql` to completion and returns the number of rows; throws on any non-DONE result like a careful caller.
    private static func countRows(_ connection: DatabaseConnection, _ sql: String) throws -> Int {
        guard let db = connection.getConnection() else { throw DatabaseConnectionError.notConnected }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseConnectionError.statementPreparationFailed(sql: sql, error: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(statement) }
        var rows = 0
        while true {
            let rc = sqlite3_step(statement)
            if rc == SQLITE_ROW { rows += 1; continue }
            if rc == SQLITE_DONE { return rows }
            throw DatabaseConnectionError.executionFailed(sql: sql, error: "rc=\(rc) \(String(cString: sqlite3_errmsg(db)))")
        }
    }

    /// Never terminates on its own: a recursive CTE with no bound.
    private static let runaway = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT x FROM c;"

    func testDeadlineAbortsRunawayQueryAndConnectionStaysUsable() async throws {
        let pool = makePool()
        let started = ContinuousClock.now

        do {
            _ = try await pool.withConnection(operation: "runaway", timeout: .milliseconds(150)) { connection in
                try Self.countRows(connection, Self.runaway)
            }
            XCTFail("Expected the deadline to abort the runaway query")
        } catch SearchError.timeout(let operation, let afterMs) {
            XCTAssertEqual(operation, "runaway")
            XCTAssertEqual(afterMs, 150)
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(5), "the deadline must actually stop the statement")

        // Same pooled handle: a following borrower with no deadline must run a statement that outlives the old
        // deadline without being aborted (i.e. the progress handler did not leak onto the connection).
        let rows = try await pool.withConnection(operation: "next_borrower") { connection in
            try Self.countRows(
                connection,
                "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 3000000) SELECT x FROM c;"
            )
        }
        XCTAssertEqual(rows, 3_000_000)
        await pool.close()
    }

    func testDeadlineStillReportsTimeoutWhenBodySwallowsTheInterrupt() async throws {
        let pool = makePool()
        do {
            // A sloppy caller: stops at the first non-ROW result and returns what it has, truncated.
            _ = try await pool.withConnection(operation: "sloppy", timeout: .milliseconds(100)) { connection -> Int in
                guard let db = connection.getConnection() else { return -1 }
                var statement: OpaquePointer?
                sqlite3_prepare_v2(db, Self.runaway, -1, &statement, nil)
                defer { sqlite3_finalize(statement) }
                var rows = 0
                while sqlite3_step(statement) == SQLITE_ROW { rows += 1 }
                return rows
            }
            XCTFail("A fired deadline must never look like a successful, complete read")
        } catch SearchError.timeout {
            // Expected.
        }
        await pool.close()
    }

    func testGenerousDeadlineDoesNotAffectFastQueries() async throws {
        let pool = makePool()
        let rows = try await pool.withConnection(operation: "fast", timeout: .seconds(30)) { connection in
            try Self.countRows(connection, "SELECT x FROM t;")
        }
        XCTAssertEqual(rows, 1)
        await pool.close()
    }

    func testCancelRacingCompletionNeverInterruptsTheNextBorrower() async throws {
        // Probabilistic stress test: finish a body and cancel the caller at the same moment, hundreds of times, on a
        // one-connection pool. Before the finished-guard a late `sqlite3_interrupt` could land on the next borrower's
        // statement; now none of the follow-up reads may ever see SQLITE_INTERRUPT.
        let pool = makePool()
        for iteration in 0..<300 {
            let task = Task.detached {
                try await pool.withConnection(operation: "racer_\(iteration)") { connection in
                    try Self.countRows(connection, "SELECT x FROM t;")
                }
            }
            if iteration % 3 == 0 { await Task.yield() }
            task.cancel()
            _ = try? await task.value

            let rows = try await pool.withConnection(operation: "follower_\(iteration)") { connection in
                try Self.countRows(
                    connection,
                    "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 20000) SELECT x FROM c;"
                )
            }
            XCTAssertEqual(rows, 20_000, "iteration \(iteration): next borrower's statement was interrupted")
        }
        await pool.close()
    }

    func testCancellationStillInterruptsARunningQuery() async throws {
        let pool = makePool()
        let started = ContinuousClock.now
        let task = Task.detached {
            try await pool.withConnection(operation: "cancel_me") { connection in
                try Self.countRows(connection, Self.runaway)
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected.
        }
        XCTAssertLessThan(started.duration(to: .now), .seconds(5))
        await pool.close()
    }
}
