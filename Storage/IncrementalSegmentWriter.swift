import CoreMedia
import CoreVideo
import Foundation
import Shared

/// Segment writer with write-ahead logging
///
/// Features:
/// - Persists original pixels in a losslessly compressed WAL before encoding (crash-safe)
/// - Encoder writes frames incrementally to video file
/// - WAL enables crash recovery - frames can be re-encoded from WAL on restart
/// - Video file becomes readable only after finalize(), but WAL ensures no data loss
public actor IncrementalSegmentWriter: SegmentWriter {
    public let segmentID: VideoSegmentID
    public private(set) var frameCount: Int = 0
    /// Physical frame count in the WAL (frames.bin), incremented unconditionally on every
    /// successful WAL append -- independent of `frameCount`, which only advances after a
    /// successful encode. A backpressure-coalesced frame (WAL write succeeds, encode throws)
    /// advances this counter without advancing `frameCount`, so the two can drift apart.
    /// WAL-relative frame indexing (WALManager.registerFrameID) must key off this counter,
    /// never off `frameCount`, or OCR can silently resolve to the wrong physical WAL frame.
    public private(set) var walFrameCount: Int = 0
    public let startTime: Date
    public let relativePath: String
    public private(set) var frameWidth: Int = 0
    public private(set) var frameHeight: Int = 0

    public var currentFileSize: Int64 {
        (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int64) ?? 0
    }

    public private(set) var hasFragmentWritten: Bool = false
    public private(set) var framesFlushedToDisk: Int = 0
    public private(set) var durableFileSizeBytes: Int64 = 0

    private let encoder: HEVCEncoder
    private let encoderConfig: VideoEncoderConfig
    private let fileURL: URL
    private let walManager: WALManager

    private var walSession: WALSession?
    /// Compression time already excluded from the reported WAL write latency.
    private var walCompressionMs: Double = 0
    private var encoderInitialized = false
    private var cancelled = false
    private var lastFrameTime: Date?

    init(
        segmentID: VideoSegmentID,
        fileURL: URL,
        relativePath: String,
        walManager: WALManager,
        encoderConfig: VideoEncoderConfig = .default
    ) throws {
        self.segmentID = segmentID
        self.startTime = Date()
        self.fileURL = fileURL
        self.relativePath = relativePath
        self.walManager = walManager
        self.encoderConfig = encoderConfig
        self.encoder = HEVCEncoder()

        let parent = fileURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parent.path) {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
    }

    public func appendFrame(_ frame: CapturedFrame) async throws {
        guard !cancelled else {
            throw StorageError.fileWriteFailed(path: fileURL.path, underlying: "Writer cancelled")
        }

        Log.verbose("[IncrementalWriter] appendFrame called: segmentID=\(segmentID.value), frameCount=\(frameCount), size=\(frame.width)x\(frame.height)", category: .storage)

        // Track I/O latency for storage health monitoring
        let writeStart = CFAbsoluteTimeGetCurrent()

        // STEP 1: Persist a lossless WAL record first (crash-safe persistence)
        // This is the critical durability guarantee - frames are safe even if app crashes
        if walSession == nil {
            let session = try await walManager.createSession(videoID: segmentID)
            walSession = session
        }

        var session = walSession!
        try await walManager.appendFrame(frame, to: &session)
        walSession = session
        walFrameCount += 1

        // Record write latency for health monitoring. Compression is CPU time, not disk
        // time, so exclude it or a busy CPU would be reported as a slow drive.
        let walElapsedMs = (CFAbsoluteTimeGetCurrent() - writeStart) * 1000
        let totalCompressionMs = await walManager.compressionStatistics(videoID: segmentID)?.compressionMilliseconds ?? 0
        let walLatencyMs = max(0, walElapsedMs - (totalCompressionMs - walCompressionMs))
        walCompressionMs = totalCompressionMs
        StorageHealthMonitor.shared.recordWriteLatency(walLatencyMs)

        // STEP 2: Initialize encoder on first frame
        if !encoderInitialized {
            frameWidth = frame.width
            frameHeight = frame.height

            try await encoder.initialize(
                width: frame.width,
                height: frame.height,
                config: encoderConfig,
                outputURL: fileURL,
                segmentStartTime: startTime
            )
            encoderInitialized = true
        }

        // STEP 3: Encode frame to video
        // AVAssetWriter writes data incrementally, but file won't be playable until finalize()
        let pixelBufferToken = await StorageVideoEncodingMemoryLedger.beginPixelBuffer(
            width: frame.width,
            height: frame.height
        )
        // Use integer arithmetic to avoid floating point precision issues
        // At 30fps with timescale 600: each frame = 20 time units (600/30 = 20)
        // This ensures exact timestamps: frame 0 = 0, frame 1 = 20, frame 11 = 220, etc.
        let timestamp = CMTime(value: Int64(frameCount) * 20, timescale: 600)

        let pixelBuffer: CVPixelBuffer
        do {
            pixelBuffer = try await encoder.makePixelBuffer(from: frame)
        } catch {
            await StorageVideoEncodingMemoryLedger.endPixelBuffer(pixelBufferToken)
            throw error
        }
        do {
            try await encoder.encode(pixelBuffer: pixelBuffer, timestamp: timestamp)
        } catch {
            await StorageVideoEncodingMemoryLedger.endPixelBuffer(pixelBufferToken)
            if HEVCEncoder.isBackpressureDrop(error) {
                // Coalesce: the frame is already durable in WAL; keep this
                // timestamp slot so the next tick's fresher frame reuses it.
                // Must still rethrow (not swallow) rather than return normally:
                // AppCoordinator's caller compares the encoder's frameCount
                // before/after appendFrame and treats a same-count "success" as
                // a fatal encoder mismatch, canceling the writer. Throwing routes
                // this through AppCoordinator's existing generic frame-error
                // handler instead (log + continue, writer stays alive).
                Log.verbose("[IncrementalWriter] Coalesced frame under encoder backpressure at frameCount=\(frameCount)", category: .storage)
            }
            throw error
        }
        await StorageVideoEncodingMemoryLedger.endPixelBuffer(pixelBufferToken)

        frameCount += 1
        lastFrameTime = frame.timestamp

        // Check if first fragment has been written (makes video readable)
        if !hasFragmentWritten {
            hasFragmentWritten = await encoder.hasFragmentWritten()
        }

        // Update the count of frames confirmed flushed to disk
        framesFlushedToDisk = await encoder.framesFlushedToDisk()
        durableFileSizeBytes = await encoder.durableFileSizeBytes()
    }

    public func finalize() async throws -> VideoSegment {
        // Final finalization - writes MP4 moov atom to make file seekable/playable
        if encoderInitialized {
            try await encoder.finalize()
        }

        // Clean up WAL - video is now complete and playable
        if let session = walSession {
            if let stats = await walManager.compressionStatistics(videoID: segmentID) {
                Log.info(
                    "[WAL-Compression] segment=\(segmentID.value) frames=\(stats.frameCount) rawBytes=\(stats.rawBytes) storedBytes=\(stats.storedBytes) compressionMs=\(String(format: "%.1f", stats.compressionMilliseconds))",
                    category: .storage
                )
            }
            try await walManager.finalizeSession(session)
        }

        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
        let end = lastFrameTime ?? Date()

        return VideoSegment(
            id: segmentID,
            startTime: startTime,
            endTime: end,
            frameCount: frameCount,
            fileSizeBytes: size,
            relativePath: relativePath,
            width: frameWidth,
            height: frameHeight
        )
    }

    public func cancel() async throws {
        try await cancelInternal(preserveWALForRecovery: false)
    }

    public func cancelPreservingRecoveryData() async throws {
        try await cancelInternal(preserveWALForRecovery: true)
    }

    private func cancelInternal(preserveWALForRecovery: Bool) async throws {
        cancelled = true
        await encoder.reset()
        try? FileManager.default.removeItem(at: fileURL)

        guard let session = walSession else {
            return
        }
        walSession = nil

        if preserveWALForRecovery {
            // Preserve the WAL so startup recovery can salvage frames after writer/encoder failures.
            Log.warning(
                "[IncrementalWriter] Cancelled writer for segment \(segmentID.value); preserved WAL session for recovery",
                category: .storage
            )
            return
        }

        try await walManager.finalizeSession(session)
    }
}
