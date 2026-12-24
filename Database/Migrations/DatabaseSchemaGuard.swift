import Foundation
import SQLCipher
import Shared

// MARK: - Schema Compatibility Error

/// Raised when a database cannot be opened by this build because its schema bookkeeping says it was
/// written by a *newer* Retrace than the one running (an app downgrade, or two installs sharing a
/// storage root). Opening it anyway would let older code read and write tables it does not understand,
/// so `DatabaseManager.initialize()` refuses before it changes anything.
///
/// Typed and Database-local on purpose: the App layer matches on it to show a "update Retrace" prompt
/// instead of a generic open failure. The database file is never modified when this is thrown.
public enum DatabaseSchemaError: Error, LocalizedError, Sendable, Equatable {
    /// `databaseVersion` is the highest version recorded in `schema_migrations`; `appLatestVersion` is the
    /// newest migration this build knows; `unknownVersions` lists every recorded version this build lacks.
    case schemaNewerThanApp(databaseVersion: Int, appLatestVersion: Int, unknownVersions: [Int])

    public var errorDescription: String? {
        switch self {
        case .schemaNewerThanApp(let databaseVersion, let appLatestVersion, _):
            return "This Retrace database uses schema v\(databaseVersion), but this version of Retrace only supports up to v\(appLatestVersion). Update Retrace to open it. The database was left unchanged."
        }
    }
}

// MARK: - Schema Inspection

/// Read-only snapshot of a database's migration bookkeeping.
struct SchemaInspection: Sendable, Equatable {
    /// False for a brand-new (or non-Retrace) database that has no `schema_migrations` table yet.
    let hasMigrationsTable: Bool
    /// Every version recorded in `schema_migrations`, ascending.
    let appliedVersions: [Int]

    /// Highest applied version, or 0 for a database that has never been migrated.
    var currentVersion: Int { appliedVersions.last ?? 0 }
}

extension MigrationRunner {

    /// Highest migration version this build knows how to apply.
    static var latestKnownVersion: Int {
        makeAllMigrations().map(\.version).max() ?? 0
    }

    /// Reads `schema_migrations` without creating, altering or writing anything.
    ///
    /// Deliberately goes through `sqlite_master` first so that inspecting a database that has no
    /// bookkeeping table yet does not need `CREATE TABLE IF NOT EXISTS` (a write).
    static func inspectSchema(db: OpaquePointer) throws -> SchemaInspection {
        let existsSQL = "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'schema_migrations' LIMIT 1;"
        var existsStatement: OpaquePointer?
        defer { sqlite3_finalize(existsStatement) }

        guard sqlite3_prepare_v2(db, existsSQL, -1, &existsStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: existsSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        let existsRC = sqlite3_step(existsStatement)
        guard existsRC == SQLITE_ROW || existsRC == SQLITE_DONE else {
            throw DatabaseError.queryFailed(query: existsSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }
        guard existsRC == SQLITE_ROW else {
            return SchemaInspection(hasMigrationsTable: false, appliedVersions: [])
        }

        let versionsSQL = "SELECT version FROM schema_migrations ORDER BY version;"
        var versionsStatement: OpaquePointer?
        defer { sqlite3_finalize(versionsStatement) }

        guard sqlite3_prepare_v2(db, versionsSQL, -1, &versionsStatement, nil) == SQLITE_OK else {
            throw DatabaseError.queryFailed(query: versionsSQL, underlying: String(cString: sqlite3_errmsg(db)))
        }

        var versions: [Int] = []
        while true {
            let rc = sqlite3_step(versionsStatement)
            if rc == SQLITE_ROW {
                versions.append(Int(sqlite3_column_int64(versionsStatement, 0)))
            } else if rc == SQLITE_DONE {
                break
            } else {
                throw DatabaseError.queryFailed(query: versionsSQL, underlying: String(cString: sqlite3_errmsg(db)))
            }
        }
        return SchemaInspection(hasMigrationsTable: true, appliedVersions: versions)
    }

    /// Inspects the schema and refuses a database that records any migration this build does not know.
    ///
    /// The previous check compared only `MAX(version)` against nothing at all (the runner simply applied
    /// "versions above the max"), so a newer database was silently opened and then written to by older
    /// code. Checking the *set* also catches a hole-y table (an unknown version below the max).
    @discardableResult
    static func checkSchemaCompatibility(db: OpaquePointer) throws -> SchemaInspection {
        let inspection = try inspectSchema(db: db)
        let known = Set(makeAllMigrations().map(\.version))
        let unknown = inspection.appliedVersions.filter { !known.contains($0) }
        if !unknown.isEmpty {
            throw DatabaseSchemaError.schemaNewerThanApp(
                databaseVersion: inspection.currentVersion,
                appLatestVersion: latestKnownVersion,
                unknownVersions: unknown
            )
        }
        return inspection
    }
}
