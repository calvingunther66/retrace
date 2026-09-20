import Foundation
import Shared
import Database
import Storage

/// Orchestrates the archive tier: select candidates -> compress -> upload to
/// iCloud Drive -> index locally. Modeled directly on
/// App/RetentionManager.swift's actor/timer-loop shape, but replacing
/// "delete" with "compress and offload".
///
/// SAFETY: `runOnce()` never deletes anything. Reclaiming local disk space
/// for a bucket once it's confirmed uploaded is a *separate* method,
/// `reclaimLocalStorage(bucketID:confirm:)`, gated behind both
/// `config.allowLocalDeletion` (a config-level master switch) and an explicit
/// `confirm: true` argument on every call -- no code path in this module ever
/// calls it automatically. Nothing calls it at all yet; wiring it into the
/// run loop (or a UI confirmation flow) is future work.
public actor ArchiveManager {
    private let database: DatabaseManager
    private let storage: StorageManager?
    private let compressor: ArchiveCompressor
    private let cloudStore: ArchiveCloudStore
    private let embeddingService: EmbeddingService
    private let summarizer: BucketSummarizer
    private var config: ArchiveConfig

    private var runTask: Task<Void, Never>?
    private var isRunning = false
    private let loopInterval: TimeInterval = 3600

    public init(
        database: DatabaseManager,
        storage: StorageManager,
        config: ArchiveConfig
    ) {
        self.database = database
        self.storage = storage
        self.compressor = ArchiveCompressor(imageExtractor: HEVCStorageExtractor(storageManager: storage))
        self.cloudStore = ArchiveCloudStore(rootPath: config.cloudRootPath)
        self.embeddingService = EmbeddingService()
        self.summarizer = BucketSummarizer()
        self.config = config
    }

    /// Test/spike-friendly initializer that takes an explicit image extractor
    /// and cloud root, so a run can point at a scratch storage root and a
    /// local scratch "cloud" folder instead of the real app paths. Storage is
    /// nil here, so reclaimLocalStorage() is unavailable through this
    /// initializer (video-file deletion needs a real StorageManager).
    public init(
        database: DatabaseManager,
        imageExtractor: ImageExtractor,
        config: ArchiveConfig
    ) {
        self.database = database
        self.storage = nil
        self.compressor = ArchiveCompressor(imageExtractor: imageExtractor)
        self.cloudStore = ArchiveCloudStore(rootPath: config.cloudRootPath)
        self.embeddingService = EmbeddingService()
        self.summarizer = BucketSummarizer()
        self.config = config
    }

    // MARK: - Lifecycle (mirrors RetentionManager)

    public func start() async {
        guard config.enabled else {
            Log.info("[ArchiveManager] Disabled (archiveEnabled=false); not starting", category: .archive)
            return
        }
        guard !isRunning else { return }
        isRunning = true

        runTask = Task {
            try? await Task.sleep(for: .seconds(10), clock: .continuous)
            while !Task.isCancelled {
                _ = try? await runOnce()
                try? await Task.sleep(for: .seconds(loopInterval), clock: .continuous)
            }
        }
        Log.info("[ArchiveManager] Started", category: .archive)
    }

    public func stop() async {
        runTask?.cancel()
        runTask = nil
        isRunning = false
        Log.info("[ArchiveManager] Stopped", category: .archive)
    }

    // MARK: - Core run

    public struct RunSummary: Sendable {
        public let bucketsCreated: Int
        public let framesArchived: Int
        public let usedRealICloud: Bool
        public let embeddingAvailability: EmbeddingService.Availability
    }

    /// Runs one archival pass: select frames older than the configured
    /// threshold, group by UTC day, compress + upload + index each bucket.
    @discardableResult
    public func runOnce(nowMs: Int64? = nil) async throws -> RunSummary {
        let now = nowMs ?? Int64(Date().timeIntervalSince1970 * 1000)
        let cutoffMs = now - Int64(config.ageThresholdDays) * 86_400_000

        let availability = await embeddingService.checkAvailability()
        Log.info("[ArchiveManager] Embedding availability: \(availability)", category: .archive)

        let candidates = try await database.getArchivableFrames(olderThanMs: cutoffMs, limit: config.maxFramesPerRun)
        guard !candidates.isEmpty else {
            Log.info("[ArchiveManager] No archivable frames older than \(config.ageThresholdDays) days", category: .archive)
            return RunSummary(bucketsCreated: 0, framesArchived: 0, usedRealICloud: false, embeddingAvailability: availability)
        }

        let buckets = Self.groupByUTCDay(candidates)
        Log.info("[ArchiveManager] \(candidates.count) archivable frames -> \(buckets.count) day buckets", category: .archive)

        var bucketsCreated = 0
        var framesArchived = 0
        var usedRealICloud = false

        for (dayStart, frames) in buckets.sorted(by: { $0.key < $1.key }) {
            let bucketID = UUID().uuidString
            let startDate = frames.map(\.createdAt).min() ?? dayStart
            let endDate = frames.map(\.createdAt).max() ?? dayStart

            try await database.insertArchiveBucket(
                bucketID: bucketID, startDate: startDate, endDate: endDate,
                status: ArchiveBucketStatus.compressing.rawValue, createdAt: now
            )

            let queriesFrames = frames.map { frame in
                ArchiveQueriesFrame(
                    frameID: frame.frameID.value,
                    createdAt: frame.createdAt,
                    bundleID: frame.bundleID,
                    windowName: frame.windowName,
                    browserUrl: frame.browserUrl,
                    videoPath: frame.videoPath,
                    videoFrameIndex: frame.videoFrameIndex,
                    frameRate: frame.frameRate,
                    ocrText: frame.ocrText,
                    otherText: frame.otherText,
                    title: frame.title
                )
            }

            let result = await compressor.buildManifest(
                bucketID: bucketID, startDate: startDate, endDate: endDate,
                frames: queriesFrames, createdAt: now
            )

            let upload = try await cloudStore.write(
                bucketID: bucketID,
                startDate: Date(timeIntervalSince1970: Double(startDate) / 1000),
                data: result.compressedData
            )
            usedRealICloud = usedRealICloud || upload.isRealICloud

            try await database.updateArchiveBucketAfterUpload(
                bucketID: bucketID,
                status: (upload.isRealICloud ? ArchiveBucketStatus.uploaded : ArchiveBucketStatus.uploadedLocalOnly).rawValue,
                cloudRelativePath: upload.relativePath,
                originalByteSize: result.originalByteSize,
                compressedByteSize: Int64(result.compressedData.count)
            )

            try await database.recordArchiveMembership(frameIDs: frames.map(\.frameID), bucketID: bucketID)

            await indexBucket(bucketID: bucketID, startDate: startDate, frames: frames)

            bucketsCreated += 1
            framesArchived += frames.count

            // SAFETY: intentionally no deletion of frame/segment/video rows or
            // files here. This is where a future "reclaim local disk space"
            // step would go, gated behind its own explicit confirmation.
            Log.info(
                "[ArchiveManager] Bucket \(bucketID) uploaded (\(frames.count) frames, "
                + "\(result.compressedData.count) bytes). Local hot-tier rows left untouched by this spike.",
                category: .archive
            )
        }

        return RunSummary(
            bucketsCreated: bucketsCreated,
            framesArchived: framesArchived,
            usedRealICloud: usedRealICloud,
            embeddingAvailability: availability
        )
    }

    // MARK: - Reclaiming local storage (gated, not called automatically)

    public enum ReclaimError: Error, CustomStringConvertible {
        case notConfirmed
        case notAllowedByConfig
        case storageUnavailable
        case bucketNotUploaded(status: String?)

        public var description: String {
            switch self {
            case .notConfirmed: return "reclaimLocalStorage called without confirm: true"
            case .notAllowedByConfig: return "config.allowLocalDeletion is false"
            case .storageUnavailable: return "ArchiveManager was constructed without a StorageManager (test initializer)"
            case .bucketNotUploaded(let status): return "Bucket is not in an uploaded state (status: \(status ?? "unknown")); refusing to delete its source data"
            }
        }
    }

    public struct ReclaimResult: Sendable {
        public let videosDeleted: Int
        public let framesDeleted: Int
        public let reclaimedBytes: Int64
    }

    /// Deletes the local video file(s) and frame/node rows for videos that
    /// are now *fully* covered by an uploaded archive bucket. Requires:
    ///   1. `config.allowLocalDeletion == true`
    ///   2. `confirm == true` passed explicitly by the caller
    ///   3. the bucket's status is exactly "uploaded" (a real iCloud upload,
    ///      not "uploaded-local-only" -- deleting the only copy of a frame
    ///      when the "cloud" copy is actually just another local file would
    ///      leave zero copies)
    ///   4. a video is only touched once every one of its frames -- not just
    ///      the ones in this bucket -- is an archive member, so a video that
    ///      straddles the archive boundary is left alone.
    /// Segment rows are intentionally never deleted here (a segment can span
    /// multiple videos; pruning empty segments is left to RetentionManager's
    /// existing logic, which already handles that safely).
    @discardableResult
    public func reclaimLocalStorage(bucketID: String, confirm: Bool) async throws -> ReclaimResult {
        guard config.allowLocalDeletion else { throw ReclaimError.notAllowedByConfig }
        guard confirm else { throw ReclaimError.notConfirmed }
        guard let storage else { throw ReclaimError.storageUnavailable }

        let status = try await database.getArchiveBucketStatus(bucketID: bucketID)
        guard status == ArchiveBucketStatus.uploaded.rawValue else {
            throw ReclaimError.bucketNotUploaded(status: status)
        }

        let frameIDs = try await database.getFrameIDsForArchiveBucket(bucketID: bucketID)
        let fullyArchivedVideoIDs = try await database.getFullyArchivedVideoIDs(frameIDs: frameIDs)

        var videosDeleted = 0
        var framesDeleted = 0
        var reclaimedBytes: Int64 = 0

        for videoID in fullyArchivedVideoIDs {
            let videoSegmentID = VideoSegmentID(value: videoID)
            do {
                let path = try await storage.getSegmentPath(id: videoSegmentID)
                if let attrs = try? FileManager.default.attributesOfItem(atPath: path.path),
                   let size = attrs[.size] as? Int64 {
                    reclaimedBytes += size
                }

                framesDeleted += try await database.deleteFramesForFullyArchivedVideo(videoID: videoID)
                try await storage.deleteSegment(id: videoSegmentID)
                try await database.deleteVideoSegment(id: videoSegmentID)
                videosDeleted += 1

                Log.info("[ArchiveManager] Reclaimed video \(videoID) (bucket \(bucketID))", category: .archive)
            } catch {
                Log.warning("[ArchiveManager] Failed to reclaim video \(videoID): \(error)", category: .archive)
            }
        }

        return ReclaimResult(videosDeleted: videosDeleted, framesDeleted: framesDeleted, reclaimedBytes: reclaimedBytes)
    }

    private func indexBucket(bucketID: String, startDate: Int64, frames: [ArchiveQueries.ArchivableFrame]) async {
        let combinedText = frames.map(\.ocrText).joined(separator: "\n").prefix(20_000)
        guard let vector = await embeddingService.embed(String(combinedText)) else {
            Log.info("[ArchiveManager] Bucket \(bucketID): no embedding produced (model unavailable or empty text)", category: .archive)
            return
        }

        let dateDescription = DateFormatter.archiveBucketDescription.string(from: Date(timeIntervalSince1970: Double(startDate) / 1000))
        let summary = await summarizer.summarize(bucketDateDescription: dateDescription, sampleText: String(combinedText))

        do {
            try await database.upsertArchiveEmbedding(
                bucketID: bucketID,
                vector: EmbeddingService.encode(vector),
                dimension: vector.count,
                summary: summary,
                embeddedAt: Int64(Date().timeIntervalSince1970 * 1000)
            )
        } catch {
            Log.warning("[ArchiveManager] Failed to persist embedding for bucket \(bucketID): \(error)", category: .archive)
        }
    }

    private static func groupByUTCDay(_ frames: [ArchiveQueries.ArchivableFrame]) -> [Int64: [ArchiveQueries.ArchivableFrame]] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!

        var groups: [Int64: [ArchiveQueries.ArchivableFrame]] = [:]
        for frame in frames {
            let date = Date(timeIntervalSince1970: Double(frame.createdAt) / 1000)
            let dayStart = calendar.startOfDay(for: date)
            let key = Int64(dayStart.timeIntervalSince1970 * 1000)
            groups[key, default: []].append(frame)
        }
        return groups
    }
}

private extension DateFormatter {
    static let archiveBucketDescription: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MMMM d, yyyy"
        return formatter
    }()
}
