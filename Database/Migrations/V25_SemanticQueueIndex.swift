import Foundation
import SQLCipher
import Shared

/// V25 Migration: index for picking the next frames to semantically index.
///
/// The partial index from V20 covers statuses 0 and 3 only, while selection also takes status 5
/// (baseline-indexed frames waiting for the deep pass), which is most of a real backlog. Each
/// selection therefore scanned and sorted the whole `frame` table.
struct V25_SemanticQueueIndex: Migration {
    let version = 25

    func migrate(db: OpaquePointer) async throws {
        // As in V20: a secondary index must never break the migration chain over a column a
        // non-standard schema lacks.
        guard try hasColumn(db: db, table: "frame", column: "createdAt") else {
            Log.warning("⚠️ frame.createdAt not found — skipping idx_frame_semantic_queue index", category: .database)
            return
        }
        let sql = """
            CREATE INDEX IF NOT EXISTS idx_frame_semantic_queue
            ON frame(semanticStatus, semanticRetryCount, createdAt);
            """
        var errorMessage: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(errorMessage) }
        guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: errorMessage.map { String(cString: $0) } ?? "unknown error"
            )
        }
        Log.info("✓ Created semantic-index queue index", category: .database)
    }

    private func hasColumn(db: OpaquePointer, table: String, column: String) throws -> Bool {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: "table_info", underlying: String(cString: sqlite3_errmsg(db)))
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1), String(cString: name) == column {
                return true
            }
        }
        return false
    }
}
