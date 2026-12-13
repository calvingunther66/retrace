import Foundation
import SQLCipher
import Shared

/// Full-text search manager implementing FTSProtocol
/// Owner: DATABASE agent
public actor FTSManager: FTSProtocol {

    // MARK: - Properties

    private var db: OpaquePointer?
    private let databasePath: String
    private let accessMode: AccessMode

    /// How the FTS connection opens the database file.
    public enum AccessMode: Sendable, Equatable {
        /// Read-write, creating the file if missing. The app's long-standing behavior (the default).
        case readWrite
        /// `SQLITE_OPEN_READONLY` without `SQLITE_OPEN_CREATE`, for search-only callers such as the CLI
        /// reading a snapshot. A missing file fails to open instead of becoming an empty database, and
        /// `rebuildIndex()` / `optimizeIndex()` fail with a clear error instead of attempting to write.
        case readOnly
    }

    // MARK: - Initialization

    public init(databasePath: String, accessMode: AccessMode = .readWrite) {
        self.databasePath = databasePath
        self.accessMode = accessMode
    }

    /// Convenience initializer for in-memory database (testing)
    public init() {
        self.databasePath = ":memory:"
        self.accessMode = .readWrite
    }

    /// Initialize the FTS manager (opens existing database connection)
    public func initialize() async throws {
        let expandedPath = NSString(string: databasePath).expandingTildeInPath

        // Use sqlite3_open_v2 with SQLITE_OPEN_URI to support URI filenames like:
        // file:memdb_xxx?mode=memory&cache=shared (used by tests to share one in-memory DB)
        let flags: Int32
        switch accessMode {
        case .readWrite:
            flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_URI
        case .readOnly:
            flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
        }
        guard sqlite3_open_v2(expandedPath, &db, flags, nil) == SQLITE_OK else {
            let errorMsg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            // A failed open still allocates a handle that must be released.
            sqlite3_close_v2(db)
            db = nil
            throw DatabaseError.connectionFailed(underlying: errorMsg)
        }
        if accessMode == .readOnly, let db {
            // Search-only callers may race the app's writer; wait briefly instead of failing instantly.
            sqlite3_busy_timeout(db, 5_000)
        }

        SQLiteRuntimeDiagnostics.log(label: "FTSManager/open", db: db)
    }

    /// Close the database connection
    public func close() async throws {
        guard let db = db else { return }

        // `sqlite3_close_v2` safely performs a deferred close if any internal FTS5 resources
        // are still being cleaned up.
        let rc = sqlite3_close_v2(db)
        guard rc == SQLITE_OK else {
            let errorMsg = String(cString: sqlite3_errmsg(db))
            throw DatabaseError.connectionFailed(underlying: "Failed to close FTS database (\(rc)): \(errorMsg)")
        }

        self.db = nil
    }

    // MARK: - Search Operations

    public func search(query: String, limit: Int, offset: Int) async throws -> [FTSMatch] {
        return try await search(query: query, filters: .none, limit: limit, offset: offset)
    }

    public func search(
        query: String,
        filters: SearchFilters,
        limit: Int,
        offset: Int
    ) async throws -> [FTSMatch] {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }

        // Build the SQL query with optional filters
        let sql = buildSearchQuery(filters: filters)

        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
        }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            Log.error(
                "[FTSManager] Failed to prepare search statement: \(errorMessage). Runtime: \(SQLiteRuntimeDiagnostics.summary(db: db))",
                category: .database
            )
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: errorMessage
            )
        }

        // Bind parameters
        var bindIndex: Int32 = 1

        // Bind FTS query
        sqlite3_bind_text(statement, bindIndex, query, -1, SQLITE_TRANSIENT)
        bindIndex += 1

        // Bind filter parameters
        if let startDate = filters.startDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(startDate))
            bindIndex += 1
        }

        if let endDate = filters.endDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(endDate))
            bindIndex += 1
        }

        // Bind app filter parameters
        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            for appID in appBundleIDs {
                // Bind for app_name LIKE ? (use wildcards for partial matching)
                let appPattern = "%\(appID)%"
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                // Bind for app_bundle_id LIKE ?
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }

        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            for appID in excludedAppBundleIDs {
                let appPattern = "%\(appID)%"
                // Bind for app_name NOT LIKE ?
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                // Bind for app_bundle_id NOT LIKE ?
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }

        if let windowNameFilter = filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !windowNameFilter.isEmpty {
            let windowPattern = "%\(windowNameFilter)%"
            sqlite3_bind_text(statement, bindIndex, windowPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        if let browserUrlFilter = filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !browserUrlFilter.isEmpty {
            let browserPattern = "%\(browserUrlFilter)%"
            sqlite3_bind_text(statement, bindIndex, browserPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        // Bind limit and offset
        sqlite3_bind_int(statement, bindIndex, Int32(limit))
        bindIndex += 1
        sqlite3_bind_int(statement, bindIndex, Int32(offset))

        // Execute and collect results
        var matches: [FTSMatch] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            let match = parseSearchResult(statement: statement!)
            matches.append(match)
        }

        return matches
    }

    /// Searches the AI-generated visual-description index (`semanticRanking`), a separate
    /// FTS5 table from the OCR `searchRanking` table. Same filter semantics and `FTSMatch`
    /// shape as `search(query:filters:limit:offset:)`, so callers can merge the two result
    /// sets without a new result type.
    public func searchSemantic(
        query: String,
        filters: SearchFilters,
        limit: Int,
        offset: Int
    ) async throws -> [FTSMatch] {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }

        let sql = buildSemanticSearchQuery(filters: filters)

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            Log.error(
                "[FTSManager] Failed to prepare semantic search statement: \(errorMessage). Runtime: \(SQLiteRuntimeDiagnostics.summary(db: db))",
                category: .database
            )
            throw DatabaseError.queryFailed(query: sql, underlying: errorMessage)
        }

        var bindIndex: Int32 = 1
        sqlite3_bind_text(statement, bindIndex, query, -1, SQLITE_TRANSIENT)
        bindIndex += 1

        if let startDate = filters.startDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(startDate))
            bindIndex += 1
        }
        if let endDate = filters.endDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(endDate))
            bindIndex += 1
        }
        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            for appID in appBundleIDs {
                let appPattern = "%\(appID)%"
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }
        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            for appID in excludedAppBundleIDs {
                let appPattern = "%\(appID)%"
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }
        if let windowNameFilter = filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !windowNameFilter.isEmpty {
            let windowPattern = "%\(windowNameFilter)%"
            sqlite3_bind_text(statement, bindIndex, windowPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }
        if let browserUrlFilter = filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !browserUrlFilter.isEmpty {
            let browserPattern = "%\(browserUrlFilter)%"
            sqlite3_bind_text(statement, bindIndex, browserPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        sqlite3_bind_int(statement, bindIndex, Int32(limit))
        bindIndex += 1
        sqlite3_bind_int(statement, bindIndex, Int32(offset))

        var matches: [FTSMatch] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            matches.append(parseSearchResult(statement: statement!))
        }
        return matches
    }

    /// Mirrors `buildSearchQuery`'s filter clauses exactly (copy, not shared helper — kept in
    /// sync manually since `searchRanking`/`semanticRanking` are structurally different tables)
    /// so a filtered semantic search can't leak unfiltered results.
    private func buildSemanticSearchQuery(filters: SearchFilters) -> String {
        var sql = """
            SELECT
                semanticRanking.rowid, sdf.frameId, f.createdAt, s.bundleID, s.windowName,
                bm25(semanticRanking) as rank,
                f.videoId, f.videoFrameIndex,
                snippet(semanticRanking, -1, '<mark>', '</mark>', '...', 16) AS snippet
            FROM semanticRanking
            JOIN semantic_doc_frame sdf ON semanticRanking.rowid = sdf.docid
            JOIN frame f ON sdf.frameId = f.id
            JOIN segment s ON f.segmentId = s.id
            WHERE semanticRanking MATCH ?
            """

        if filters.startDate != nil {
            sql += " AND f.createdAt >= ?"
        }
        if filters.endDate != nil {
            sql += " AND f.createdAt <= ?"
        }
        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            let placeholders = appBundleIDs.map { _ in "(s.bundleID LIKE ? OR s.windowName LIKE ?)" }.joined(separator: " OR ")
            sql += " AND (\(placeholders))"
        }
        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            let placeholders = excludedAppBundleIDs.map { _ in "(s.bundleID NOT LIKE ? AND s.windowName NOT LIKE ?)" }.joined(separator: " AND ")
            sql += " AND (\(placeholders))"
        }
        if filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.windowName LIKE ?"
        }
        if filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.browserUrl LIKE ?"
        }

        sql += " ORDER BY rank LIMIT ? OFFSET ?"
        return sql
    }

    public func documentFrequency(query: String) async throws -> Int? {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }
        let sql = "SELECT COUNT(*) FROM searchRanking WHERE searchRanking MATCH ?"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: sql, underlying: String(cString: sqlite3_errmsg(db)))
        }
        sqlite3_bind_text(statement, 1, query, -1, SQLITE_TRANSIENT)
        guard sqlite3_step(statement) == SQLITE_ROW else { return nil }
        return Int(sqlite3_column_int64(statement, 0))
    }

    public func getMatchCount(query: String, filters: SearchFilters) async throws -> Int {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }

        // Build count query
        let sql = buildCountQuery(filters: filters)

        var statement: OpaquePointer?
        defer {
            sqlite3_finalize(statement)
        }

        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            let errorMessage = String(cString: sqlite3_errmsg(db))
            Log.error(
                "[FTSManager] Failed to prepare count statement: \(errorMessage). Runtime: \(SQLiteRuntimeDiagnostics.summary(db: db))",
                category: .database
            )
            throw DatabaseError.queryFailed(
                query: sql,
                underlying: errorMessage
            )
        }

        // Bind parameters (similar to search)
        var bindIndex: Int32 = 1

        sqlite3_bind_text(statement, bindIndex, query, -1, SQLITE_TRANSIENT)
        bindIndex += 1

        if let startDate = filters.startDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(startDate))
            bindIndex += 1
        }

        if let endDate = filters.endDate {
            sqlite3_bind_int64(statement, bindIndex, Schema.dateToTimestamp(endDate))
            bindIndex += 1
        }

        // Bind app filter parameters (same as search)
        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            for appID in appBundleIDs {
                let appPattern = "%\(appID)%"
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }

        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            for appID in excludedAppBundleIDs {
                let appPattern = "%\(appID)%"
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
                sqlite3_bind_text(statement, bindIndex, appPattern, -1, SQLITE_TRANSIENT)
                bindIndex += 1
            }
        }

        if let windowNameFilter = filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !windowNameFilter.isEmpty {
            let windowPattern = "%\(windowNameFilter)%"
            sqlite3_bind_text(statement, bindIndex, windowPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        if let browserUrlFilter = filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines),
           !browserUrlFilter.isEmpty {
            let browserPattern = "%\(browserUrlFilter)%"
            sqlite3_bind_text(statement, bindIndex, browserPattern, -1, SQLITE_TRANSIENT)
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return 0
        }

        return Int(sqlite3_column_int(statement, 0))
    }

    public func rebuildIndex() async throws {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }
        guard accessMode == .readWrite else {
            throw DatabaseError.queryFailed(
                query: "searchRanking rebuild",
                underlying: "FTS manager was opened read-only"
            )
        }

        // Rebuild the FTS index from scratch
        let sql = "INSERT INTO searchRanking(searchRanking) VALUES('rebuild');"

        var errorMessage: UnsafeMutablePointer<CChar>?
        defer {
            sqlite3_free(errorMessage)
        }

        guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
            throw DatabaseError.queryFailed(query: sql, underlying: message)
        }
    }

    public func optimizeIndex() async throws {
        guard let db = db else {
            throw DatabaseError.connectionFailed(underlying: "FTS database not initialized")
        }
        guard accessMode == .readWrite else {
            throw DatabaseError.queryFailed(
                query: "searchRanking optimize",
                underlying: "FTS manager was opened read-only"
            )
        }

        // Optimize the FTS index (merge segments)
        let sql = "INSERT INTO searchRanking(searchRanking) VALUES('optimize');"

        var errorMessage: UnsafeMutablePointer<CChar>?
        defer {
            sqlite3_free(errorMessage)
        }

        guard sqlite3_exec(db, sql, nil, nil, &errorMessage) == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? "Unknown error"
            throw DatabaseError.queryFailed(query: sql, underlying: message)
        }
    }

    // MARK: - Private Helpers

    private func buildSearchQuery(filters: SearchFilters) -> String {
        // Rewind-compatible join pattern: searchRanking → doc_segment → frame → segment.
        // PERF: FTS5 must drive this join. The previous form joined a derived table
        // `(SELECT frameId, MAX(docid) FROM doc_segment GROUP BY frameId)` first, which made SQLite
        // scan every frame and do one FTS5 rowid+MATCH lookup per row (~35s on a 157k-frame DB for
        // a query matching 3.5k rows). Keeping "latest doc per frame" as a correlated filter lets
        // MATCH produce the candidates first (~0.1s).
        // FTS table stores content directly (no external content table needed for search)
        var sql = """
            SELECT
                searchRanking.rowid, ds.frameId, f.createdAt, s.bundleID, s.windowName,
                bm25(searchRanking) as rank,
                f.videoId, f.videoFrameIndex,
                snippet(searchRanking, -1, '<mark>', '</mark>', '...', 16) AS snippet
            FROM searchRanking
            JOIN doc_segment ds ON ds.docid = searchRanking.rowid
            JOIN frame f ON ds.frameId = f.id
            JOIN segment s ON f.segmentId = s.id
            WHERE searchRanking MATCH ?
              AND ds.docid = (SELECT MAX(d2.docid) FROM doc_segment d2 WHERE d2.frameId = ds.frameId)
            """

        // Add time filters (using frame.createdAt)
        if filters.startDate != nil {
            sql += " AND f.createdAt >= ?"
        }

        if filters.endDate != nil {
            sql += " AND f.createdAt <= ?"
        }

        // Add app filtering (using segment.bundleID and segment.windowName)
        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            let placeholders = appBundleIDs.map { _ in "(s.bundleID LIKE ? OR s.windowName LIKE ?)" }.joined(separator: " OR ")
            sql += " AND (\(placeholders))"
        }

        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            let placeholders = excludedAppBundleIDs.map { _ in "(s.bundleID NOT LIKE ? AND s.windowName NOT LIKE ?)" }.joined(separator: " AND ")
            sql += " AND (\(placeholders))"
        }

        if filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.windowName LIKE ?"
        }

        if filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.browserUrl LIKE ?"
        }

        sql += " ORDER BY rank LIMIT ? OFFSET ?"

        return sql
    }

    private func buildCountQuery(filters: SearchFilters) -> String {
        // Same join pattern as buildSearchQuery
        var sql = """
            SELECT COUNT(*)
            FROM searchRanking
            JOIN doc_segment ds ON ds.docid = searchRanking.rowid
            JOIN frame f ON ds.frameId = f.id
            JOIN segment s ON f.segmentId = s.id
            WHERE searchRanking MATCH ?
              AND ds.docid = (SELECT MAX(d2.docid) FROM doc_segment d2 WHERE d2.frameId = ds.frameId)
            """

        if filters.startDate != nil {
            sql += " AND f.createdAt >= ?"
        }

        if filters.endDate != nil {
            sql += " AND f.createdAt <= ?"
        }

        if let appBundleIDs = filters.appBundleIDs, !appBundleIDs.isEmpty {
            let placeholders = appBundleIDs.map { _ in "(s.bundleID LIKE ? OR s.windowName LIKE ?)" }.joined(separator: " OR ")
            sql += " AND (\(placeholders))"
        }

        if let excludedAppBundleIDs = filters.excludedAppBundleIDs, !excludedAppBundleIDs.isEmpty {
            let placeholders = excludedAppBundleIDs.map { _ in "(s.bundleID NOT LIKE ? AND s.windowName NOT LIKE ?)" }.joined(separator: " AND ")
            sql += " AND (\(placeholders))"
        }

        if filters.windowNameFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.windowName LIKE ?"
        }

        if filters.browserUrlFilter?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
            sql += " AND s.browserUrl LIKE ?"
        }

        return sql
    }

    private func parseSearchResult(statement: OpaquePointer) -> FTSMatch {
        // Column order from query:
        // searchRanking.rowid, ds.frameId, f.createdAt, s.bundleID, s.windowName, rank, f.videoId, f.videoFrameIndex, snippet

        // Column 0: document id (searchRanking.rowid)
        let documentID = sqlite3_column_int64(statement, 0)

        // Column 1: frame_id (INTEGER from doc_segment.frameId)
        let frameIDValue = sqlite3_column_int64(statement, 1)
        let frameID = FrameID(value: frameIDValue)

        // Column 2: timestamp (frame.createdAt)
        let timestampMs = sqlite3_column_int64(statement, 2)
        let timestamp = Schema.timestampToDate(timestampMs)

        // Column 3: bundleID (segment.bundleID) - use as appName
        var appName: String?
        if let bundleIDText = sqlite3_column_text(statement, 3) {
            appName = String(cString: bundleIDText)
        }

        // Column 4: windowName (segment.windowName)
        var windowName: String?
        if let windowNameText = sqlite3_column_text(statement, 4) {
            windowName = String(cString: windowNameText)
        }

        // Column 5: rank (BM25 score - negative, lower is better)
        let rank = sqlite3_column_double(statement, 5)

        // Column 6: videoId (INTEGER from frame.videoId)
        let videoIDValue = sqlite3_column_int64(statement, 6)
        let videoID = VideoSegmentID(value: videoIDValue)

        // Column 7: videoFrameIndex (INTEGER from frame.videoFrameIndex)
        let frameIndex = Int(sqlite3_column_int(statement, 7))

        // Column 8: snippet generated by SQLite FTS from the already-sanitized indexed text.
        let snippet = sqlite3_column_text(statement, 8).map { String(cString: $0) } ?? ""

        Log.debug("[FTSManager] Parsed FTS result: frameID=\(frameID.value), videoID=\(videoIDValue), frameIndex=\(frameIndex), snippet='\(snippet.prefix(50))...'", category: .database)

        return FTSMatch(
            documentID: documentID,
            frameID: frameID,
            timestamp: timestamp,
            snippet: snippet,
            rank: rank,
            appName: appName,
            windowName: windowName,
            videoID: videoID,
            frameIndex: frameIndex
        )
    }
}
