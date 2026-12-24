import Foundation
import Shared

/// AVFoundation needs an MP4 extension to open our extensionless recordings, so readers
/// go through a symbolic link. The caller owns the link and must call `cleanup()` once
/// all reader work has finished, including on errors (use `defer`).
struct TemporaryVideoLink: Sendable {
    static let defaultDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent(AppPaths.logSubsystem + ".video-read-links", isDirectory: true)

    let url: URL
    private let ownsLink: Bool

    init(source: URL, directory: URL = TemporaryVideoLink.defaultDirectory) throws {
        guard source.pathExtension.lowercased() != "mp4" else {
            url = source
            ownsLink = false
            return
        }

        // A UUID keeps concurrent readers of the same video from colliding.
        let linkURL = directory.appendingPathComponent(UUID().uuidString + ".mp4")
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: source)
        } catch {
            Log.error("[TemporaryVideoLink] Failed to create link \(linkURL.path)", category: .storage, error: error)
            throw StorageError.fileWriteFailed(path: linkURL.path, underlying: error.localizedDescription)
        }
        url = linkURL
        ownsLink = true
    }

    /// Removes the link only; the recording it points to is never touched.
    func cleanup() {
        if ownsLink { try? FileManager.default.removeItem(at: url) }
    }
}
