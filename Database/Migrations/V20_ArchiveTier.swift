import Foundation
import SQLCipher
import Shared

/// V20 Migration (spike): additive schema for the iCloud archive tier prototype.
/// Adds three new tables only -- `frame`/`segment`/`node`/`searchRanking` are
/// untouched, so every existing reader (including the out-of-repo MCP server)
/// keeps working against the hot tables exactly as before, regardless of
/// whether any data has been archived.
struct V20_ArchiveTier: Migration {
    let version = 20

    func migrate(db: OpaquePointer) async throws {
        Log.info("🗄️ Creating V20 archive tier tables...", category: .database)

        try execute(db: db, sql: """
            CREATE TABLE IF NOT EXISTS archive_bucket (
                id TEXT PRIMARY KEY,
                startDate INTEGER NOT NULL,
                endDate INTEGER NOT NULL,
                status TEXT NOT NULL DEFAULT 'pending',
                cloudRelativePath TEXT,
                originalByteSize INTEGER NOT NULL DEFAULT 0,
                compressedByteSize INTEGER NOT NULL DEFAULT 0,
                createdAt INTEGER NOT NULL
            );
            """)
        Log.debug("✓ Created archive_bucket table")

        try execute(db: db, sql: """
            CREATE INDEX IF NOT EXISTS index_archive_bucket_on_startdate
            ON archive_bucket(startDate);
            """)

        try execute(db: db, sql: """
            CREATE TABLE IF NOT EXISTS archive_membership (
                frameId INTEGER NOT NULL,
                bucketId TEXT NOT NULL REFERENCES archive_bucket(id) ON DELETE CASCADE,
                PRIMARY KEY (frameId, bucketId)
            );
            """)
        Log.debug("✓ Created archive_membership table")

        try execute(db: db, sql: """
            CREATE INDEX IF NOT EXISTS index_archive_membership_on_bucketid
            ON archive_membership(bucketId);
            """)

        try execute(db: db, sql: """
            CREATE TABLE IF NOT EXISTS archive_embedding (
                bucketId TEXT PRIMARY KEY REFERENCES archive_bucket(id) ON DELETE CASCADE,
                vector BLOB NOT NULL,
                vectorDimension INTEGER NOT NULL,
                summary TEXT,
                embeddedAt INTEGER NOT NULL
            );
            """)
        Log.debug("✓ Created archive_embedding table (local semantic index)")

        Log.info(
            "✅ V20 migration completed: archive_bucket, archive_membership, archive_embedding created",
            category: .database
        )
    }

    private func execute(db: OpaquePointer, sql: String) throws {
        var errorPointer: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorPointer)

        if result != SQLITE_OK {
            let errorMessage = errorPointer.flatMap { String(cString: $0) } ?? "Unknown error"
            sqlite3_free(errorPointer)
            throw DatabaseError.migrationFailed(version: version, underlying: "SQL execution failed: \(errorMessage)")
        }
    }
}
