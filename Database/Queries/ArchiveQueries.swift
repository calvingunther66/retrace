import Foundation
import SQLCipher
import Shared

// MARK: - Archive Tier Queries (spike)

/// SQL queries for the V20 archive tier tables (`archive_bucket`, `archive_membership`,
/// `archive_embedding`). Additive-only: never reads/writes `frame`/`segment`/`node`
/// except as plain SELECTs to find archival candidates, and never deletes anything --
/// deletion of hot-tier rows once a bucket is safely uploaded is intentionally left
/// unimplemented in this spike (see ArchiveManager).
public enum ArchiveQueries {

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    // MARK: - Candidate selection

    /// One frame eligible for archival, with everything ArchiveCompressor needs
    /// to build a manifest entry without further per-frame queries.
    public struct ArchivableFrame {
        public let frameID: FrameID
        public let createdAt: Int64
        public let segmentID: Int64
        public let bundleID: String
        public let windowName: String?
        public let browserUrl: String?
        public let videoID: Int64?
        public let videoPath: String?
        public let videoFrameIndex: Int?
        public let frameRate: Double?
        public let ocrText: String
        public let otherText: String
        public let title: String?
    }

    /// Frames older than `olderThanMs` that are not yet members of any archive bucket.
    /// Mirrors the join shape used by the read-only MCP server's search_text query
    /// (latest doc_segment row per frame) so archived OCR text matches what search sees.
    static func getArchivableFrames(db: OpaquePointer, olderThanMs: Int64, limit: Int) throws -> [ArchivableFrame] {
        let sql = """
            SELECT
                f.id, f.createdAt, f.segmentId,
                s.bundleID, s.windowName, s.browserUrl,
                f.videoId, v.path, f.videoFrameIndex, v.frameRate,
                COALESCE(sc.c0, ''), COALESCE(sc.c1, ''), sc.c2
            FROM frame f
            JOIN segment s ON f.segmentId = s.id
            LEFT JOIN video v ON f.videoId = v.id
            LEFT JOIN (SELECT frameId, MAX(docid) AS docid FROM doc_segment GROUP BY frameId) ds ON ds.frameId = f.id
            LEFT JOIN searchRanking_content sc ON sc.id = ds.docid
            WHERE f.createdAt < ?
              AND f.id NOT IN (SELECT frameId FROM archive_membership)
            ORDER BY f.createdAt ASC
            LIMIT ?;
            """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_int64(statement, 1, olderThanMs)
        sqlite3_bind_int(statement, 2, Int32(limit))

        var results: [ArchivableFrame] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let frameID = FrameID(value: sqlite3_column_int64(statement, 0))
            let createdAt = sqlite3_column_int64(statement, 1)
            let segmentID = sqlite3_column_int64(statement, 2)
            let bundleID = sqlite3_column_text(statement, 3).map { String(cString: $0) } ?? ""
            let windowName = sqlite3_column_text(statement, 4).map { String(cString: $0) }
            let browserUrl = sqlite3_column_text(statement, 5).map { String(cString: $0) }
            let videoID: Int64? = sqlite3_column_type(statement, 6) != SQLITE_NULL ? sqlite3_column_int64(statement, 6) : nil
            let videoPath = sqlite3_column_text(statement, 7).map { String(cString: $0) }
            let videoFrameIndex: Int? = sqlite3_column_type(statement, 8) != SQLITE_NULL ? Int(sqlite3_column_int(statement, 8)) : nil
            let frameRate: Double? = sqlite3_column_type(statement, 9) != SQLITE_NULL ? sqlite3_column_double(statement, 9) : nil
            let ocrText = sqlite3_column_text(statement, 10).map { String(cString: $0) } ?? ""
            let otherText = sqlite3_column_text(statement, 11).map { String(cString: $0) } ?? ""
            let title = sqlite3_column_text(statement, 12).map { String(cString: $0) }

            results.append(ArchivableFrame(
                frameID: frameID,
                createdAt: createdAt,
                segmentID: segmentID,
                bundleID: bundleID,
                windowName: windowName,
                browserUrl: browserUrl,
                videoID: videoID,
                videoPath: videoPath,
                videoFrameIndex: videoFrameIndex,
                frameRate: frameRate,
                ocrText: ocrText,
                otherText: otherText,
                title: title
            ))
        }
        return results
    }

    // MARK: - Bucket lifecycle

    static func insertBucket(
        db: OpaquePointer,
        bucketID: String,
        startDate: Int64,
        endDate: Int64,
        status: String,
        createdAt: Int64
    ) throws {
        let sql = """
            INSERT INTO archive_bucket (id, startDate, endDate, status, originalByteSize, compressedByteSize, createdAt)
            VALUES (?, ?, ?, ?, 0, 0, ?);
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_text(statement, 1, bucketID, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 2, startDate)
        sqlite3_bind_int64(statement, 3, endDate)
        sqlite3_bind_text(statement, 4, status, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 5, createdAt)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    static func updateBucketAfterUpload(
        db: OpaquePointer,
        bucketID: String,
        status: String,
        cloudRelativePath: String,
        originalByteSize: Int64,
        compressedByteSize: Int64
    ) throws {
        let sql = """
            UPDATE archive_bucket
            SET status = ?, cloudRelativePath = ?, originalByteSize = ?, compressedByteSize = ?
            WHERE id = ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_text(statement, 1, status, -1, SQLITE_TRANSIENT)
        sqlite3_bind_text(statement, 2, cloudRelativePath, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int64(statement, 3, originalByteSize)
        sqlite3_bind_int64(statement, 4, compressedByteSize)
        sqlite3_bind_text(statement, 5, bucketID, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    static func insertMembership(db: OpaquePointer, frameIDs: [FrameID], bucketID: String) throws {
        let sql = "INSERT OR IGNORE INTO archive_membership (frameId, bucketId) VALUES (?, ?);"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        for frameID in frameIDs {
            sqlite3_bind_int64(statement, 1, frameID.value)
            sqlite3_bind_text(statement, 2, bucketID, -1, SQLITE_TRANSIENT)
            guard sqlite3_step(statement) == SQLITE_DONE else {
                throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
            }
            sqlite3_reset(statement)
        }
    }

    // MARK: - Reclaiming local storage (writer, gated -- see ArchiveManager.reclaimLocalStorage)

    /// Video IDs referenced by `frameIDs` where *every* frame belonging to
    /// that video (not just the ones in this bucket) is already an archive
    /// member. Only videos satisfying this are safe to delete -- a video with
    /// any non-archived frame must be kept, or that frame's screenshot would
    /// become unrecoverable.
    static func getFullyArchivedVideoIDs(db: OpaquePointer, frameIDs: [FrameID]) throws -> [Int64] {
        guard !frameIDs.isEmpty else { return [] }

        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ", ")
        let sql = """
            SELECT DISTINCT v.id
            FROM video v
            JOIN frame f ON f.videoId = v.id
            WHERE f.id IN (\(placeholders))
              AND NOT EXISTS (
                SELECT 1 FROM frame f2
                WHERE f2.videoId = v.id
                  AND f2.id NOT IN (SELECT frameId FROM archive_membership)
              );
            """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        for (index, frameID) in frameIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(index + 1), frameID.value)
        }

        var results: [Int64] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            results.append(sqlite3_column_int64(statement, 0))
        }
        return results
    }

    static func getFrameIDsForBucket(db: OpaquePointer, bucketID: String) throws -> [FrameID] {
        let sql = "SELECT frameId FROM archive_membership WHERE bucketId = ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, bucketID, -1, SQLITE_TRANSIENT)

        var results: [FrameID] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            results.append(FrameID(value: sqlite3_column_int64(statement, 0)))
        }
        return results
    }

    /// Deletes frame rows for a video that's been fully archived. `node` rows
    /// cascade automatically (`node.frameId` has `ON DELETE CASCADE`); the
    /// `video` row itself does NOT cascade-delete frames (`frame.videoId` is
    /// `ON DELETE SET NULL`), so this must run before deleting the video row.
    static func deleteFramesForVideo(db: OpaquePointer, videoID: Int64) throws -> Int {
        let sql = "DELETE FROM frame WHERE videoId = ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, videoID)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    static func getBucketStatus(db: OpaquePointer, bucketID: String) throws -> String? {
        let sql = "SELECT status FROM archive_bucket WHERE id = ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, bucketID, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) }
    }

    // MARK: - Local semantic index

    static func upsertEmbedding(
        db: OpaquePointer,
        bucketID: String,
        vector: Data,
        dimension: Int,
        summary: String?,
        embeddedAt: Int64
    ) throws {
        let sql = """
            INSERT OR REPLACE INTO archive_embedding (bucketId, vector, vectorDimension, summary, embeddedAt)
            VALUES (?, ?, ?, ?, ?);
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_text(statement, 1, bucketID, -1, SQLITE_TRANSIENT)
        _ = vector.withUnsafeBytes { rawBuffer in
            sqlite3_bind_blob(statement, 2, rawBuffer.baseAddress, Int32(rawBuffer.count), SQLITE_TRANSIENT)
        }
        sqlite3_bind_int(statement, 3, Int32(dimension))
        if let summary {
            sqlite3_bind_text(statement, 4, summary, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, 4)
        }
        sqlite3_bind_int64(statement, 5, embeddedAt)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    public struct IndexedBucket {
        public let bucketID: String
        public let startDate: Int64
        public let endDate: Int64
        public let cloudRelativePath: String?
        public let summary: String?
        public let vector: Data
        public let vectorDimension: Int
    }

    /// All embeddings, for in-memory cosine-similarity recall. Fine at bucket-per-day
    /// scale; would need an ANN index (sqlite-vss or similar) at Rewind-scale row counts.
    static func getAllEmbeddings(db: OpaquePointer) throws -> [IndexedBucket] {
        let sql = """
            SELECT b.id, b.startDate, b.endDate, b.cloudRelativePath, e.summary, e.vector, e.vectorDimension
            FROM archive_embedding e
            JOIN archive_bucket b ON b.id = e.bucketId;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        var results: [IndexedBucket] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let bucketID = sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
            let startDate = sqlite3_column_int64(statement, 1)
            let endDate = sqlite3_column_int64(statement, 2)
            let cloudRelativePath = sqlite3_column_text(statement, 3).map { String(cString: $0) }
            let summary = sqlite3_column_text(statement, 4).map { String(cString: $0) }
            let dimension = Int(sqlite3_column_int(statement, 6))

            guard let blobPointer = sqlite3_column_blob(statement, 5) else { continue }
            let blobSize = Int(sqlite3_column_bytes(statement, 5))
            let vector = Data(bytes: blobPointer, count: blobSize)

            results.append(IndexedBucket(
                bucketID: bucketID,
                startDate: startDate,
                endDate: endDate,
                cloudRelativePath: cloudRelativePath,
                summary: summary,
                vector: vector,
                vectorDimension: dimension
            ))
        }
        return results
    }
}
