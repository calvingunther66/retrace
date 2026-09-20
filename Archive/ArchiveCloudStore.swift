import Foundation
import Shared

/// Writes/reads compressed archive bucket files as plain POSIX files under a
/// configurable root -- by default a folder inside iCloud Drive
/// (`~/Library/Mobile Documents/com~apple~CloudDocs/...`), letting the iCloud
/// Drive daemon handle the actual upload/sync. Retrace is unsandboxed so this
/// needs no entitlement or provisioning; the tradeoff (documented in the plan)
/// is no record-level conflict resolution and files are visible in Finder.
///
/// Deliberately NOT CloudKit: the current dev signing setup (self-signed
/// "Retrace Dev Local" cert) can't carry iCloud container entitlements without
/// real Apple Developer provisioning.
public actor ArchiveCloudStore {
    private let rootURL: URL
    private let fileExtension = "rtarchive"

    public init(rootPath: String) {
        self.rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
    }

    public var isCloudRootAvailable: Bool {
        FileManager.default.fileExists(atPath: rootURL.deletingLastPathComponent().path)
    }

    /// Writes one bucket's compressed manifest. Returns the path relative to
    /// `rootPath` (stored in `archive_bucket.cloudRelativePath`) and whether
    /// the write landed inside an actual iCloud container or just a local
    /// fallback directory (e.g. iCloud Drive disabled on this Mac).
    public func write(bucketID: String, startDate: Date, data: Data) throws -> (relativePath: String, isRealICloud: Bool) {
        let calendar = Calendar(identifier: .gregorian)
        let year = calendar.component(.year, from: startDate)
        let month = calendar.component(.month, from: startDate)
        let relativePath = String(format: "%04d/%02d/%@.%@", year, month, bucketID, fileExtension)

        let fileURL = rootURL.appendingPathComponent(relativePath)
        let directoryURL = fileURL.deletingLastPathComponent()

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)

        var coordinatorError: NSError?
        var writeError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: fileURL, options: .forReplacing, error: &coordinatorError) { url in
            do {
                try data.write(to: url, options: .atomic)
            } catch {
                writeError = error
            }
        }

        if let coordinatorError { throw coordinatorError }
        if let writeError { throw writeError }

        let isRealICloud = rootURL.path.contains("Mobile Documents")
        Log.info(
            "[ArchiveCloudStore] Wrote \(data.count) bytes to \(fileURL.path) (real iCloud container: \(isRealICloud))",
            category: .archive
        )
        return (relativePath, isRealICloud)
    }

    public func read(relativePath: String) throws -> Data {
        let fileURL = rootURL.appendingPathComponent(relativePath)

        // Best-effort: force a download if this file is an iCloud placeholder
        // that hasn't been pulled to this Mac yet.
        try? FileManager.default.startDownloadingUbiquitousItem(at: fileURL)

        var coordinatorError: NSError?
        var readData: Data?
        var readError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(readingItemAt: fileURL, options: [], error: &coordinatorError) { url in
            do {
                readData = try Data(contentsOf: url)
            } catch {
                readError = error
            }
        }

        if let coordinatorError { throw coordinatorError }
        if let readError { throw readError }
        guard let readData else {
            throw ArchiveCloudStoreError.fileNotFound(relativePath)
        }
        return readData
    }

    /// Best-effort download status check via NSURLResourceKey, when the file
    /// actually lives in an iCloud ubiquity container.
    public func downloadStatus(relativePath: String) -> String {
        let fileURL = rootURL.appendingPathComponent(relativePath)
        guard let values = try? fileURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]) else {
            return "unknown"
        }
        return values.ubiquitousItemDownloadingStatus?.rawValue ?? "not-ubiquitous"
    }
}

public enum ArchiveCloudStoreError: Error, CustomStringConvertible {
    case fileNotFound(String)

    public var description: String {
        switch self {
        case .fileNotFound(let path):
            return "Archive file not found at relative path: \(path)"
        }
    }
}
