import XCTest
import Foundation
import SQLCipher
import Shared
@testable import Database

final class SharedSchemaCopyTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("SharedSchemaCopy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: directory) }

    func testForkDatabaseBecomesSharedAndUpgradesAgainWithoutLosingRecordings() async throws {
        let source = path("fork.db"), copy = path("copy.db")
        try await makeDatabase(source, through: .max)
        try exec(source, """
            UPDATE frame SET semanticStatus = 2, displayId = 1;
            INSERT INTO semanticRanking(rowid, description) VALUES (1, 'secretdescription');
            INSERT INTO semantic_doc_frame(docid, frameId, createdAt) VALUES (1, 1, 1000);
            """)

        let report = try await SharedSchemaCopy.write(from: source, to: copy, freeBytes: .max)

        XCTAssertEqual(report.sourceLayout, .fork)
        XCTAssertEqual(report.keptRows["frame"], 2)
        XCTAssertEqual(report.droppedRows["semantic_doc_frame"], 1)
        XCTAssertEqual(try query(copy, "SELECT MAX(version) FROM schema_migrations"), "19")
        XCTAssertEqual(try query(copy, "SELECT COUNT(*) FROM searchRanking WHERE searchRanking MATCH 'hello'"), "1")
        XCTAssertEqual(try query(copy, "SELECT name FROM tag WHERE name = 'keepme'"), "keepme")
        // Dropped AI descriptions must not linger in the file's free pages.
        XCTAssertNil(try Data(contentsOf: URL(fileURLWithPath: copy)).range(of: Data("secretdescription".utf8)))
        // The source keeps everything.
        XCTAssertEqual(try query(source, "SELECT COUNT(*) FROM semantic_doc_frame"), "1")

        // This app can take the copy back: its own migrations run again on top.
        try await migrate(copy)
        XCTAssertEqual(try query(copy, "SELECT COUNT(*) FROM frame WHERE semanticStatus = 0"), "2")
    }

    func testOfficialDatabaseBecomesSharedAndUpgradesToThisFork() async throws {
        let source = path("official.db"), copy = path("copy.db")
        try await makeDatabase(source, through: SharedSchemaCopy.sharedVersion)
        // The official app's V20-V22, as published in haseab/retrace.
        try exec(source, """
            DROP INDEX idx_frame_processing_status;
            CREATE INDEX idx_frame_processing_status ON frame(processingStatus) WHERE processingStatus != 2;
            ALTER TABLE frame ADD COLUMN displayID INTEGER NOT NULL DEFAULT 0;
            ALTER TABLE frame ADD COLUMN isFocused INTEGER NOT NULL DEFAULT 1;
            ALTER TABLE video ADD COLUMN displayID INTEGER NOT NULL DEFAULT 0;
            CREATE INDEX idx_frame_displayid_createdat ON frame(displayID, createdAt);
            CREATE INDEX idx_frame_isfocused_createdat ON frame(isFocused, createdAt);
            CREATE INDEX idx_video_unfinalized_display ON video(displayID, width, height, processingState) WHERE processingState = 1;
            CREATE TABLE display (displayID INTEGER PRIMARY KEY, name TEXT NOT NULL, lastSeenAt INTEGER NOT NULL);
            CREATE TABLE display_session (id INTEGER PRIMARY KEY AUTOINCREMENT, displayID INTEGER NOT NULL, connectedAt INTEGER NOT NULL,
                disconnectedAt INTEGER, FOREIGN KEY (displayID) REFERENCES display(displayID) ON DELETE CASCADE);
            CREATE TABLE frame_embedding (frameId INTEGER NOT NULL REFERENCES frame(id) ON DELETE CASCADE, kind INTEGER NOT NULL,
                state INTEGER NOT NULL DEFAULT 0, docid INTEGER NOT NULL, model TEXT NOT NULL, updatedAt INTEGER NOT NULL DEFAULT 0,
                vector BLOB NOT NULL, PRIMARY KEY (frameId, kind)) WITHOUT ROWID;
            CREATE TRIGGER frame_embedding_after_frame_delete AFTER DELETE ON frame
                BEGIN DELETE FROM frame_embedding WHERE frameId = OLD.id; END;
            CREATE TRIGGER frame_embedding_after_frame_marked_deleted AFTER UPDATE OF rewritePurpose ON frame WHEN NEW.rewritePurpose = 'deletion'
                BEGIN DELETE FROM frame_embedding WHERE frameId = NEW.id; END;
            CREATE TRIGGER frame_embedding_after_document_delete AFTER DELETE ON doc_segment WHEN OLD.frameId IS NOT NULL
                BEGIN DELETE FROM frame_embedding WHERE frameId = OLD.frameId; END;
            CREATE TABLE vec1_member (kind INTEGER, frameId INTEGER, PRIMARY KEY(kind, frameId)) WITHOUT ROWID;
            CREATE TABLE vec1_text_config (id INTEGER PRIMARY KEY, val ANY);
            CREATE TRIGGER vec1_text_insert AFTER INSERT ON frame_embedding BEGIN
                INSERT INTO vec1_member(kind, frameId) VALUES (NEW.kind, NEW.frameId); END;
            CREATE TRIGGER vec1_text_add AFTER INSERT ON vec1_member BEGIN
                INSERT INTO vec1_text(rowid, vector) VALUES (NEW.frameId, x'00'); END;
            -- A virtual table whose extension is not loaded, as this app sees the official vector index.
            PRAGMA writable_schema = ON;
            INSERT INTO sqlite_master(type, name, tbl_name, rootpage, sql)
                VALUES ('table', 'vec1_text', 'vec1_text', 0, 'CREATE VIRTUAL TABLE vec1_text USING vec1(vector)');
            PRAGMA writable_schema = OFF;
            INSERT INTO display VALUES (7, 'Studio Display', 1);
            UPDATE frame SET displayID = 7, isFocused = 0 WHERE id = 2;
            INSERT INTO schema_migrations(version) VALUES (20), (21), (22);
            """)

        let report = try await SharedSchemaCopy.write(from: source, to: copy, freeBytes: .max)

        XCTAssertEqual(report.sourceLayout, .official)
        XCTAssertEqual(report.secondaryDisplayFrames, 1)
        XCTAssertEqual(try query(copy, "SELECT COUNT(*) FROM sqlite_master WHERE name LIKE 'vec1%'"), "0")
        XCTAssertFalse(try query(copy, "SELECT sql FROM sqlite_master WHERE name = 'idx_frame_processing_status'").contains("WHERE"))
        try await migrate(copy)
        XCTAssertEqual(try query(copy, "SELECT COUNT(*) FROM frame WHERE semanticStatus = 0 AND displayId IS NULL"), "2")
        // Deleting still works, so no trigger points at a table that is gone.
        try exec(copy, "DELETE FROM doc_segment; DELETE FROM frame;")
    }

    func testRefusesWhatItCannotConvertSafely() async throws {
        let source = path("fork.db"), copy = path("copy.db")
        try await makeDatabase(source, through: .max)

        try Data("mine".utf8).write(to: URL(fileURLWithPath: copy))
        await assertFails(source, copy) { if case .destinationExists = $0 { return true } else { return false } }
        XCTAssertEqual(try String(contentsOfFile: copy, encoding: .utf8), "mine")

        await assertFails(source, path("b.db"), freeBytes: 1_000) { if case .notEnoughSpace = $0 { return true } else { return false } }

        try exec(source, "INSERT INTO schema_migrations(version) VALUES (999)")
        await assertFails(source, path("c.db")) { if case .unknownVersion(.fork, 999, _) = $0 { return true } else { return false } }

        let garbage = path("garbage.db")
        try Data(repeating: 7, count: 8_192).write(to: URL(fileURLWithPath: garbage))
        await assertFails(garbage, path("d.db")) { if case .sourceUnreadable = $0 { return true } else { return false } }

        let left = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(left.contains { $0.hasSuffix(".working") || $0.hasSuffix(".unverified") || $0 == "c.db" })
    }

    // MARK: - Helpers

    private func path(_ name: String) -> String { directory.appendingPathComponent(name).path }

    private func assertFails(
        _ source: String, _ copy: String, freeBytes: Int64 = .max, _ matches: (SharedSchemaCopy.CopyError) -> Bool
    ) async {
        do {
            _ = try await SharedSchemaCopy.write(from: source, to: copy, freeBytes: freeBytes)
            XCTFail("expected a refusal")
        } catch let error as SharedSchemaCopy.CopyError {
            XCTAssertTrue(matches(error), "\(error)")
        } catch {
            XCTFail("\(error)")
        }
    }

    private func makeDatabase(_ path: String, through version: Int) async throws {
        try await migrate(path, through: version)
        try exec(path, """
            INSERT INTO segment(id, bundleID, startDate, endDate, type) VALUES (1, 'com.example', 1000, 3000, 0);
            INSERT INTO video(id, height, width, path, frameRate, processingState) VALUES (1, 10, 10, 'chunks/x', 30, 0);
            INSERT INTO frame(id, createdAt, imageFileName, segmentId, videoId, videoFrameIndex, processingStatus)
                VALUES (1, 1000, 'a', 1, 1, 0, 2), (2, 2000, 'b', 1, 1, 1, 0);
            INSERT INTO searchRanking(rowid, text) VALUES (1, 'hello world');
            INSERT INTO doc_segment(docid, segmentId, frameId) VALUES (1, 1, 1);
            INSERT INTO tag(name) VALUES ('keepme');
            """)
    }

    private func migrate(_ path: String, through version: Int = .max) async throws {
        let db = try open(path)
        defer { sqlite3_close(db) }
        try await MigrationRunner(db: db).runMigrations(through: version)
    }

    private func open(_ path: String) throws -> OpaquePointer {
        var db: OpaquePointer?
        guard sqlite3_open(path, &db) == SQLITE_OK, let db else { throw NSError(domain: "test", code: 1) }
        return db
    }

    private func exec(_ path: String, _ sql: String) throws {
        let db = try open(path)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
    }

    private func query(_ path: String, _ sql: String) throws -> String {
        let db = try open(path)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw NSError(domain: String(cString: sqlite3_errmsg(db)), code: 1)
        }
        return sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""
    }
}
