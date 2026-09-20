import Foundation

// MARK: - Archive Tier Types (spike)

/// Configuration for the archive tier. Disabled by default -- this entire
/// subsystem is inert unless explicitly turned on.
public struct ArchiveConfig: Sendable {
    /// Frames older than this many days become archival candidates.
    public var ageThresholdDays: Int
    /// Root directory archive bucket files are written under. Defaults to a
    /// clearly-named iCloud Drive test folder for this spike, never the
    /// production "Retrace/Archive" path, so it can't collide with anything real.
    public var cloudRootPath: String
    /// Whether the manager loop is allowed to run at all.
    public var enabled: Bool
    /// Max frames to fold into a single bucket per pass (keeps a single run bounded).
    public var maxFramesPerRun: Int
    /// Master switch for ArchiveManager.reclaimLocalStorage(). Even when true,
    /// that method requires its own explicit `confirm: true` argument on every
    /// call -- this flag alone never deletes anything. Defaults to false.
    public var allowLocalDeletion: Bool

    public init(
        ageThresholdDays: Int = 365,
        cloudRootPath: String = ArchiveConfig.defaultCloudRootPath,
        enabled: Bool = false,
        maxFramesPerRun: Int = 5000,
        allowLocalDeletion: Bool = false
    ) {
        self.ageThresholdDays = ageThresholdDays
        self.cloudRootPath = cloudRootPath
        self.enabled = enabled
        self.maxFramesPerRun = maxFramesPerRun
        self.allowLocalDeletion = allowLocalDeletion
    }

    /// Spike default: a clearly-named test folder under iCloud Drive, distinct
    /// from any future production "Retrace/Archive" path.
    public static var defaultCloudRootPath: String {
        NSString(string: "~/Library/Mobile Documents/com~apple~CloudDocs/Retrace-ArchiveSpike-TEST")
            .expandingTildeInPath
    }
}

/// One frame's worth of archived content inside a bucket manifest.
public struct ArchiveManifestFrame: Codable, Sendable {
    public let frameID: Int64
    public let createdAt: Int64
    public let bundleID: String
    public let windowName: String?
    public let browserUrl: String?
    public let ocrText: String
    public let otherText: String
    public let title: String?
    /// Index into `manifest.thumbnails` if this frame was chosen as a representative
    /// screen state; nil if it shares a thumbnail with an earlier frame in the bucket.
    public let thumbnailIndex: Int?
}

/// One representative low-res thumbnail, base64-encoded JPEG, embedded directly
/// in the manifest JSON (the whole manifest is gzip-compressed as one unit).
public struct ArchiveManifestThumbnail: Codable, Sendable {
    public let jpegBase64: String
    public let width: Int
    public let height: Int
}

/// The full contents of one `.rtarchive` file: everything needed to recall a
/// bucket's text and representative screenshots without the original HEVC video.
public struct ArchiveManifest: Codable, Sendable {
    public let bucketID: String
    public let startDate: Int64
    public let endDate: Int64
    public let frames: [ArchiveManifestFrame]
    public let thumbnails: [ArchiveManifestThumbnail]
    public let createdAt: Int64
}

public enum ArchiveBucketStatus: String, Sendable {
    case pending
    case compressing
    case uploaded
    case uploadedLocalOnly = "uploaded-local-only"
    case failed
}
