import Foundation
import SQLCipher
import Shared

/// Writes a copy of a Retrace database that both this fork and the official app can open.
///
/// Migrations V1-V19 are the same in both apps. From V20 on, the same version numbers mean different
/// things, so neither app can safely open the other's database. The copy is rolled back to V19, and
/// whichever app opens it next upgrades it with its own migrations.
///
/// The source is only ever opened read-only.
public enum SharedSchemaCopy {
    /// Newest schema version that is identical in both apps.
    public static let sharedVersion = 19
    /// Newest official schema this code knows how to roll back (haseab/retrace, December 2026).
    static let newestKnownOfficialVersion = 22

    public enum Layout: String, Sendable { case shared, fork, official }

    public struct Report: Sendable {
        public let sourceLayout: Layout
        public let sourceVersion: Int
        /// Rows in each table that was kept. Checked to be the same in the source snapshot and the copy.
        public let keptRows: [String: Int64]
        /// Rows in each table that was left out.
        public let droppedRows: [String: Int64]
        /// Official-app frames of a display the user was not looking at. This fork shows them in line with the rest.
        public let secondaryDisplayFrames: Int64
    }

    public enum CopyError: LocalizedError, Equatable {
        case sourceUnreadable(String)
        case destinationExists(String)
        case unknownVersion(layout: Layout, version: Int, newestKnown: Int)
        case tooOld(version: Int)
        case notEnoughSpace(neededBytes: Int64, freeBytes: Int64)
        case verificationFailed(String)
        case sqlite(String)

        public var errorDescription: String? {
            switch self {
            case .sourceUnreadable(let reason):
                return "Cannot read the source database (missing, encrypted, or not a Retrace database): \(reason)"
            case .destinationExists(let path):
                return "\(path) already exists; choose a new file"
            case .unknownVersion(let layout, let version, let newestKnown):
                return "The source uses \(layout.rawValue) schema \(version), but only versions up to \(newestKnown) are understood"
            case .tooOld(let version):
                return "The source uses schema \(version); open it once in either app to bring it to \(SharedSchemaCopy.sharedVersion)"
            case .notEnoughSpace(let needed, let free):
                return "Not enough disk space: about \(needed / 1_000_000) MB needed, \(free / 1_000_000) MB free"
            case .verificationFailed(let reason):
                return "The copy did not pass its checks and was deleted: \(reason)"
            case .sqlite(let message):
                return "SQLite error: \(message)"
            }
        }
    }

    // Everything each app added after V19. Tables take their own indexes and triggers with them.
    private static let forkTables = [
        "semanticRanking", "semantic_doc_frame", "semantic_index_requests",
        "entity_association", "entity_mention", "episode_frame", "keyframe_vector_metadata",
        "memory_entity", "cognitive_episode",
        "input_event_ax", "input_event",
        "archive_embedding", "archive_membership", "archive_bucket"
    ]
    private static let officialTables = ["frame_embedding", "image_embedding_activity", "display_session", "display"]
    /// The official app's vector index: virtual tables from an SQLite extension this app does not have,
    /// plus ordinary helper tables whose names all start with `vec1_`.
    private static let vectorIndexTables = ["vec1_text", "vec1_image"]
    private static let vectorIndexPrefix = "vec1_"
    private static let addedTriggers = [
        "frame_embedding_after_frame_delete", "frame_embedding_after_frame_marked_deleted",
        "frame_embedding_after_document_delete"
    ]
    private static let addedIndexes = [
        "idx_frame_semantic_pending", "idx_frame_semantic_queue",
        "idx_frame_displayid_createdat", "idx_frame_isfocused_createdat", "idx_video_unfinalized_display"
    ]
    // SQLite column names ignore case, so `displayId` also covers the official `displayID`.
    private static let addedColumns = [
        "frame": ["semanticStatus", "semanticIndexedAt", "semanticRetryCount", "displayId", "isFocused"],
        "video": ["displayID"]
    ]

    public static func write(
        from sourcePath: String,
        to destinationPath: String,
        freeBytes: Int64? = nil
    ) async throws -> Report {
        let files = FileManager.default
        guard !files.fileExists(atPath: destinationPath) else { throw CopyError.destinationExists(destinationPath) }
        guard files.fileExists(atPath: sourcePath) else { throw CopyError.sourceUnreadable("no such file") }

        let sourceBytes = ["", "-wal"].reduce(Int64(0)) { total, suffix in
            total + (((try? files.attributesOfItem(atPath: sourcePath + suffix))?[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let directory = URL(fileURLWithPath: destinationPath).deletingLastPathComponent()
        let free = try freeBytes ?? directory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage ?? 0
        // Two full copies exist for a moment: the working file and the compacted result.
        let needed = sourceBytes * 2 + 500_000_000
        guard free >= needed else { throw CopyError.notEnoughSpace(neededBytes: needed, freeBytes: free) }

        let working = destinationPath + ".working"
        let finished = destinationPath + ".unverified"
        defer { for path in [working, working + "-journal", finished, finished + "-journal"] { try? files.removeItem(atPath: path) } }
        for path in [working, finished] where files.fileExists(atPath: path) { try files.removeItem(atPath: path) }

        let (layout, version) = try snapshot(sourcePath, into: working)
        let report = try rollBack(working, layout: layout, version: version, compactInto: finished)
        try await verify(finished, against: report)
        try files.moveItem(atPath: finished, toPath: destinationPath)
        return report
    }

    // MARK: - Steps

    private static func snapshot(_ source: String, into working: String) throws -> (Layout, Int) {
        let db = try open(source, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(db) }
        let version: Int
        do {
            guard try tableNames(db).isSuperset(of: ["schema_migrations", "frame", "video", "segment"]) else {
                throw CopyError.sourceUnreadable("it has no Retrace tables")
            }
            version = Int(try scalar(db, "SELECT COALESCE(MAX(version), 0) FROM schema_migrations"))
        } catch CopyError.sqlite(let message) {
            throw CopyError.sourceUnreadable(message)
        }
        guard version >= sharedVersion else { throw CopyError.tooOld(version: version) }

        let layout: Layout = version == sharedVersion ? .shared
            : try tableNames(db).contains("semantic_doc_frame") ? .fork : .official
        let newestKnown = layout == .official
            ? newestKnownOfficialVersion
            : MigrationRunner.makeAllMigrations().map(\.version).max() ?? sharedVersion
        guard version <= newestKnown else {
            throw CopyError.unknownVersion(layout: layout, version: version, newestKnown: newestKnown)
        }
        // A read transaction, so this is a consistent snapshot even while the app is recording.
        try execute(db, "VACUUM INTO \(quoted(working))")
        return (layout, version)
    }

    private static func rollBack(_ path: String, layout: Layout, version: Int, compactInto finished: String) throws -> Report {
        let db = try open(path, flags: SQLITE_OPEN_READWRITE)
        defer { sqlite3_close(db) }
        try execute(db, "PRAGMA foreign_keys = OFF")

        try forgetVectorIndex(db)
        let existing = try tableNames(db)
        let dropped = (forkTables + officialTables).filter(existing.contains)
            + existing.filter { $0.hasPrefix(vectorIndexPrefix) }.sorted()
        // The bookkeeping rows change on purpose. FTS shadow tables are covered by their main table.
        let kept = existing.filter { name in
            name != "schema_migrations" && !name.hasPrefix("sqlite_") && !name.hasPrefix(vectorIndexPrefix)
                && !(forkTables + officialTables).contains { name == $0 || name.hasPrefix($0 + "_") }
        }
        let droppedRows = try rowCounts(db, dropped)
        let keptRows = try rowCounts(db, kept.sorted())
        let secondary = try columnNames(db, "frame").contains("isfocused")
            ? try scalar(db, "SELECT COUNT(*) FROM frame WHERE isFocused = 0") : 0

        try execute(db, "BEGIN IMMEDIATE")
        for name in addedTriggers { try execute(db, "DROP TRIGGER IF EXISTS \(name)") }
        for name in addedIndexes { try execute(db, "DROP INDEX IF EXISTS \(name)") }
        for name in dropped { try execute(db, "DROP TABLE \(name)") }
        for (table, columns) in addedColumns {
            let present = try columnNames(db, table)
            for column in columns where present.contains(column.lowercased()) {
                try execute(db, "ALTER TABLE \(table) DROP COLUMN \(column)")
            }
        }
        // The official V20 narrows this index; restore the V1 form.
        try execute(db, "DROP INDEX IF EXISTS idx_frame_processing_status")
        try execute(db, "CREATE INDEX idx_frame_processing_status ON frame(processingStatus)")
        try execute(db, "DELETE FROM schema_migrations WHERE version > \(sharedVersion)")
        try execute(db, "COMMIT")
        // Compacting into a new file also leaves no dropped content behind in free pages.
        try execute(db, "VACUUM INTO \(quoted(finished))")

        return Report(
            sourceLayout: layout, sourceVersion: version, keptRows: keptRows,
            droppedRows: droppedRows, secondaryDisplayFrames: secondary
        )
    }

    /// SQLite cannot drop a virtual table without its extension. These entries own no pages (their data is in
    /// ordinary helper tables, dropped with the rest), so removing them from the schema is all a drop would do.
    private static func forgetVectorIndex(_ db: OpaquePointer) throws {
        let names = vectorIndexTables.map(quoted).joined(separator: ", ")
        try execute(db, "PRAGMA writable_schema = ON")
        try execute(db, "DELETE FROM sqlite_master WHERE type = 'table' AND rootpage = 0 AND name IN (\(names))")
        // RESET also makes this connection reload the schema.
        try execute(db, "PRAGMA writable_schema = RESET")
    }

    /// Checks the copy against a database freshly built from the shared migrations.
    private static func verify(_ path: String, against report: Report) async throws {
        let db = try open(path, flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(db) }

        let check = try text(db, "PRAGMA quick_check(1)")
        guard check == "ok" else { throw CopyError.verificationFailed(check) }
        guard try scalar(db, "SELECT MAX(version) FROM schema_migrations") == Int64(sharedVersion) else {
            throw CopyError.verificationFailed("wrong schema version")
        }
        let counts = try rowCounts(db, report.keptRows.keys.sorted())
        if let table = counts.keys.sorted().first(where: { counts[$0] != report.keptRows[$0] }) {
            throw CopyError.verificationFailed("row count of \(table) changed")
        }

        let reference = try open(":memory:", flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        defer { sqlite3_close(reference) }
        try await MigrationRunner(db: reference).runMigrations(through: sharedVersion)
        let expected = try schemaObjects(reference), actual = try schemaObjects(db)
        if let missing = expected.subtracting(actual).sorted().first {
            throw CopyError.verificationFailed("missing \(missing)")
        }
        // Extra columns could break either app's next migration. Extra tables cannot: both ignore them.
        for table in try tableNames(reference) {
            if let extra = try columnNames(db, table).subtracting(columnNames(reference, table)).sorted().first {
                throw CopyError.verificationFailed("unexpected column \(table).\(extra)")
            }
        }
    }

    // MARK: - SQLite helpers

    private static func open(_ path: String, flags: Int32) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, flags, nil) == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open \(path)"
            sqlite3_close(db)
            throw CopyError.sqlite(message)
        }
        sqlite3_busy_timeout(db, 10_000)
        return db
    }

    private static func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw CopyError.sqlite("\(String(cString: sqlite3_errmsg(db))) in: \(sql.prefix(80))")
        }
    }

    /// First column of every row, as text.
    private static func rows(_ db: OpaquePointer, _ sql: String) throws -> [String] {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
            throw CopyError.sqlite(String(cString: sqlite3_errmsg(db)))
        }
        var result: [String] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? "")
            case SQLITE_DONE: return result
            default: throw CopyError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
        }
    }

    private static func text(_ db: OpaquePointer, _ sql: String) throws -> String { try rows(db, sql).first ?? "" }
    private static func scalar(_ db: OpaquePointer, _ sql: String) throws -> Int64 { Int64(try text(db, sql)) ?? 0 }
    private static func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "''") + "'" }

    private static func tableNames(_ db: OpaquePointer) throws -> Set<String> {
        Set(try rows(db, "SELECT name FROM sqlite_master WHERE type = 'table'"))
    }

    private static func columnNames(_ db: OpaquePointer, _ table: String) throws -> Set<String> {
        Set(try rows(db, "SELECT lower(name) FROM pragma_table_info(\(quoted(table)))"))
    }

    private static func rowCounts(_ db: OpaquePointer, _ tables: [String]) throws -> [String: Int64] {
        try tables.reduce(into: [:]) { $0[$1] = try scalar(db, "SELECT COUNT(*) FROM \"\($1)\"") }
    }

    private static func schemaObjects(_ db: OpaquePointer) throws -> Set<String> {
        let named = try rows(db, "SELECT type || ' ' || name FROM sqlite_master WHERE name NOT LIKE 'sqlite_%'")
        let columns = try tableNames(db).flatMap { table in
            try columnNames(db, table).map { "column \(table).\($0)" }
        }
        return Set(named + columns)
    }
}
