import Foundation
import SQLCipher
import Shared

/// Raw SQL operations backing `SemanticIndexer` (AI visual semantic indexing).
/// Mirrors the style of `FTSQueries`/`FrameQueries`: static functions taking a raw
/// `OpaquePointer` connection, called from `DatabaseManager` wrapper methods.
public enum SemanticIndexQueries {

    public struct PendingFrame: Sendable {
        public let frameID: Int64
        public let videoID: Int64
        public let frameIndexInSegment: Int
        public let createdAtMs: Int64
        public let bundleID: String?
        public let windowName: String?
        public let browserUrl: String?
        public let segmentID: Int64

        public init(
            frameID: Int64,
            videoID: Int64,
            frameIndexInSegment: Int,
            createdAtMs: Int64,
            bundleID: String?,
            windowName: String? = nil,
            browserUrl: String? = nil,
            segmentID: Int64 = 0
        ) {
            self.frameID = frameID
            self.videoID = videoID
            self.frameIndexInSegment = frameIndexInSegment
            self.createdAtMs = createdAtMs
            self.bundleID = bundleID
            self.windowName = windowName
            self.browserUrl = browserUrl
            self.segmentID = segmentID
        }
    }

    // MARK: - Selection

    /// Selects up to `limit` pending/retryable frames: never-tried (status 0), then handed back
    /// (5), then failed (3); within each, fresh (recently captured) frames first, then fewest
    /// retries, newest first (deliberate recency bias for a memory tool: when the daily backfill
    /// budget runs out mid-lane, we'd rather have indexed the screens closest to "now" than the
    /// oldest ones in the backlog). Excludes non-finalized (WAL-only) and redacted frames.
    ///
    /// The priority order is walked one tier at a time, each an ordered index seek
    /// (`idx_frame_semantic_queue`). As a single `ORDER BY CASE …` it read and sorted the whole
    /// backlog (hundreds of thousands of rows) on every batch.
    public static func selectPending(
        db: OpaquePointer,
        limit: Int,
        freshCutoffMs: Int64
    ) throws -> [PendingFrame] {
        var results: [PendingFrame] = []
        guard limit > 0 else { return results }

        let fresh = try prepare(db, pendingTierSQL(createdAtComparison: ">="))
        defer { sqlite3_finalize(fresh) }
        let older = try prepare(db, pendingTierSQL(createdAtComparison: "<"))
        defer { sqlite3_finalize(older) }

        for status in [0, 5, 3] as [Int32] {
            for statement in [fresh, older] {
                for retryCount in 0..<maxSelectableRetryCount {
                    sqlite3_reset(statement)
                    sqlite3_bind_int(statement, 1, status)
                    sqlite3_bind_int(statement, 2, retryCount)
                    sqlite3_bind_int64(statement, 3, freshCutoffMs)
                    sqlite3_bind_int(statement, 4, Int32(limit - results.count))
                    try appendRows(of: statement, db: db, to: &results)
                    if results.count >= limit { return results }
                }
            }
        }
        return results
    }

    /// Frames that have failed this many times are no longer selected.
    private static let maxSelectableRetryCount: Int32 = 3

    static func pendingTierSQL(createdAtComparison: String) -> String {
        """
        SELECT f.id, f.videoId, f.videoFrameIndex, f.createdAt, s.bundleID, s.windowName, s.browserUrl, f.segmentId
        FROM frame f
        JOIN segment s ON f.segmentId = s.id
        WHERE f.semanticStatus = ?1
          AND f.semanticRetryCount = ?2
          AND f.createdAt \(createdAtComparison) ?3
          AND f.encodedAt IS NOT NULL
          AND f.redactionReason IS NULL
        ORDER BY f.createdAt DESC
        LIMIT ?4;
        """
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            sqlite3_finalize(statement)
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return statement
    }

    private static func appendRows(
        of statement: OpaquePointer,
        db: OpaquePointer,
        to results: inout [PendingFrame]
    ) throws {
        var code = sqlite3_step(statement)
        while code == SQLITE_ROW {
            let frameID = sqlite3_column_int64(statement, 0)
            let videoID = sqlite3_column_int64(statement, 1)
            let frameIndex = Int(sqlite3_column_int64(statement, 2))
            let createdAt = sqlite3_column_int64(statement, 3)
            let bundleID = sqlite3_column_text(statement, 4).map { String(cString: $0) }
            let windowName = sqlite3_column_text(statement, 5).map { String(cString: $0) }
            let browserUrl = sqlite3_column_text(statement, 6).map { String(cString: $0) }
            let segmentID = sqlite3_column_int64(statement, 7)
            results.append(PendingFrame(
                frameID: frameID,
                videoID: videoID,
                frameIndexInSegment: frameIndex,
                createdAtMs: createdAt,
                bundleID: bundleID,
                windowName: windowName,
                browserUrl: browserUrl,
                segmentID: segmentID
            ))
            code = sqlite3_step(statement)
        }
        guard code == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: "selectPending", underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Selects newly OCR'd frames (semanticStatus = 0) for Stage 1 fast on-device baseline indexing.
    public static func selectPendingBaseline(
        db: OpaquePointer,
        limit: Int
    ) throws -> [PendingFrame] {
        let sql = """
            SELECT f.id, f.videoId, f.videoFrameIndex, f.createdAt, s.bundleID, s.windowName, s.browserUrl
            FROM frame f
            JOIN segment s ON f.segmentId = s.id
            WHERE f.semanticStatus = 0
              AND f.encodedAt IS NOT NULL
              AND f.redactionReason IS NULL
            ORDER BY f.createdAt DESC
            LIMIT ?;
            """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_int(statement, 1, Int32(limit))

        var results: [PendingFrame] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let frameID = sqlite3_column_int64(statement, 0)
            let videoID = sqlite3_column_int64(statement, 1)
            let frameIndex = Int(sqlite3_column_int64(statement, 2))
            let createdAt = sqlite3_column_int64(statement, 3)
            let bundleID = sqlite3_column_text(statement, 4).map { String(cString: $0) }
            let windowName = sqlite3_column_text(statement, 5).map { String(cString: $0) }
            let browserUrl = sqlite3_column_text(statement, 6).map { String(cString: $0) }
            results.append(PendingFrame(
                frameID: frameID,
                videoID: videoID,
                frameIndexInSegment: frameIndex,
                createdAtMs: createdAt,
                bundleID: bundleID,
                windowName: windowName,
                browserUrl: browserUrl
            ))
        }
        return results
    }

    // MARK: - Status updates

    public static func markSkipped(db: OpaquePointer, frameIDs: [Int64]) throws {
        try updateStatus(db: db, frameIDs: frameIDs, status: 4, incrementRetry: false)
    }

    /// Marks frames failed. When `permanently` is false, mirrors `markRetryPending`'s retry-cap
    /// guard: without it, a frame that fails 3 times sits at status 3 with
    /// `semanticRetryCount >= 3` forever — excluded by `selectPending`'s `semanticRetryCount < 3`
    /// filter, so it's never retried AND never surfaces as failed. Silent, permanent limbo.
    public static func markFailed(db: OpaquePointer, frameIDs: [Int64], permanently: Bool) throws {
        guard !frameIDs.isEmpty else { return }
        if permanently {
            try updateStatus(db: db, frameIDs: frameIDs, status: 8, incrementRetry: true)
            return
        }

        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ",")
        let sql = """
            UPDATE frame
            SET semanticRetryCount = semanticRetryCount + 1,
                semanticStatus = CASE WHEN semanticRetryCount + 1 >= 3 THEN 8 ELSE 3 END
            WHERE id IN (\(placeholders));
            """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        for (offset, frameID) in frameIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(1 + offset), frameID)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Resets frames back to pending WITHOUT incrementing the retry counter — for lane/API-wide
    /// transient failures (429 rate limits, 5xx, transport errors) that say nothing about
    /// whether these particular frames are processable. Using `markFailed` here would burn
    /// through the 3-attempt cap on failures that have nothing to do with the frame itself,
    /// permanently stranding frames that just had the bad luck to be in-flight during a blip.
    public static func markTransientRetry(db: OpaquePointer, frameIDs: [Int64]) throws {
        guard !frameIDs.isEmpty else { return }
        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ",")
        // Frames that already hold a baseline description go back to 5, not 0. Status 0 sends them through
        // `processBaselineStage` again (Apple FM call, entity harvest, sessionizer, embedding) and overwrites the
        // baseline row — pure waste, and it happened for every frame of every failed request.
        let sql = """
            UPDATE frame
            SET semanticStatus = CASE
                WHEN EXISTS (SELECT 1 FROM semantic_doc_frame d WHERE d.frameId = frame.id) THEN 5
                ELSE 0 END
            WHERE id IN (\(placeholders));
            """
        try execute(db: db, sql: sql, int64Params: frameIDs)
    }

    /// Resets a frame back to pending (e.g. an unparsed image in an otherwise-successful batch)
    /// UNLESS this exhausts the retry cap, in which case it's marked permanently failed (8)
    /// instead. Without this, a frame that keeps failing to parse would sit at status 0 with
    /// `semanticRetryCount >= 3` forever — invisible to the `semanticRetryCount < 3` selection
    /// filter, so it's never retried AND never counted as failed. Silent, permanent limbo.
    public static func markRetryPending(db: OpaquePointer, frameIDs: [Int64]) throws {
        guard !frameIDs.isEmpty else { return }
        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ",")
        let sql = """
            UPDATE frame
            SET semanticRetryCount = semanticRetryCount + 1,
                semanticStatus = CASE
                    WHEN semanticRetryCount + 1 >= 3 THEN 8
                    WHEN EXISTS (SELECT 1 FROM semantic_doc_frame d WHERE d.frameId = frame.id) THEN 5
                    ELSE 0 END
            WHERE id IN (\(placeholders));
            """

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        for (offset, frameID) in frameIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(1 + offset), frameID)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func updateStatus(
        db: OpaquePointer,
        frameIDs: [Int64],
        status: Int,
        incrementRetry: Bool
    ) throws {
        guard !frameIDs.isEmpty else { return }
        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ",")
        let retryClause = incrementRetry ? ", semanticRetryCount = semanticRetryCount + 1" : ""
        let sql = "UPDATE frame SET semanticStatus = ?\(retryClause) WHERE id IN (\(placeholders));"

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        sqlite3_bind_int(statement, 1, Int32(status))
        for (offset, frameID) in frameIDs.enumerated() {
            sqlite3_bind_int64(statement, Int32(2 + offset), frameID)
        }

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Writes a completed description: inserts into `semanticRanking` (FTS5), links it via
    /// `semantic_doc_frame`, and marks the frame completed. Deletes any prior description first
    /// (idempotent re-index, e.g. after a manual reprocess).
    ///
    /// Wrapped in a transaction (matching `MigrationRunner`'s pattern) — this is 4 sequential
    /// statements, and a mid-sequence failure (WAL busy, disk full) without a rollback path
    /// would otherwise be able to leave an orphaned `semanticRanking` row (invisible to search,
    /// permanently un-reclaimable since `deleteDescriptions` finds rows via the very link table
    /// that failed to insert) or a frame that's searchable but stuck at a non-completed status
    /// (re-selected and re-billed against the daily budget forever).
    public static func writeDescription(
        db: OpaquePointer,
        frameID: Int64,
        description: String,
        indexedAtMs: Int64
    ) throws {
        try execute(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;", int64Params: [])
        do {
            try writeDescriptionUnguarded(db: db, frameID: frameID, description: description, indexedAtMs: indexedAtMs)
            try execute(db: db, sql: "COMMIT;", int64Params: [])
        } catch {
            try? execute(db: db, sql: "ROLLBACK;", int64Params: [])
            throw error
        }
    }

    private static func writeDescriptionUnguarded(
        db: OpaquePointer,
        frameID: Int64,
        description: String,
        indexedAtMs: Int64
    ) throws {
        try deleteDescriptions(db: db, frameIDs: [frameID])

        let insertSQL = "INSERT INTO semanticRanking (description) VALUES (?);"
        var insertStatement: OpaquePointer?
        defer { sqlite3_finalize(insertStatement) }

        guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: insertSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(insertStatement, 1, description, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(insertStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: insertSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let docid = sqlite3_last_insert_rowid(db)

        let linkSQL = "INSERT INTO semantic_doc_frame (docid, frameId, createdAt) VALUES (?, ?, ?);"
        var linkStatement: OpaquePointer?
        defer { sqlite3_finalize(linkStatement) }

        guard sqlite3_prepare_v2(db, linkSQL, -1, &linkStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: linkSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(linkStatement, 1, docid)
        sqlite3_bind_int64(linkStatement, 2, frameID)
        sqlite3_bind_int64(linkStatement, 3, indexedAtMs)

        guard sqlite3_step(linkStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: linkSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }

        let updateSQL = "UPDATE frame SET semanticStatus = 2, semanticIndexedAt = ? WHERE id = ?;"
        var updateStatement: OpaquePointer?
        defer { sqlite3_finalize(updateStatement) }

        guard sqlite3_prepare_v2(db, updateSQL, -1, &updateStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: updateSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(updateStatement, 1, indexedAtMs)
        sqlite3_bind_int64(updateStatement, 2, frameID)

        guard sqlite3_step(updateStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: updateSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Writes a Stage 1 baseline description (from on-device Apple Foundation Models):
    /// inserts into `semanticRanking` (FTS5), links via `semantic_doc_frame`, and marks the frame
    /// with `semanticStatus = 5` (Baseline Indexed), keeping it eligible for Stage 2 deep visual upgrade.
    public static func writeBaselineDescription(
        db: OpaquePointer,
        frameID: Int64,
        description: String,
        indexedAtMs: Int64
    ) throws {
        try execute(db: db, sql: "BEGIN IMMEDIATE TRANSACTION;", int64Params: [])
        do {
            try writeBaselineDescriptionUnguarded(db: db, frameID: frameID, description: description, indexedAtMs: indexedAtMs)
            try execute(db: db, sql: "COMMIT;", int64Params: [])
        } catch {
            try? execute(db: db, sql: "ROLLBACK;", int64Params: [])
            throw error
        }
    }

    private static func writeBaselineDescriptionUnguarded(
        db: OpaquePointer,
        frameID: Int64,
        description: String,
        indexedAtMs: Int64
    ) throws {
        try deleteDescriptions(db: db, frameIDs: [frameID])

        let insertSQL = "INSERT INTO semanticRanking (description) VALUES (?);"
        var insertStatement: OpaquePointer?
        defer { sqlite3_finalize(insertStatement) }

        guard sqlite3_prepare_v2(db, insertSQL, -1, &insertStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: insertSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(insertStatement, 1, description, -1, SQLITE_TRANSIENT)

        guard sqlite3_step(insertStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: insertSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let docid = sqlite3_last_insert_rowid(db)

        let linkSQL = "INSERT INTO semantic_doc_frame (docid, frameId, createdAt) VALUES (?, ?, ?);"
        var linkStatement: OpaquePointer?
        defer { sqlite3_finalize(linkStatement) }

        guard sqlite3_prepare_v2(db, linkSQL, -1, &linkStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: linkSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(linkStatement, 1, docid)
        sqlite3_bind_int64(linkStatement, 2, frameID)
        sqlite3_bind_int64(linkStatement, 3, indexedAtMs)

        guard sqlite3_step(linkStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: linkSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }

        let updateSQL = "UPDATE frame SET semanticStatus = 5, semanticIndexedAt = ? WHERE id = ?;"
        var updateStatement: OpaquePointer?
        defer { sqlite3_finalize(updateStatement) }

        guard sqlite3_prepare_v2(db, updateSQL, -1, &updateStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: updateSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(updateStatement, 1, indexedAtMs)
        sqlite3_bind_int64(updateStatement, 2, frameID)

        guard sqlite3_step(updateStatement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: updateSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Retrieves extracted OCR text for a frame (from `searchRanking_content` via `doc_segment`).
    public static func getOCRTextForFrame(
        db: OpaquePointer,
        frameID: Int64
    ) throws -> (mainText: String, chromeText: String?, title: String?)? {
        let sql = """
            SELECT sc.c0, sc.c1, sc.c2
            FROM doc_segment ds
            JOIN searchRanking_content sc ON ds.docid = sc.id
            WHERE ds.frameId = ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, frameID)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }
        let mainText = getTextOrEmpty(statement, 0)
        let chromeText = getTextOrNil(statement, 1)
        let title = getTextOrNil(statement, 2)
        return (mainText: mainText, chromeText: chromeText, title: title)
    }

    /// Deletes semantic descriptions for the given frames (retention cleanup, or reprocess-before-rewrite).
    public static func deleteDescriptions(db: OpaquePointer, frameIDs: [Int64]) throws {
        guard !frameIDs.isEmpty else { return }
        let placeholders = frameIDs.map { _ in "?" }.joined(separator: ",")

        let deleteRankingSQL = """
            DELETE FROM semanticRanking WHERE rowid IN (
                SELECT docid FROM semantic_doc_frame WHERE frameId IN (\(placeholders))
            );
            """
        try execute(db: db, sql: deleteRankingSQL, int64Params: frameIDs)

        let deleteLinkSQL = "DELETE FROM semantic_doc_frame WHERE frameId IN (\(placeholders));"
        try execute(db: db, sql: deleteLinkSQL, int64Params: frameIDs)
    }

    // MARK: - Budget tracking

    public static func recordDispatch(
        db: OpaquePointer,
        frameIDs: [Int64],
        lane: String,
        requestedAtMs: Int64,
        batchTarget: Int? = nil,
        arm: String? = nil
    ) throws -> Int64 {
        let sql = """
            INSERT INTO semantic_index_requests (requestedAt, frameIds, frameCount, lane, status, batchTarget, arm)
            VALUES (?, ?, ?, ?, 'dispatched', ?, ?);
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        let frameIdsJSON = "[\(frameIDs.map(String.init).joined(separator: ","))]"

        sqlite3_bind_int64(statement, 1, requestedAtMs)
        sqlite3_bind_text(statement, 2, frameIdsJSON, -1, SQLITE_TRANSIENT)
        sqlite3_bind_int(statement, 3, Int32(frameIDs.count))
        sqlite3_bind_text(statement, 4, lane, -1, SQLITE_TRANSIENT)
        if let batchTarget {
            sqlite3_bind_int(statement, 5, Int32(batchTarget))
        } else {
            sqlite3_bind_null(statement, 5)
        }
        bindTextOrNull(statement, 6, arm)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return sqlite3_last_insert_rowid(db)
    }

    /// Per-request telemetry written alongside the outcome (all optional, best-effort).
    public struct RequestTelemetry: Sendable {
        public var bodyBytes: Int?
        public var promptTokens: Int?
        public var completionTokens: Int?
        public var finishReason: String?
        public var latencyMs: Int?
        public var parsedCount: Int?
        public var contentEmpty: Bool?
        public var errorKind: String?

        public init(
            bodyBytes: Int? = nil, promptTokens: Int? = nil, completionTokens: Int? = nil,
            finishReason: String? = nil, latencyMs: Int? = nil, parsedCount: Int? = nil,
            contentEmpty: Bool? = nil, errorKind: String? = nil
        ) {
            self.bodyBytes = bodyBytes
            self.promptTokens = promptTokens
            self.completionTokens = completionTokens
            self.finishReason = finishReason
            self.latencyMs = latencyMs
            self.parsedCount = parsedCount
            self.contentEmpty = contentEmpty
            self.errorKind = errorKind
        }
    }

    public static func updateRequestTelemetry(
        db: OpaquePointer,
        requestRowID: Int64,
        telemetry: RequestTelemetry
    ) throws {
        let sql = """
            UPDATE semantic_index_requests
            SET bodyBytes = ?, promptTokens = ?, completionTokens = ?, finishReason = ?,
                latencyMs = ?, parsedCount = ?, contentEmpty = ?, errorKind = ?
            WHERE id = ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        func bindInt(_ index: Int32, _ value: Int?) {
            if let value { sqlite3_bind_int64(statement, index, Int64(value)) } else { sqlite3_bind_null(statement, index) }
        }
        bindInt(1, telemetry.bodyBytes)
        bindInt(2, telemetry.promptTokens)
        bindInt(3, telemetry.completionTokens)
        bindTextOrNull(statement, 4, telemetry.finishReason)
        bindInt(5, telemetry.latencyMs)
        bindInt(6, telemetry.parsedCount)
        bindInt(7, telemetry.contentEmpty.map { $0 ? 1 : 0 })
        bindTextOrNull(statement, 8, telemetry.errorKind)
        sqlite3_bind_int64(statement, 9, requestRowID)
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// One finished visual-indexing request, as the batch-size controller needs it when it reseeds after a restart.
    public struct RecentRequestOutcome: Sendable {
        public let requestedAtMs: Int64
        public let status: String
        public let frameCount: Int
        public let batchTarget: Int?
        public let arm: String?
        public let finishReason: String?
        public let parsedCount: Int?
        public let httpStatus: Int?
        public let errorKind: String?
    }

    /// Newest-first finished (non-cancelled, non-dispatched) visual-indexing requests that carry an `arm`.
    public static func recentArmedRequests(db: OpaquePointer, limit: Int) throws -> [RecentRequestOutcome] {
        let sql = """
            SELECT requestedAt, status, frameCount, batchTarget, arm, finishReason, parsedCount, httpStatus, errorKind
            FROM semantic_index_requests
            WHERE lane != 'search' AND arm IS NOT NULL AND status NOT IN ('cancelled', 'dispatched')
            ORDER BY id DESC
            LIMIT ?;
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int(statement, 1, Int32(limit))
        func optInt(_ i: Int32) -> Int? { sqlite3_column_type(statement, i) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, i)) }
        func optText(_ i: Int32) -> String? { sqlite3_column_text(statement, i).map { String(cString: $0) } }
        var rows: [RecentRequestOutcome] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            rows.append(RecentRequestOutcome(
                requestedAtMs: sqlite3_column_int64(statement, 0),
                status: optText(1) ?? "",
                frameCount: Int(sqlite3_column_int64(statement, 2)),
                batchTarget: optInt(3),
                arm: optText(4),
                finishReason: optText(5),
                parsedCount: optInt(6),
                httpStatus: optInt(7),
                errorKind: optText(8)
            ))
        }
        return rows
    }

    /// Completed (HTTP 200) visual-indexing requests today. Shown next to the attempt count so the effect of
    /// failed attempts on the shared provider allowance can be seen.
    public static func countVisualIndexingCompletionsToday(db: OpaquePointer, utcDayStartMs: Int64) throws -> Int {
        let sql = "SELECT COUNT(*) FROM semantic_index_requests WHERE requestedAt >= ? AND lane != 'search' AND status IN ('success', 'partial');"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, utcDayStartMs)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    public static func updateRequestOutcome(
        db: OpaquePointer,
        requestRowID: Int64,
        status: String,
        httpStatus: Int?,
        errorMessage: String?
    ) throws {
        let sql = "UPDATE semantic_index_requests SET status = ?, httpStatus = ?, errorMessage = ? WHERE id = ?;"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }

        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, status, -1, SQLITE_TRANSIENT)
        if let httpStatus {
            sqlite3_bind_int(statement, 2, Int32(httpStatus))
        } else {
            sqlite3_bind_null(statement, 2)
        }
        bindTextOrNull(statement, 3, errorMessage)
        sqlite3_bind_int64(statement, 4, requestRowID)

        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    /// Counts non-cancelled visual indexing requests today (all lanes except 'search').
    /// Used to enforce the daily 600-request visual indexing quota without being affected by direct searches.
    public static func countVisualIndexingRequestsToday(db: OpaquePointer, utcDayStartMs: Int64) throws -> Int {
        let sql = "SELECT COUNT(*) FROM semantic_index_requests WHERE requestedAt >= ? AND lane != 'search' AND status != 'cancelled';"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, utcDayStartMs)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Counts non-cancelled timeline direct AI search requests today (lane = 'search').
    /// Used to enforce the daily 100-request search quota without being affected by visual indexing.
    public static func countSearchRequestsToday(db: OpaquePointer, utcDayStartMs: Int64) throws -> Int {
        let sql = "SELECT COUNT(*) FROM semantic_index_requests WHERE requestedAt >= ? AND lane = 'search' AND status != 'cancelled';"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, utcDayStartMs)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Counts requests in the backfill lane today (legacy compatibility).
    public static func countBackfillRequestsToday(db: OpaquePointer, utcDayStartMs: Int64) throws -> Int {
        let sql = "SELECT COUNT(*) FROM semantic_index_requests WHERE requestedAt >= ? AND lane = 'backfill' AND status != 'cancelled';"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, utcDayStartMs)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    /// Counts TOTAL non-cancelled semantic index requests dispatched today across ALL lanes.
    public static func countTotalRequestsToday(db: OpaquePointer, utcDayStartMs: Int64) throws -> Int {
        let sql = "SELECT COUNT(*) FROM semantic_index_requests WHERE requestedAt >= ? AND status != 'cancelled';"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_int64(statement, 1, utcDayStartMs)

        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    // MARK: - Recovery & Maintenance

    /// Resets frames stuck in status 1 (in-flight) or 3 (retryable error) back to status 0 (pending)
    /// and resets their retry count to 0 so they can be re-indexed immediately.
    /// If `includePermanentlyFailed` is true, status 8 frames are also reset.
    public static func resetStalledAndFailedFrames(
        db: OpaquePointer,
        includePermanentlyFailed: Bool = false
    ) throws -> Int {
        let statusClause = includePermanentlyFailed ? "1, 3, 8" : "1, 3"
        let sql = """
            UPDATE frame
            SET semanticStatus = 0,
                semanticRetryCount = 0
            WHERE semanticStatus IN (\(statusClause));
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    /// Marks any orphaned `semantic_index_requests` rows in 'dispatched' status as 'cancelled'.
    public static func cleanDanglingDispatchedRequests(db: OpaquePointer) throws -> Int {
        let sql = """
            UPDATE semantic_index_requests
            SET status = 'cancelled',
                errorMessage = 'Interrupted / reset'
            WHERE status = 'dispatched';
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        return Int(sqlite3_changes(db))
    }

    // MARK: - Progress reporting

    /// Total indexed frames (both Stage 1 baseline and Stage 2 deep visual).
    public static func countIndexed(db: OpaquePointer) throws -> Int {
        try scalarCount(db: db, sql: "SELECT COUNT(*) FROM frame WHERE semanticStatus IN (2, 5);")
    }

    /// Frames with deep Stage 2 visual descriptions.
    public static func countDeepIndexed(db: OpaquePointer) throws -> Int {
        try scalarCount(db: db, sql: "SELECT COUNT(*) FROM frame WHERE semanticStatus = 2;")
    }

    /// Frames with Stage 1 baseline descriptions.
    public static func countBaselineIndexed(db: OpaquePointer) throws -> Int {
        try scalarCount(db: db, sql: "SELECT COUNT(*) FROM frame WHERE semanticStatus = 5;")
    }

    public static func countFailed(db: OpaquePointer) throws -> Int {
        try scalarCount(db: db, sql: "SELECT COUNT(*) FROM frame WHERE semanticStatus IN (3, 8);")
    }

    public static func countPending(db: OpaquePointer) throws -> Int {
        try scalarCount(
            db: db,
            sql: "SELECT COUNT(*) FROM frame WHERE semanticStatus = 0 AND encodedAt IS NOT NULL AND redactionReason IS NULL;"
        )
    }

    public static func countEligibleTotal(db: OpaquePointer) throws -> Int {
        try scalarCount(
            db: db,
            sql: "SELECT COUNT(*) FROM frame WHERE encodedAt IS NOT NULL AND redactionReason IS NULL;"
        )
    }

    private static func scalarCount(db: OpaquePointer, sql: String) throws -> Int {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        guard sqlite3_step(statement) == SQLITE_ROW else {
            throw DatabaseError.queryFailed(query: sql, underlying: "No result row")
        }
        return Int(sqlite3_column_int64(statement, 0))
    }

    // MARK: - Helpers

    private static func execute(db: OpaquePointer, sql: String, int64Params: [Int64]) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        for (offset, value) in int64Params.enumerated() {
            sqlite3_bind_int64(statement, Int32(1 + offset), value)
        }
        guard sqlite3_step(statement) == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
    }

    private static func bindTextOrNull(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if let value {
            sqlite3_bind_text(statement, index, value, -1, SQLITE_TRANSIENT)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    private static func getTextOrEmpty(_ statement: OpaquePointer?, _ index: Int32) -> String {
        guard let text = sqlite3_column_text(statement, index) else { return "" }
        return String(cString: text)
    }

    private static func getTextOrNil(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard let text = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: text)
    }
}
