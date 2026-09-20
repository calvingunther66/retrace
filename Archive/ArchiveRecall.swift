import Foundation
import Shared
import Database

/// Recall path for archived data: embed a natural-language query, rank
/// buckets by cosine similarity against the local semantic index
/// (`archive_embedding`, always resident -- never itself synced), and only
/// then fetch + decompress the specific `.rtarchive` file for matching
/// buckets. Search/SearchManager can merge these hits into normal results,
/// tagged as archived, without touching the hot FTS path at all.
public actor ArchiveRecall {
    private let database: DatabaseManager
    private let cloudStore: ArchiveCloudStore
    private let embeddingService: EmbeddingService

    public init(database: DatabaseManager, config: ArchiveConfig) {
        self.database = database
        self.cloudStore = ArchiveCloudStore(rootPath: config.cloudRootPath)
        self.embeddingService = EmbeddingService()
    }

    public struct RecallHit: Sendable {
        public let bucketID: String
        public let startDate: Int64
        public let endDate: Int64
        public let similarity: Float
        public let summary: String?
    }

    /// Top-K buckets by cosine similarity to the query. In-memory scan over
    /// `archive_embedding` -- fine at bucket-per-day scale (hundreds to a few
    /// thousand rows/year); the VectorSearchTODO README's warning about O(N)
    /// scans becoming unsuitable applies at Rewind-scale row counts, not here.
    public func search(query: String, topK: Int = 5) async throws -> [RecallHit] {
        guard let queryVector = await embeddingService.embed(query) else {
            Log.info("[ArchiveRecall] No embedding available for query; archive recall skipped", category: .archive)
            return []
        }

        let indexed = try await database.getAllArchiveEmbeddings()
        let scored: [RecallHit] = indexed.compactMap { bucket in
            let vector = EmbeddingService.decode(bucket.vector, dimension: bucket.vectorDimension)
            guard !vector.isEmpty else { return nil }
            let similarity = EmbeddingService.cosineSimilarity(queryVector, vector)
            return RecallHit(
                bucketID: bucket.bucketID,
                startDate: bucket.startDate,
                endDate: bucket.endDate,
                similarity: similarity,
                summary: bucket.summary
            )
        }

        return scored.sorted { $0.similarity > $1.similarity }.prefix(topK).map { $0 }
    }

    /// Fetches and decompresses one bucket's manifest on demand.
    public func fetchManifest(bucketID: String) async throws -> ArchiveManifest {
        let indexed = try await database.getAllArchiveEmbeddings()
        guard let bucket = indexed.first(where: { $0.bucketID == bucketID }),
              let relativePath = bucket.cloudRelativePath else {
            throw ArchiveRecallError.bucketNotFound(bucketID)
        }

        let compressedData = try await cloudStore.read(relativePath: relativePath)
        // expectedSize is a decode-buffer sizing hint, not a correctness requirement
        guard let jsonData = ArchiveCompressor.gunzip(compressedData, expectedSize: compressedData.count * 8) else {
            throw ArchiveRecallError.decompressionFailed(bucketID)
        }

        return try JSONDecoder().decode(ArchiveManifest.self, from: jsonData)
    }
}

public enum ArchiveRecallError: Error, CustomStringConvertible {
    case bucketNotFound(String)
    case decompressionFailed(String)

    public var description: String {
        switch self {
        case .bucketNotFound(let id): return "Archive bucket not found or has no cloud path: \(id)"
        case .decompressionFailed(let id): return "Failed to decompress archive manifest for bucket: \(id)"
        }
    }
}
