import Foundation
import NaturalLanguage
import Shared

/// Produces vector embeddings for the local semantic index using Apple's
/// on-device `NLContextualEmbedding` (NaturalLanguage framework, macOS 14+).
///
/// Note on "Apple foundation models": `FoundationModels` itself has no
/// embedding API -- it's a generation/guided-output surface
/// (SystemLanguageModel / LanguageModelSession), confirmed by inspecting the
/// framework binary in the Xcode-beta SDK during planning. Real on-device
/// vectors come from here; FoundationModels is used separately in
/// BucketSummarizer for natural-language bucket digests and (later) query
/// interpretation.
///
/// The package's deployment target stays macOS 13 (matching the rest of the
/// app) even though NLContextualEmbedding needs macOS 14+, so the actual
/// embedder is type-erased behind `Any?` and every NLContextualEmbedding call
/// is confined to `@available(macOS 14, *)`-marked private methods reached
/// only after a runtime `#available` check -- never a stored property or
/// declaration of the restricted type at the actor's top level.
public actor EmbeddingService {
    public enum Availability: Sendable, Equatable {
        case available(dimension: Int)
        case unavailable(reason: String)
    }

    private let language: NLLanguage
    private var embedderBox: Any?

    public init(language: NLLanguage = .english) {
        self.language = language
    }

    public func checkAvailability() -> Availability {
        guard #available(macOS 14.0, *) else {
            return .unavailable(reason: "Requires macOS 14.0 or later (NLContextualEmbedding)")
        }
        return checkAvailabilityOnSupportedOS()
    }

    /// Mean-pooled sentence-level embedding over the text's token vectors.
    /// Returns nil (rather than throwing) when the model isn't available, so
    /// callers degrade to FTS-only recall instead of failing the whole run.
    public func embed(_ text: String) async -> [Float]? {
        guard #available(macOS 14.0, *) else {
            Log.info("[EmbeddingService] macOS < 14, NLContextualEmbedding unavailable", category: .archive)
            return nil
        }
        return await embedOnSupportedOS(text)
    }

    @available(macOS 14.0, *)
    private func checkAvailabilityOnSupportedOS() -> Availability {
        guard let embedder = NLContextualEmbedding(language: language) else {
            return .unavailable(reason: "No contextual embedding model registered for \(language.rawValue) on this OS")
        }
        guard embedder.hasAvailableAssets else {
            return .unavailable(reason: "Contextual embedding model assets are not downloaded on this Mac")
        }
        return .available(dimension: embedder.dimension)
    }

    @available(macOS 14.0, *)
    private func embedOnSupportedOS(_ text: String) async -> [Float]? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let embedder: NLContextualEmbedding
        if let existing = embedderBox as? NLContextualEmbedding {
            embedder = existing
        } else {
            guard let candidate = NLContextualEmbedding(language: language), candidate.hasAvailableAssets else {
                Log.warning("[EmbeddingService] NLContextualEmbedding unavailable for \(language.rawValue)", category: .archive)
                return nil
            }
            do {
                try candidate.load()
            } catch {
                Log.warning("[EmbeddingService] Failed to load embedding model: \(error)", category: .archive)
                return nil
            }
            embedderBox = candidate
            embedder = candidate
        }

        do {
            let result = try embedder.embeddingResult(for: trimmed, language: language)
            var sum = [Double](repeating: 0, count: embedder.dimension)
            var tokenCount = 0
            result.enumerateTokenVectors(in: trimmed.startIndex..<trimmed.endIndex) { vector, _ in
                for i in 0..<vector.count {
                    sum[i] += vector[i]
                }
                tokenCount += 1
                return true
            }
            guard tokenCount > 0 else { return nil }
            return sum.map { Float($0 / Double(tokenCount)) }
        } catch {
            Log.warning("[EmbeddingService] Embedding failed: \(error)", category: .archive)
            return nil
        }
    }

    // MARK: - Data <-> [Float] helpers for the archive_embedding.vector BLOB

    public static func encode(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func decode(_ data: Data, dimension: Int) -> [Float] {
        guard data.count == dimension * MemoryLayout<Float>.size else { return [] }
        return data.withUnsafeBytes { rawBuffer in
            Array(rawBuffer.bindMemory(to: Float.self))
        }
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, normA: Float = 0, normB: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            normA += a[i] * a[i]
            normB += b[i] * b[i]
        }
        let denominator = (normA.squareRoot() * normB.squareRoot())
        guard denominator > 0 else { return 0 }
        return dot / denominator
    }
}
