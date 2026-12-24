import XCTest
import Foundation
import SQLCipher
@testable import Database

// ╔══════════════════════════════════════════════════════════════════════════════╗
// ║                         MIGRATION SAFETY TESTS                               ║
// ║                                                                              ║
// ║  Real temp-file SQLite / SQLCipher databases (never the live Retrace data):  ║
// ║  • a database written by a NEWER build is refused and left byte-identical    ║
// ║  • a pre-migration backup is taken only when migrations are pending          ║
// ║  • backups are pruned to the newest N, skipped (not fatal) on low disk       ║
// ║  • a backup of an encrypted database stays encrypted and includes WAL data   ║
// ╚══════════════════════════════════════════════════════════════════════════════╝

final class MigrationSafetyTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("RetraceMigrationSafetyTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Newer-schema guard

    func testNewerSchemaDatabaseIsRefusedAndLeftUntouched() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        let latest = MigrationRunner.latestKnownVersion
        let raw = try openRaw(dbURL.path)
        try exec(raw, "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_at INTEGER);")
        try exec(raw, "CREATE TABLE marker (id INTEGER PRIMARY KEY, note TEXT);")
        try exec(raw, "INSERT INTO marker (note) VALUES ('from the future');")
        for version in 1...(latest + 2) {
            try exec(raw, "INSERT INTO schema_migrations (version, applied_at) VALUES (\(version), 0);")
        }
        try exec(raw, "PRAGMA wal_checkpoint(TRUNCATE);")
        sqlite3_close(raw)

        let before = try Data(contentsOf: dbURL)
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)
        let manager = DatabaseManager(
            databasePath: dbURL.path,
            storageRootPath: root.path,
            safety: DatabaseSafetyConfiguration(
                preMigrationBackup: PreMigrationBackupConfiguration(backupDirectory: backupDir),
                bootQuickCheckDelay: nil,
                passiveCheckpointInterval: nil
            )
        )

        do {
            try await manager.initialize()
            XCTFail("a database with unknown newer migrations must not open")
        } catch let error as DatabaseSchemaError {
            XCTAssertEqual(
                error,
                .schemaNewerThanApp(
                    databaseVersion: latest + 2,
                    appLatestVersion: latest,
                    unknownVersions: [latest + 1, latest + 2]
                )
            )
        }

        let isReady = await manager.isReady()
        XCTAssertFalse(isReady)
        XCTAssertEqual(try Data(contentsOf: dbURL), before, "refused database file must be byte-identical")
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDir.path), "no backup for a refused database")

        // Re-open raw: bookkeeping and journal mode are exactly as left (the guard runs before pragmas).
        let check = try openRaw(dbURL.path)
        defer { sqlite3_close(check) }
        XCTAssertEqual(try scalarInt(check, "SELECT COUNT(*) FROM schema_migrations;"), Int64(latest + 2))
        XCTAssertEqual(try scalarText(check, "PRAGMA journal_mode;"), "wal")
    }

    func testGuardIgnoresDatabasesWithoutBookkeepingAndCurrentDatabases() throws {
        // A brand-new file has no schema_migrations table: inspection must not create one.
        let fresh = try openRaw(root.appendingPathComponent("fresh.db").path)
        defer { sqlite3_close(fresh) }
        let inspection = try MigrationRunner.checkSchemaCompatibility(db: fresh)
        XCTAssertFalse(inspection.hasMigrationsTable)
        XCTAssertEqual(inspection.currentVersion, 0)
        XCTAssertEqual(try scalarInt(fresh, "SELECT COUNT(*) FROM sqlite_master WHERE name = 'schema_migrations';"), 0)
    }

    // MARK: - Pre-migration backup (DatabaseManager level)

    func testPendingMigrationCreatesBackupOfPreMigrationState() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        let latest = try await makeDatabaseBehindByOneMigration(at: dbURL)
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)

        let manager = makeManager(dbURL, backupDir: backupDir)
        try await manager.initialize()
        defer { Task { try? await manager.close() } }

        let backups = try backupFiles(in: backupDir)
        XCTAssertEqual(backups.count, 1)
        let name = try XCTUnwrap(backups.first)
        XCTAssertTrue(name.hasPrefix("pre-migration-"))
        XCTAssertTrue(name.hasSuffix("-v\(latest - 1)-to-v\(latest).sqlite"), name)

        // The backup is the PRE-migration state: marker row present, version one behind.
        let backup = try openRaw(backupDir.appendingPathComponent(name).path)
        defer { sqlite3_close(backup) }
        XCTAssertEqual(try scalarInt(backup, "SELECT MAX(version) FROM schema_migrations;"), Int64(latest - 1))
        XCTAssertEqual(try scalarText(backup, "SELECT note FROM marker LIMIT 1;"), "before upgrade")

        // The live database was migrated and the outcome recorded as a metric.
        let live = try openRaw(dbURL.path)
        defer { sqlite3_close(live) }
        XCTAssertEqual(try scalarInt(live, "SELECT MAX(version) FROM schema_migrations;"), Int64(latest))
        XCTAssertEqual(try scalarInt(live, "SELECT COUNT(*) FROM daily_metrics WHERE metricType = 'db_backup_created';"), 1)
    }

    func testBackupsArePrunedToNewestTwo() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)
        _ = try await makeDatabaseBehindByOneMigration(at: dbURL)

        var seen: [String] = []
        for cycle in 0..<3 {
            let manager = makeManager(dbURL, backupDir: backupDir)
            try await manager.initialize()
            try await manager.close()
            let names = try backupFiles(in: backupDir)
            seen.append(contentsOf: names.filter { !seen.contains($0) })
            XCTAssertLessThanOrEqual(names.count, 2, "cycle \(cycle)")

            // Roll the version bookkeeping back so the next open has a migration pending again.
            let raw = try openRaw(dbURL.path)
            try exec(raw, "DELETE FROM schema_migrations WHERE version = \(MigrationRunner.latestKnownVersion);")
            try exec(raw, "PRAGMA wal_checkpoint(TRUNCATE);")
            sqlite3_close(raw)
            // Backups sort by their UTC second stamp; make sure cycles land in distinct seconds is not
            // required (a collision gets a numeric suffix), so no sleep here.
        }

        let remaining = try backupFiles(in: backupDir)
        XCTAssertEqual(remaining.count, 2)
        XCTAssertEqual(seen.count, 3, "three backups were created over three cycles")
        // The oldest of the three is the one that was pruned.
        XCTAssertFalse(remaining.contains(seen[0]))
        XCTAssertTrue(remaining.contains(seen[1]) && remaining.contains(seen[2]))
    }

    func testLowDiskSkipsBackupButStillMigrates() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        let latest = try await makeDatabaseBehindByOneMigration(at: dbURL)
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)

        let manager = makeManager(dbURL, backupDir: backupDir, freeBytes: 1)
        try await manager.initialize()
        defer { Task { try? await manager.close() } }

        XCTAssertTrue(try backupFiles(in: backupDir).isEmpty)
        let live = try openRaw(dbURL.path)
        defer { sqlite3_close(live) }
        XCTAssertEqual(try scalarInt(live, "SELECT MAX(version) FROM schema_migrations;"), Int64(latest),
                       "a skipped backup must not block the migration")
        let metadata = try scalarText(live, "SELECT metadata FROM daily_metrics WHERE metricType = 'db_backup_skipped';")
        XCTAssertTrue(metadata.contains("\"reason\":\"low_disk\""), metadata)
    }

    func testUpToDateDatabaseTakesNoBackup() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        _ = try await makeDatabaseBehindByOneMigration(at: dbURL)
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)

        let first = makeManager(dbURL, backupDir: backupDir)
        try await first.initialize()
        try await first.close()
        let afterFirst = try backupFiles(in: backupDir)

        let second = makeManager(dbURL, backupDir: backupDir)
        try await second.initialize()
        try await second.close()
        XCTAssertEqual(try backupFiles(in: backupDir), afterFirst, "no pending migrations means no new backup")
    }

    func testFreshDatabaseTakesNoBackup() async throws {
        let dbURL = root.appendingPathComponent("retrace.db")
        let backupDir = root.appendingPathComponent("backups", isDirectory: true)
        let manager = makeManager(dbURL, backupDir: backupDir)
        try await manager.initialize()
        try await manager.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDir.path))
    }

    // MARK: - Backup primitive: SQLCipher + WAL

    func testBackupOfEncryptedDatabaseStaysEncryptedAndIncludesWALContent() async throws {
        let keyHex = String(repeating: "ab", count: 32)
        let dbURL = root.appendingPathComponent("encrypted.db")
        let raw = try openRaw(dbURL.path, keyHex: keyHex)
        defer { sqlite3_close(raw) }
        // Keep everything in the WAL: no auto-checkpoint, never checkpoint manually.
        try exec(raw, "PRAGMA wal_autocheckpoint = 0;")
        try exec(raw, "CREATE TABLE schema_migrations (version INTEGER PRIMARY KEY, applied_at INTEGER);")
        try exec(raw, "INSERT INTO schema_migrations (version, applied_at) VALUES (7, 0);")
        try exec(raw, "CREATE TABLE secret (id INTEGER PRIMARY KEY, body TEXT);")
        try exec(raw, "INSERT INTO secret (body) VALUES ('wal-resident confidential row');")
        XCTAssertGreaterThan(fileSize(dbURL.path + "-wal"), 0, "precondition: data lives in the WAL")

        let backupDir = root.appendingPathComponent("backups", isDirectory: true)
        let outcome = await PreMigrationBackup.run(
            source: raw,
            databaseURL: dbURL,
            keyHex: keyHex,
            fromVersion: 7,
            toVersion: 8,
            configuration: PreMigrationBackupConfiguration(backupDirectory: backupDir, freeSpaceProvider: { _ in Int64.max })
        )
        guard case .created(let backupURL, _, _, _) = outcome else {
            return XCTFail("expected a created backup, got \(outcome)")
        }

        // 1. Not plaintext on disk.
        let header = try Data(contentsOf: backupURL).prefix(16)
        XCTAssertNotEqual(header, Data("SQLite format 3\0".utf8))

        // 2. Unreadable without the key.
        let keyless = try openRaw(backupURL.path, journalWAL: false)
        XCTAssertNotEqual(sqlite3_exec(keyless, "SELECT COUNT(*) FROM sqlite_master;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(keyless)

        // 3. Readable with the key and contains the WAL-resident row.
        let keyed = try openRaw(backupURL.path, keyHex: keyHex, journalWAL: false)
        defer { sqlite3_close(keyed) }
        XCTAssertEqual(try scalarText(keyed, "SELECT body FROM secret;"), "wal-resident confidential row")
        XCTAssertEqual(try scalarInt(keyed, "SELECT MAX(version) FROM schema_migrations;"), 7)
    }

    func testPrunePreservesNewestAndRemovesPartials() throws {
        let dir = root.appendingPathComponent("prune", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let names = [
            "pre-migration-20260101T000000000Z-v1-to-v2.sqlite",
            "pre-migration-20260102T000000000Z-v2-to-v3.sqlite",
            "pre-migration-20260103T000000000Z-v3-to-v4.sqlite",
            "pre-migration-20260104T000000000Z-v4-to-v5.sqlite.partial",
            "unrelated.sqlite"
        ]
        for name in names {
            try Data("x".utf8).write(to: dir.appendingPathComponent(name))
        }
        let removed = PreMigrationBackup.prune(in: dir, keeping: 2)
        XCTAssertEqual(removed, 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(left, [
            "pre-migration-20260102T000000000Z-v2-to-v3.sqlite",
            "pre-migration-20260103T000000000Z-v3-to-v4.sqlite",
            "unrelated.sqlite"
        ])
    }

    // MARK: - Helpers

    private func makeManager(_ dbURL: URL, backupDir: URL, freeBytes: Int64 = Int64.max) -> DatabaseManager {
        DatabaseManager(
            databasePath: dbURL.path,
            storageRootPath: root.path,
            safety: DatabaseSafetyConfiguration(
                preMigrationBackup: PreMigrationBackupConfiguration(
                    backupDirectory: backupDir,
                    freeSpaceProvider: { _ in freeBytes }
                ),
                bootQuickCheckDelay: nil,
                passiveCheckpointInterval: nil
            )
        )
    }

    /// Builds a real on-disk database migrated through the full chain, then rewinds the bookkeeping by one
    /// version (the latest migration's migrate() is idempotent: V24 uses IF NOT EXISTS / hasColumn guards) and adds a marker row, so the next open has exactly one
    /// migration pending on a non-empty database. Returns the latest known version.
    private func makeDatabaseBehindByOneMigration(at url: URL) async throws -> Int {
        let raw = try openRaw(url.path)
        defer { sqlite3_close(raw) }
        try await MigrationRunner(db: raw).runMigrations()
        let latest = MigrationRunner.latestKnownVersion
        try exec(raw, "CREATE TABLE marker (id INTEGER PRIMARY KEY, note TEXT);")
        try exec(raw, "INSERT INTO marker (note) VALUES ('before upgrade');")
        try exec(raw, "DELETE FROM schema_migrations WHERE version = \(latest);")
        try exec(raw, "PRAGMA wal_checkpoint(TRUNCATE);")
        return latest
    }

    private func backupFiles(in directory: URL) throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasSuffix(".sqlite") }
            .sorted()
    }

    private func openRaw(_ path: String, keyHex: String? = nil, journalWAL: Bool = true) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK, let db else {
            throw NSError(domain: "MigrationSafetyTests", code: 1)
        }
        if let keyHex { try exec(db, "PRAGMA key = \"x'\(keyHex)'\";") }
        if journalWAL { try exec(db, "PRAGMA journal_mode = WAL;") }
        return db
    }

    private func exec(_ db: OpaquePointer, _ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        defer { sqlite3_free(message) }
        guard sqlite3_exec(db, sql, nil, nil, &message) == SQLITE_OK else {
            throw NSError(domain: "MigrationSafetyTests", code: 2, userInfo: [
                NSLocalizedDescriptionKey: message.map { String(cString: $0) } ?? sql
            ])
        }
    }

    private func scalarInt(_ db: OpaquePointer, _ sql: String) throws -> Int64 {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: "MigrationSafetyTests", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return sqlite3_column_int64(statement, 0)
    }

    private func scalarText(_ db: OpaquePointer, _ sql: String) throws -> String {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW,
              let text = sqlite3_column_text(statement, 0) else {
            throw NSError(domain: "MigrationSafetyTests", code: 4, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return String(cString: text)
    }

    private func fileSize(_ path: String) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: path)[.size]) as? NSNumber)?.int64Value ?? 0
    }
}
