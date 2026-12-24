import Foundation
import SQLCipher
import Shared

// MARK: - Outcome

/// Result of a pre-migration backup attempt. A backup problem must never stop the app from opening its
/// database, so `PreMigrationBackup.run` reports one of these instead of throwing.
enum PreMigrationBackupOutcome: Sendable, Equatable {
    case created(url: URL, bytes: Int64, durationMs: Double, pruned: Int)
    case skippedInsufficientDisk(requiredBytes: Int64, availableBytes: Int64)
    case skippedUnknownFreeSpace
    case failed(reason: String)
}

// MARK: - Pre-Migration Backup

/// Takes a consistent copy of the database through the live (already keyed) connection before schema
/// migrations run, so a bad migration or an interrupted upgrade can be rolled back by hand.
///
/// Why `sqlite3_backup` and not a file copy: the copy is made through the pager, so it includes the
/// not-yet-checkpointed WAL content and, for a SQLCipher database, the destination is keyed with the same
/// key (a plaintext copy of an encrypted database would be a privacy regression; see
/// `PreMigrationBackupTests`). It also proceeds in page chunks with a yield between each, so a large
/// database never pins an executor thread for the whole copy.
enum PreMigrationBackup {

    static let filePrefix = "pre-migration-"
    private static let pagesPerStep: Int32 = 2048

    /// - Parameters:
    ///   - source: the open, keyed main connection. Must not be inside a transaction.
    ///   - databaseURL: the on-disk path the connection was opened on (for sizing and the default directory).
    ///   - keyHex: the SQLCipher raw key (hex) the source was keyed with, or `nil` for a plaintext database.
    static func run(
        source: OpaquePointer,
        databaseURL: URL,
        keyHex: String?,
        fromVersion: Int,
        toVersion: Int,
        configuration: PreMigrationBackupConfiguration,
        now: Date = Date()
    ) async -> PreMigrationBackupOutcome {
        let started = CFAbsoluteTimeGetCurrent()
        let backupDirectory = configuration.backupDirectory
            ?? databaseURL.deletingLastPathComponent().appendingPathComponent("backups", isDirectory: true)

        // 1. Free-space check (db + wal, +10%, + margin). Skip rather than fail the open.
        let dbBytes = fileSize(databaseURL)
        let walBytes = fileSize(URL(fileURLWithPath: databaseURL.path + "-wal"))
        let required = Int64(Double(dbBytes + walBytes) * 1.1) + configuration.safetyMarginBytes
        guard let available = configuration.freeSpaceProvider(backupDirectory) else {
            return .skippedUnknownFreeSpace
        }
        guard available >= required else {
            return .skippedInsufficientDisk(requiredBytes: required, availableBytes: available)
        }

        do {
            try FileManager.default.createDirectory(at: backupDirectory, withIntermediateDirectories: true)
        } catch {
            return .failed(reason: "create backup directory: \(error.localizedDescription)")
        }

        // 2. Copy into a ".partial" file, then rename, so a crash never leaves something that looks valid.
        let finalURL = uniqueBackupURL(
            in: backupDirectory, fromVersion: fromVersion, toVersion: toVersion, now: now
        )
        let partialURL = finalURL.appendingPathExtension("partial")
        try? FileManager.default.removeItem(at: partialURL)

        do {
            try await copy(source: source, to: partialURL, keyHex: keyHex, expectedVersion: fromVersion)
            try FileManager.default.moveItem(at: partialURL, to: finalURL)
        } catch {
            try? FileManager.default.removeItem(at: partialURL)
            return .failed(reason: error.localizedDescription)
        }

        // 3. Prune only after the new backup is safely in place.
        let pruned = prune(in: backupDirectory, keeping: configuration.maxBackups)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - started) * 1000
        return .created(url: finalURL, bytes: fileSize(finalURL), durationMs: elapsedMs, pruned: pruned)
    }

    // MARK: - Copy

    private struct BackupError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static func copy(
        source: OpaquePointer,
        to destinationURL: URL,
        keyHex: String?,
        expectedVersion: Int
    ) async throws {
        var destination: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(destinationURL.path, &destination, flags, nil) == SQLITE_OK, let destination else {
            let message = destination.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close_v2(destination)
            throw BackupError("open destination: \(message)")
        }
        defer { sqlite3_close_v2(destination) }

        if let keyHex {
            guard sqlite3_exec(destination, "PRAGMA key = \"x'\(keyHex)'\";", nil, nil, nil) == SQLITE_OK else {
                throw BackupError("key destination: \(String(cString: sqlite3_errmsg(destination)))")
            }
        }

        guard let backup = sqlite3_backup_init(destination, "main", source, "main") else {
            throw BackupError("backup init: \(String(cString: sqlite3_errmsg(destination)))")
        }

        var rc: Int32 = SQLITE_OK
        stepLoop: while true {
            if Task.isCancelled {
                sqlite3_backup_finish(backup)
                throw BackupError("cancelled")
            }
            rc = sqlite3_backup_step(backup, pagesPerStep)
            switch rc {
            case SQLITE_DONE:
                break stepLoop
            case SQLITE_OK:
                await Task.yield()
            case SQLITE_BUSY, SQLITE_LOCKED:
                // A reader/writer on the source; retry shortly instead of failing the open.
                try? await Task.sleep(for: .milliseconds(50))
            default:
                let message = String(cString: sqlite3_errmsg(destination))
                sqlite3_backup_finish(backup)
                throw BackupError("backup step (\(rc)): \(message)")
            }
        }
        let finishRC = sqlite3_backup_finish(backup)
        guard finishRC == SQLITE_OK else {
            throw BackupError("backup finish (\(finishRC)): \(String(cString: sqlite3_errmsg(destination)))")
        }

        // Cheap sanity check through the destination handle: it must be readable with the same key and
        // carry the same migration high-water mark as the source.
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(destination, "SELECT MAX(version) FROM schema_migrations;", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else {
            throw BackupError("verify: \(String(cString: sqlite3_errmsg(destination)))")
        }
        let copiedVersion = Int(sqlite3_column_int64(statement, 0))
        guard copiedVersion == expectedVersion else {
            throw BackupError("verify: copied schema v\(copiedVersion), expected v\(expectedVersion)")
        }
    }

    // MARK: - Naming & Pruning

    private static func uniqueBackupURL(in directory: URL, fromVersion: Int, toVersion: Int, now: Date) -> URL {
        // The fixed-width UTC timestamp (to the millisecond) right after the prefix makes names sort
        // chronologically; a collision bumps the timestamp instead of appending a suffix that would
        // sort out of order.
        var moment = now
        while true {
            let name = "\(filePrefix)\(timestampFormatter.string(from: moment))-v\(fromVersion)-to-v\(toVersion).sqlite"
            let candidate = directory.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            moment = moment.addingTimeInterval(0.001)
        }
    }

    /// Deletes all but the newest `keeping` backups. The fixed-width UTC timestamp right after the prefix
    /// makes the file names sort chronologically. Returns how many were removed.
    @discardableResult
    static func prune(in directory: URL, keeping: Int) -> Int {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return 0 }
        let backups = names
            .filter { $0.hasPrefix(filePrefix) && $0.hasSuffix(".sqlite") }
            .sorted()
        guard backups.count > keeping else { return 0 }
        var removed = 0
        for name in backups.prefix(backups.count - keeping) {
            do {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                removed += 1
            } catch {
                Log.warning("[DatabaseBackup] Failed to prune old backup \(name): \(error.localizedDescription)", category: .database)
            }
        }
        // Orphaned ".partial" files from an interrupted run are never valid backups.
        for name in names where name.hasPrefix(filePrefix) && name.hasSuffix(".partial") {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        return removed
    }

    private static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmssSSS'Z'"
        return formatter
    }()
}
