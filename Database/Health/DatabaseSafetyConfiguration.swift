import Foundation

// MARK: - Pre-Migration Backup Configuration

/// Controls the safety copy `DatabaseManager.initialize()` takes before applying pending migrations.
public struct PreMigrationBackupConfiguration: Sendable {
    /// Master switch. Off means "never back up" (used for throw-away snapshot copies such as the CLI's).
    public var isEnabled: Bool
    /// How many pre-migration backups to retain; older ones are pruned after a new one succeeds.
    public var maxBackups: Int
    /// Where backups go. `nil` means a `backups/` directory next to the database file.
    public var backupDirectory: URL?
    /// Extra free space required on top of `(db + wal) * 1.1` before a backup is attempted.
    public var safetyMarginBytes: Int64
    /// Free bytes on the volume that holds the given URL, or `nil` if unknown. Injectable for tests.
    public var freeSpaceProvider: @Sendable (URL) -> Int64?

    public init(
        isEnabled: Bool = true,
        maxBackups: Int = 2,
        backupDirectory: URL? = nil,
        safetyMarginBytes: Int64 = 512 * 1024 * 1024,
        freeSpaceProvider: @escaping @Sendable (URL) -> Int64? = PreMigrationBackupConfiguration.systemFreeSpace
    ) {
        self.isEnabled = isEnabled
        self.maxBackups = max(1, maxBackups)
        self.backupDirectory = backupDirectory
        self.safetyMarginBytes = safetyMarginBytes
        self.freeSpaceProvider = freeSpaceProvider
    }

    public static let `default` = PreMigrationBackupConfiguration()
    public static let disabled = PreMigrationBackupConfiguration(isEnabled: false)

    /// Free bytes (including purgeable space the OS can reclaim) on the volume containing `url`.
    /// Walks up to the nearest existing ancestor so it works before the backup directory exists.
    public static let systemFreeSpace: @Sendable (URL) -> Int64? = { url in
        var candidate = url
        while !FileManager.default.fileExists(atPath: candidate.path) {
            let parent = candidate.deletingLastPathComponent()
            if parent.path == candidate.path { return nil }
            candidate = parent
        }
        if let values = try? candidate.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let attributes = try? FileManager.default.attributesOfFileSystem(forPath: candidate.path),
           let free = attributes[.systemFreeSize] as? NSNumber {
            return free.int64Value
        }
        return nil
    }
}

// MARK: - Database Safety Configuration

/// Operational-safety knobs for `DatabaseManager`: pre-migration backup, the boot-time integrity check
/// and the periodic WAL checkpoint. Every field has a production default; tests shorten the delays or
/// switch the background work off.
public struct DatabaseSafetyConfiguration: Sendable {
    public var preMigrationBackup: PreMigrationBackupConfiguration
    /// Delay before the background `quick_check` runs after `initialize()`. `nil` disables it.
    public var bootQuickCheckDelay: Duration?
    /// Period of the passive WAL checkpoint task. `nil` disables it.
    public var passiveCheckpointInterval: Duration?
    /// A `-wal` file larger than this triggers a warning (and a metric) from the checkpoint task.
    public var walWarningBytes: Int64

    public init(
        preMigrationBackup: PreMigrationBackupConfiguration = .default,
        bootQuickCheckDelay: Duration? = .seconds(10),
        passiveCheckpointInterval: Duration? = .seconds(300),
        walWarningBytes: Int64 = 128 * 1024 * 1024
    ) {
        self.preMigrationBackup = preMigrationBackup
        self.bootQuickCheckDelay = bootQuickCheckDelay
        self.passiveCheckpointInterval = passiveCheckpointInterval
        self.walWarningBytes = walWarningBytes
    }

    public static let `default` = DatabaseSafetyConfiguration()

    /// No backup, no background tasks. For throw-away snapshot copies and unit tests that do not care.
    public static let inert = DatabaseSafetyConfiguration(
        preMigrationBackup: .disabled,
        bootQuickCheckDelay: nil,
        passiveCheckpointInterval: nil
    )
}
