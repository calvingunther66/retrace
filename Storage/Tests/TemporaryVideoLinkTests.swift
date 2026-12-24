import Foundation
import Shared
import XCTest
@testable import Storage

final class TemporaryVideoLinkTests: XCTestCase {
    func testExistingMP4IsNeverRemovedByLinkCleanup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("video.mp4")
        try Data("video bytes".utf8).write(to: video)
        let link = try TemporaryVideoLink(source: video, directory: root.appendingPathComponent("unused"))
        link.cleanup()
        XCTAssertEqual(try Data(contentsOf: video), Data("video bytes".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("unused").path))
    }

    func testScopedLinkIsRemovedOnSuccessAndFailureWithoutDeletingVideo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let video = root.appendingPathComponent("extensionless-video")
        try Data("video bytes".utf8).write(to: video)
        var linkURL: URL!
        do {
            let link = try TemporaryVideoLink(source: video, directory: root.appendingPathComponent("links"))
            linkURL = link.url
            XCTAssertEqual(try Data(contentsOf: link.url), try Data(contentsOf: video))
            link.cleanup()
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: linkURL.path))
        XCTAssertThrowsError(try { () -> Void in
            let link = try TemporaryVideoLink(source: video, directory: root.appendingPathComponent("links"))
            linkURL = link.url
            defer { link.cleanup() }
            throw CocoaError(.fileReadCorruptFile)
        }())
        XCTAssertFalse(FileManager.default.fileExists(atPath: linkURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: video.path))
    }

    /// Every AVAssetReader path used to leave one link per read in the temp directory.
    func testStorageManagerReadersLeaveNoLinksBehind() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VideoLinks_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = StorageManager(storageRoot: root)
        try await storage.initialize(config: StorageConfig(
            storageRootPath: root.path, retentionDays: nil, maxStorageGB: nil, segmentDurationSeconds: 300
        ))

        let segmentID: VideoSegmentID
        do {
            let writer = try await storage.createSegmentWriter()
            segmentID = await writer.segmentID
            for index in 0..<2 {
                try await writer.appendFrame(CapturedFrame(
                    timestamp: Date(timeIntervalSince1970: 1_720_000_000 + Double(index)),
                    imageData: Data(repeating: 0x40, count: 64 * 64 * 4), width: 64, height: 64, bytesPerRow: 64 * 4
                ))
            }
            _ = try await writer.finalize()
        } catch {
            throw XCTSkip("HEVC encoding unavailable in test environment: \(error)")
        }

        let frameCount = try await storage.countFramesInSegment(id: segmentID)
        XCTAssertEqual(frameCount, 2)
        let isValid = try await storage.isVideoValid(id: segmentID)
        XCTAssertTrue(isValid)
        try await storage.applySegmentRewrite(
            segmentID: segmentID,
            plan: SegmentRewritePlan(redactions: [
                SegmentFrameRedaction(frameID: 1, frameIndex: 0, targets: [
                    SegmentRedactionTarget(
                        frameID: 1, nodeID: 1, normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    )
                ])
            ]),
            secret: "unit-test-secret"
        )

        let videoName = try await storage.getSegmentPath(id: segmentID).lastPathComponent
        let leftovers = [FileManager.default.temporaryDirectory, TemporaryVideoLink.defaultDirectory].flatMap { directory in
            ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
                .compactMap { try? FileManager.default.destinationOfSymbolicLink(atPath: $0.path) }
                .filter { $0.contains(root.lastPathComponent) && $0.contains(videoName) }
        }
        XCTAssertEqual(leftovers, [])
    }
}
