import Foundation
import CoreGraphics
import AppKit
import Compression
import Shared
import Storage

/// Builds a compressed archive manifest for a set of frames: drops the source
/// HEVC video entirely and keeps only OCR text plus one low-res JPEG thumbnail
/// per *distinct* screen state within the bucket. This -- not a smarter video
/// codec -- is the actual "hyper-compression" step: a day of 2-second-interval
/// captures (up to several hundred frames) collapses to plain text plus a
/// handful of thumbnails.
public actor ArchiveCompressor {
    private let imageExtractor: ImageExtractor
    /// Hamming-distance threshold below which two thumbnails are considered
    /// the same screen state (out of 64 hash bits). Matches the rough
    /// tightness of the capture pipeline's own dedup threshold.
    private let dedupHammingThreshold = 6

    public init(imageExtractor: ImageExtractor) {
        self.imageExtractor = imageExtractor
    }

    public struct Result {
        public let manifest: ArchiveManifest
        public let compressedData: Data
        public let originalByteSize: Int64
    }

    public func buildManifest(
        bucketID: String,
        startDate: Int64,
        endDate: Int64,
        frames: [ArchiveQueriesFrame],
        createdAt: Int64
    ) async -> Result {
        var thumbnails: [ArchiveManifestThumbnail] = []
        var thumbnailHashes: [UInt64] = []
        var manifestFrames: [ArchiveManifestFrame] = []
        var originalByteSize: Int64 = 0

        for frame in frames {
            var thumbnailIndex: Int?

            if let videoPath = frame.videoPath, let frameIndex = frame.videoFrameIndex {
                if let jpegData = try? await imageExtractor.extractFrame(
                    videoPath: videoPath,
                    frameIndex: frameIndex,
                    frameRate: frame.frameRate
                ) {
                    originalByteSize += Int64(jpegData.count)

                    if let cgImage = Self.decodeCGImage(from: jpegData) {
                        let hash = Self.dHash(cgImage)
                        if let matchIndex = thumbnailHashes.firstIndex(where: { Self.hammingDistance($0, hash) <= dedupHammingThreshold }) {
                            thumbnailIndex = matchIndex
                        } else if let downscaled = Self.downscaleToJPEG(cgImage, maxDimension: 480) {
                            thumbnailIndex = thumbnails.count
                            thumbnailHashes.append(hash)
                            thumbnails.append(ArchiveManifestThumbnail(
                                jpegBase64: downscaled.data.base64EncodedString(),
                                width: downscaled.width,
                                height: downscaled.height
                            ))
                        }
                    }
                }
            }

            manifestFrames.append(ArchiveManifestFrame(
                frameID: frame.frameID,
                createdAt: frame.createdAt,
                bundleID: frame.bundleID,
                windowName: frame.windowName,
                browserUrl: frame.browserUrl,
                ocrText: frame.ocrText,
                otherText: frame.otherText,
                title: frame.title,
                thumbnailIndex: thumbnailIndex
            ))
        }

        let manifest = ArchiveManifest(
            bucketID: bucketID,
            startDate: startDate,
            endDate: endDate,
            frames: manifestFrames,
            thumbnails: thumbnails,
            createdAt: createdAt
        )

        let encoder = JSONEncoder()
        let jsonData = (try? encoder.encode(manifest)) ?? Data()
        let compressed = Self.gzip(jsonData) ?? jsonData

        Log.info(
            "[ArchiveCompressor] Bucket \(bucketID): \(frames.count) frames -> \(thumbnails.count) distinct thumbnails, "
            + "manifest \(jsonData.count) bytes -> \(compressed.count) bytes gzipped (video source ~\(originalByteSize) bytes)",
            category: .archive
        )

        return Result(manifest: manifest, compressedData: compressed, originalByteSize: originalByteSize)
    }

    // MARK: - Thumbnail helpers

    private static func decodeCGImage(from jpegData: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func downscaleToJPEG(_ image: CGImage, maxDimension: Int) -> (data: Data, width: Int, height: Int)? {
        let scale = Double(maxDimension) / Double(max(image.width, image.height))
        let targetWidth = max(1, Int(Double(image.width) * min(scale, 1.0)))
        let targetHeight = max(1, Int(Double(image.height) * min(scale, 1.0)))

        guard let colorSpace = image.colorSpace,
              let context = CGContext(
                data: nil,
                width: targetWidth,
                height: targetHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: image.bitmapInfo.rawValue
              ) else { return nil }

        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        guard let scaledImage = context.makeImage() else { return nil }
        let nsImage = NSImage(cgImage: scaledImage, size: NSSize(width: targetWidth, height: targetHeight))
        guard let tiffData = nsImage.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let jpegData = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.5]) else {
            return nil
        }
        return (jpegData, targetWidth, targetHeight)
    }

    /// Minimal 64-bit difference hash (dHash) over a 9x8 grayscale grid, used
    /// only to skip near-duplicate screen states within a bucket. A lighter,
    /// self-contained restatement of the same idea Capture/Deduplication/PerceptualHash.swift
    /// uses at capture time -- not shared code, since that type operates on raw
    /// capture buffers rather than a decoded CGImage from a video frame.
    private static func dHash(_ image: CGImage) -> UInt64 {
        let width = 9, height = 8
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return 0 }

        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return 0 }
        let pixels = data.bindMemory(to: UInt8.self, capacity: width * height)

        var hash: UInt64 = 0
        var bit = 0
        for row in 0..<height {
            for col in 0..<(width - 1) {
                let left = pixels[row * width + col]
                let right = pixels[row * width + col + 1]
                if left > right {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }

    private static func hammingDistance(_ a: UInt64, _ b: UInt64) -> Int {
        (a ^ b).nonzeroBitCount
    }

    // MARK: - Gzip

    private static func gzip(_ data: Data) -> Data? {
        guard !data.isEmpty else { return data }
        return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Data? in
            guard let sourcePointer = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let destinationCapacity = data.count + (data.count / 2) + 256
            let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: destinationCapacity)
            defer { destinationBuffer.deallocate() }

            let compressedSize = compression_encode_buffer(
                destinationBuffer, destinationCapacity,
                sourcePointer, data.count,
                nil, COMPRESSION_ZLIB
            )
            guard compressedSize > 0 else { return nil }
            return Data(bytes: destinationBuffer, count: compressedSize)
        }
    }

    static func gunzip(_ data: Data, expectedSize: Int) -> Data? {
        guard !data.isEmpty else { return data }
        return data.withUnsafeBytes { (rawBuffer: UnsafeRawBufferPointer) -> Data? in
            guard let sourcePointer = rawBuffer.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let destinationCapacity = max(expectedSize, data.count * 4)
            let destinationBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: destinationCapacity)
            defer { destinationBuffer.deallocate() }

            let decompressedSize = compression_decode_buffer(
                destinationBuffer, destinationCapacity,
                sourcePointer, data.count,
                nil, COMPRESSION_ZLIB
            )
            guard decompressedSize > 0 else { return nil }
            return Data(bytes: destinationBuffer, count: decompressedSize)
        }
    }
}

/// Plain-data mirror of `ArchiveQueries.ArchivableFrame` so the Archive module
/// doesn't need to import SQLCipher just to consume query results.
public struct ArchiveQueriesFrame: Sendable {
    public let frameID: Int64
    public let createdAt: Int64
    public let bundleID: String
    public let windowName: String?
    public let browserUrl: String?
    public let videoPath: String?
    public let videoFrameIndex: Int?
    public let frameRate: Double?
    public let ocrText: String
    public let otherText: String
    public let title: String?

    public init(
        frameID: Int64,
        createdAt: Int64,
        bundleID: String,
        windowName: String?,
        browserUrl: String?,
        videoPath: String?,
        videoFrameIndex: Int?,
        frameRate: Double?,
        ocrText: String,
        otherText: String,
        title: String?
    ) {
        self.frameID = frameID
        self.createdAt = createdAt
        self.bundleID = bundleID
        self.windowName = windowName
        self.browserUrl = browserUrl
        self.videoPath = videoPath
        self.videoFrameIndex = videoFrameIndex
        self.frameRate = frameRate
        self.ocrText = ocrText
        self.otherText = otherText
        self.title = title
    }
}
