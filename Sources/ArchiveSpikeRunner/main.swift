import Foundation
import Shared
import Database
import Storage
import Archive

// Standalone runner for the iCloud archive tier spike. Exercises
// ArchiveManager.runOnce() and ArchiveRecall.search() end-to-end against a
// scratch database copy, without needing the full GUI app (which has an
// unrelated, pre-existing Dashboard type-check slowdown on this toolchain).
//
// Usage:
//   ArchiveSpikeRunner <db-path> <video-storage-root> <cloud-root> [search-query]
//
// Never point this at the real ~/Library/Application Support/Retrace -- it's
// meant to run against a `sqlite3 .backup` scratch copy only.

let arguments = CommandLine.arguments
guard arguments.count >= 4 else {
    print("Usage: ArchiveSpikeRunner <db-path> <video-storage-root> <cloud-root> [search-query]")
    exit(1)
}

let dbPath = arguments[1]
let videoStorageRoot = arguments[2]
let cloudRoot = arguments[3]
let searchQuery = arguments.count > 4 ? arguments[4] : nil

let realDataRoot = NSString(string: "~/Library/Application Support/Retrace").expandingTildeInPath
guard !dbPath.hasPrefix(realDataRoot) else {
    print("REFUSING: \(dbPath) is inside the real Retrace data directory. This runner must only target a scratch copy.")
    exit(1)
}

func run() async throws {
    print("=== Archive Spike Runner ===")
    print("DB: \(dbPath)")
    print("Video storage root: \(videoStorageRoot)")
    print("Cloud root: \(cloudRoot)")
    print("")

    let database = DatabaseManager(databasePath: dbPath, storageRootPath: videoStorageRoot)
    try await database.initialize()
    print("✓ Database initialized (migrations applied, including V20_ArchiveTier)")

    let imageExtractor = HEVCStorageExtractor(storageRoot: videoStorageRoot)
    let config = ArchiveConfig(
        ageThresholdDays: 365,
        cloudRootPath: cloudRoot,
        enabled: true,
        maxFramesPerRun: 5000
    )

    let manager = ArchiveManager(database: database, imageExtractor: imageExtractor, config: config)
    let summary = try await manager.runOnce()

    print("")
    print("=== Run summary ===")
    print("Buckets created: \(summary.bucketsCreated)")
    print("Frames archived: \(summary.framesArchived)")
    print("Wrote into a real iCloud container: \(summary.usedRealICloud)")
    print("Embedding availability: \(summary.embeddingAvailability)")

    if let searchQuery {
        print("")
        print("=== Recall test: \"\(searchQuery)\" ===")
        let recall = ArchiveRecall(database: database, config: config)
        let hits = try await recall.search(query: searchQuery, topK: 5)
        if hits.isEmpty {
            print("No hits (embedding unavailable, or nothing indexed yet).")
        } else {
            for hit in hits {
                let start = Date(timeIntervalSince1970: Double(hit.startDate) / 1000)
                print("- bucket \(hit.bucketID) [\(start)] similarity=\(hit.similarity) summary=\(hit.summary ?? "(none)")")
            }

            if let top = hits.first {
                let manifest = try await recall.fetchManifest(bucketID: top.bucketID)
                print("")
                print("Top hit manifest: \(manifest.frames.count) frames, \(manifest.thumbnails.count) thumbnails")
                if let sampleFrame = manifest.frames.first(where: { !$0.ocrText.isEmpty }) {
                    print("Sample OCR text: \(sampleFrame.ocrText.prefix(200))")
                }
            }
        }
    }

    try await database.close()
    print("")
    print("Done.")
}

let semaphore = DispatchSemaphore(value: 0)
var runError: Error?

Task {
    do {
        try await run()
    } catch {
        runError = error
    }
    semaphore.signal()
}

semaphore.wait()

if let runError {
    print("ERROR: \(runError)")
    exit(1)
}
