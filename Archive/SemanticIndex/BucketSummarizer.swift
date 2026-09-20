import Foundation
import Shared
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Generates a short natural-language digest of an archive bucket using
/// Apple's on-device `FoundationModels` framework (macOS 26+, Apple
/// Intelligence-eligible hardware only). This is where "recall via Apple
/// foundation models" actually applies -- FoundationModels has no embedding
/// API, so vectors come from EmbeddingService/NLContextualEmbedding instead;
/// this type produces the human-readable summary stored alongside each
/// bucket's embedding.
///
/// Degrades to `nil` (embedding-only recall, no summary) whenever the
/// framework isn't present in the SDK, the OS is below macOS 26, or the
/// runtime reports the device/model unavailable -- never assumes availability.
public actor BucketSummarizer {
    public init() {}

    public func summarize(bucketDateDescription: String, sampleText: String) async -> String? {
        #if canImport(FoundationModels)
        guard #available(macOS 26.0, *) else {
            Log.info("[BucketSummarizer] macOS < 26, FoundationModels unavailable; skipping summary", category: .archive)
            return nil
        }
        return await summarizeIfAvailable(bucketDateDescription: bucketDateDescription, sampleText: sampleText)
        #else
        Log.info("[BucketSummarizer] FoundationModels not present in this SDK; skipping summary", category: .archive)
        return nil
        #endif
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func summarizeIfAvailable(bucketDateDescription: String, sampleText: String) async -> String? {
        let model = SystemLanguageModel.default
        guard case .available = model.availability else {
            Log.info("[BucketSummarizer] SystemLanguageModel unavailable on this device: \(model.availability)", category: .archive)
            return nil
        }

        let truncatedSample = String(sampleText.prefix(4000))
        guard !truncatedSample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        let prompt = """
            Below is on-screen text captured from a Mac over \(bucketDateDescription). \
            Write one short sentence (under 30 words) summarizing what the user was mostly doing, \
            suitable as a label for browsing archived history. No preamble, just the sentence.

            Captured text:
            \(truncatedSample)
            """

        do {
            let session = LanguageModelSession()
            let response = try await session.respond(to: prompt)
            let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        } catch {
            Log.warning("[BucketSummarizer] FoundationModels generation failed: \(error)", category: .archive)
            return nil
        }
    }
    #endif
}
