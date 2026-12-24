import Foundation
import Shared

/// Main search manager implementing SearchProtocol
/// Coordinates query parsing, FTS search, and result ranking
public actor SearchManager: SearchProtocol {

    // MARK: - Dependencies

    private let database: any DatabaseProtocol
    private let ftsEngine: any FTSProtocol
    private let queryParser: QueryParser
    private let resultRanker: ResultRanker
    private let vectorEngine: AcceleratedVectorEngine?
    private let entityMesh: EntityMeshManager?
    // ⚠️ RELEASE 2 ONLY - Search highlighting removed for Release 1
    // private let snippetGenerator: SnippetGenerator

    // MARK: - State

    private var config: SearchConfig
    private var isInitialized = false

    /// When true, frames that only the dense-vector index matched (no OCR or semantic-FTS hit) may
    /// fill unused result slots, after being post-filtered against the active `SearchFilters`.
    /// Off by default: vector hits otherwise only corroborate (upgrade) frames FTS already found.
    private let vectorOnlyEntryEnabled: Bool

    /// Minimum cosine similarity for a vector candidate to count at all.
    private static let minimumVectorSimilarity: Float = 0.20

    // Statistics
    private var totalSearches = 0
    private var searchTimes: [Double] = []

    // MARK: - Initialization

    public init(
        database: any DatabaseProtocol,
        ftsEngine: any FTSProtocol,
        vectorEngine: AcceleratedVectorEngine? = nil,
        entityMesh: EntityMeshManager? = nil,
        vectorOnlyEntryEnabled: Bool = false
    ) {
        self.vectorOnlyEntryEnabled = vectorOnlyEntryEnabled
        self.database = database
        self.ftsEngine = ftsEngine
        self.vectorEngine = vectorEngine
        self.entityMesh = entityMesh
        self.queryParser = QueryParser()
        self.resultRanker = ResultRanker()
        // ⚠️ RELEASE 2 ONLY - Search highlighting removed for Release 1
        // self.snippetGenerator = SnippetGenerator()
        self.config = .default
    }

    // MARK: - SearchProtocol: Lifecycle

    public func initialize(config: SearchConfig) async throws {
        self.config = config
        isInitialized = true
        Log.info("Search manager initialized", category: .search)
    }

    // MARK: - SearchProtocol: Full-Text Search

    public func search(query: SearchQuery) async throws -> SearchResults {
        try await performSearch(query: query, matchAny: false)
    }

    /// Search tailored for building "Ask AI" context from a raw natural-language question rather
    /// than a deliberate keyword search. `search(query:)` ANDs every significant term together
    /// (required so a precise keyword search stays precise), which means a full question like
    /// "when was my 5 hour window going to reset" — 8+ significant tokens that must ALL appear
    /// verbatim in the same frame's OCR text — matches essentially nothing. This ORs the terms
    /// instead (after dropping common stopwords, so "the"/"was"/"to" don't just match everything
    /// and drown out the terms that actually matter), so the AI gets whatever frames are at least
    /// loosely related instead of a hard "no matching records" every time someone asks a real
    /// question instead of typing search keywords.
    public func searchForAIContext(question: String, filters: SearchFilters = .none, limit: Int = 30) async throws -> SearchResults {
        let query = SearchQuery(text: question, filters: filters, limit: limit, offset: 0)
        return try await performSearch(query: query, matchAny: true)
    }

    /// FTS5 error text can quote the query ("syntax error near ..."), so only the error's identity is logged.
    private static func logLabel(for error: Error) -> String {
        (error as? any RetraceError)?.errorCode ?? String(describing: type(of: error))
    }

    private func performSearch(query: SearchQuery, matchAny: Bool) async throws -> SearchResults {
        guard isInitialized else {
            Log.error("[SearchManager] Search attempted before search manager is initialized", category: .search)
            throw SearchError.indexNotReady
        }

        let startTime = Date()

        // Validate query
        let validationErrors = queryParser.validate(query: query)
        if !validationErrors.isEmpty {
            let reason = validationErrors.first?.message ?? "Invalid query"
            let error = SearchError.invalidQuery(reason: reason)
            Log.warning("[SearchManager] Invalid search query (length=\(query.text.count)): \(reason)", category: .search)
            throw error
        }

        // Parse query
        let parsed = try queryParser.parse(rawQuery: query.text)

        // Build FTS query
        let searchableColumnsFTSQuery = Self.buildScopedFTSQuery(for: parsed, matchAny: matchAny)
        // Never log what was searched for: queries are as private as the screen text they match.
        Log.debug("[SearchManager] Parsed query: length=\(query.text.count), terms=\(parsed.searchTerms.count), phrases=\(parsed.phrases.count), excluded=\(parsed.excludedTerms.count)", category: .search)

        // Build filters
        var filters = query.filters
        if let appFilter = parsed.appFilter {
            filters = SearchFilters(
                startDate: filters.startDate ?? parsed.dateRange.start,
                endDate: filters.endDate ?? parsed.dateRange.end,
                dateRanges: filters.dateRanges,
                appBundleIDs: [appFilter],
                excludedAppBundleIDs: filters.excludedAppBundleIDs,
                selectedTagIds: filters.selectedTagIds,
                excludedTagIds: filters.excludedTagIds,
                hiddenFilter: filters.hiddenFilter,
                commentFilter: filters.commentFilter,
                windowNameFilter: filters.windowNameFilter,
                browserUrlFilter: filters.browserUrlFilter
            )
        } else if parsed.dateRange.start != nil || parsed.dateRange.end != nil {
            filters = SearchFilters(
                startDate: filters.startDate ?? parsed.dateRange.start,
                endDate: filters.endDate ?? parsed.dateRange.end,
                dateRanges: filters.dateRanges,
                appBundleIDs: filters.appBundleIDs,
                excludedAppBundleIDs: filters.excludedAppBundleIDs,
                selectedTagIds: filters.selectedTagIds,
                excludedTagIds: filters.excludedTagIds,
                hiddenFilter: filters.hiddenFilter,
                commentFilter: filters.commentFilter,
                windowNameFilter: filters.windowNameFilter,
                browserUrlFilter: filters.browserUrlFilter
            )
        }

        // Execute FTS search (local OCR text — the primary, higher-fidelity index).
        // Sanitization in QueryTokenizer.sanitizeFTSTerm should strip all FTS5-significant
        // characters before a query reaches here, but this defensive fallback (mirroring the
        // semantic-index call below) ensures any edge case that slips through produces empty
        // results instead of crashing search outright.
        var ftsMatches: [FTSMatch] = []
        do {
            ftsMatches = try await ftsEngine.search(
                query: searchableColumnsFTSQuery,
                filters: filters,
                limit: query.limit,
                offset: query.offset
            )
        } catch {
            Log.warning("[SearchManager] OCR FTS search failed (queryLength=\(query.text.count)), returning no OCR matches: \(Self.logLabel(for: error))", category: .search)
            ftsMatches = []
        }

        // Also search the AI-generated visual-description index — but only on the first page.
        // OCR and semantic are two independent FTS indexes each paginated by their own
        // rank-ordered offset; merging both on every page would duplicate/skip frames across
        // pages once offset > 0 (there's no way to express "page 2 of the merged, re-ranked
        // set" as an offset into either individual index). Restricting the merge to offset==0
        // means later pages fall back to OCR-only, which is a real limitation (semantic-only
        // matches beyond page 1 won't surface) but a correct one, rather than a subtly broken
        // Search the AI semantic index on page 0 (offset == 0) to surface visual & topic descriptions.
        var semanticMatches: [FTSMatch] = []
        if query.offset == 0 {
            let semanticFTSQuery = Self.buildSemanticFTSQuery(for: parsed, matchAny: matchAny)
            do {
                semanticMatches = try await ftsEngine.searchSemantic(
                    query: semanticFTSQuery,
                    filters: filters,
                    limit: query.limit,
                    offset: 0
                )
            } catch {
                // Semantic index is an additive enhancement — never let it break OCR search.
                Log.warning("[SearchManager] Semantic search failed, continuing with OCR-only results: \(Self.logLabel(for: error))", category: .search)
                semanticMatches = []
            }
        }

        // Dense Vector Similarity Search. Embed what the user is actually looking for (parsed terms
        // and phrases), not the raw string: operators like `app:Chrome`, `after:2024-01-01` or
        // `-excluded` would otherwise be embedded as if they were content.
        var vectorCandidates: [(frameID: FrameID, similarity: Float)] = []
        if let vectorEngine, let vectorQueryText = Self.vectorQueryText(for: parsed) {
            let qVec = await vectorEngine.embedTextOnDevice(vectorQueryText)
            if qVec.contains(where: { $0 != 0 }) {
                // Vector-only entry is filtered after retrieval, and the global top-K rarely
                // intersects a narrow filter, so over-fetch when that path is on.
                let useVectorOnly = vectorOnlyEntryEnabled && query.offset == 0
                let fetchLimit = useVectorOnly ? max(query.limit * 5, 100) : query.limit
                do {
                    let nearest = try await vectorEngine.searchNearest(queryVector: qVec, limit: fetchLimit)
                    vectorCandidates = nearest.filter { $0.similarity >= Self.minimumVectorSimilarity }
                } catch {
                    // Additive signal; never let it break OCR search.
                    Log.warning("[SearchManager] Vector search failed, continuing without it: \(error.localizedDescription)", category: .search)
                }
            }
        }
        let vectorFrameIDs = Set(vectorCandidates.map(\.frameID))

        // Merge results:
        // 1. Corroborated frames that match BOTH OCR and (Semantic FTS or Dense Vector) rank highest (.both).
        // 2. High-signal semantic matches that OCR missed (.semantic).
        // 3. Raw OCR-only matches (.ocr).
        let semanticFrameIDs = Set(semanticMatches.map(\.frameID)).union(vectorFrameIDs)
        var seenFrameIDs = Set<FrameID>()
        var mergedMatches: [(match: FTSMatch, matchSource: SearchResult.MatchSource)] = []

        // Pass 1: Corroborated matches (present in both OCR and semantic/vector)
        for match in ftsMatches where semanticFrameIDs.contains(match.frameID) {
            guard mergedMatches.count < query.limit else { break }
            mergedMatches.append((match, .both))
            seenFrameIDs.insert(match.frameID)
        }

        // Pass 2: Semantic matches (visual summaries, on-device topic descriptions)
        for match in semanticMatches where !seenFrameIDs.contains(match.frameID) {
            guard mergedMatches.count < query.limit else { break }
            mergedMatches.append((match, .semantic))
            seenFrameIDs.insert(match.frameID)
        }

        // Pass 3: Remaining OCR-only matches
        for match in ftsMatches where !seenFrameIDs.contains(match.frameID) {
            guard mergedMatches.count < query.limit else { break }
            mergedMatches.append((match, .ocr))
            seenFrameIDs.insert(match.frameID)
        }

        // Pass 4 (flagged): vector-only matches fill slots left over after FTS, post-filtered
        // against the active filters. First page only, for the same pagination reason as the
        // semantic-FTS merge above.
        var vectorOnlyResults: [SearchResult] = []
        if vectorOnlyEntryEnabled, query.offset == 0, mergedMatches.count < query.limit {
            vectorOnlyResults = await resolveVectorOnlyResults(
                candidates: vectorCandidates,
                excluding: seenFrameIDs,
                filters: filters,
                slots: query.limit - mergedMatches.count
            )
        }

        // Convert FTS matches to SearchResults
        var results: [SearchResult] = []
        // One batched lookup for segment info instead of one query per match.
        let framesByID = try await database.getFrames(ids: mergedMatches.map { $0.0.frameID })
        for (match, matchSource) in mergedMatches {
            if let frame = framesByID[match.frameID] {
                // ⚠️ RELEASE 2 ONLY - Use simple matched text extraction for Release 1
                let matchedText = match.snippet.components(separatedBy: " ").prefix(5).joined(separator: " ")

                Log.debug("[SearchManager] Creating SearchResult: frameID=\(match.frameID.value), videoID=\(match.videoID.value), frameIndex=\(match.frameIndex), snippetLength=\(match.snippet.count), matchSource=\(matchSource)", category: .search)

                let result = SearchResult(
                    id: match.frameID,
                    timestamp: match.timestamp,
                    snippet: match.snippet,
                    matchedText: matchedText,
                    relevanceScore: normalizeRank(match.rank),
                    metadata: FrameMetadata(
                        appBundleID: nil,
                        appName: match.appName,
                        windowName: match.windowName,
                        browserURL: nil
                    ),
                    segmentID: frame.segmentID,
                    videoID: match.videoID,
                    frameIndex: match.frameIndex,
                    matchSource: matchSource
                )
                results.append(result)
            }
        }

        results.append(contentsOf: vectorOnlyResults)

        // Rank results
        let rankedResults = resultRanker.rank(results, forQuery: query.text)

        // Filter by minimum relevance score
        let filteredResults = rankedResults.filter { $0.relevanceScore >= config.minimumRelevanceScore }

        let searchTimeMs = Int(Date().timeIntervalSince(startTime) * 1000)

        // Update statistics
        totalSearches += 1
        searchTimes.append(Double(searchTimeMs))

        Log.info("[SearchManager] Search (queryLength=\(query.text.count)) returned \(filteredResults.count) results in \(searchTimeMs)ms", category: .search)

        return SearchResults(
            query: query,
            results: filteredResults,
            searchTimeMs: searchTimeMs
        )
    }

    /// Text to embed for the dense-vector query: the parsed terms and phrases only. Nil when the
    /// query has no content words (e.g. a bare `app:Chrome`), in which case vector search is skipped.
    static func vectorQueryText(for parsed: ParsedQuery) -> String? {
        let parts = (parsed.searchTerms + parsed.phrases)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Resolves vector-only candidates (best similarity first) into results, admitting a frame only
    /// if it passes `VectorCandidateFilter`. Bounded: at most `slots` results and one frame lookup
    /// per candidate examined.
    private func resolveVectorOnlyResults(
        candidates: [(frameID: FrameID, similarity: Float)],
        excluding seen: Set<FrameID>,
        filters: SearchFilters,
        slots: Int
    ) async -> [SearchResult] {
        // Fail closed before touching the database when the filters cannot be honored.
        guard slots > 0, VectorCandidateFilter.canEvaluate(filters) else { return [] }

        var out: [SearchResult] = []
        for candidate in candidates where !seen.contains(candidate.frameID) {
            guard out.count < slots else { break }
            guard let frame = try? await database.getFrame(id: candidate.frameID),
                  frame.isEncodedToVideo,
                  VectorCandidateFilter.admits(frame, filters: filters) else { continue }

            let ocr = try? await database.getOCRTextForFrame(frameID: candidate.frameID.value)
            let text = (ocr?.mainText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let snippet = text.isEmpty ? (frame.metadata.windowName ?? "") : String(text.prefix(160))
            out.append(SearchResult(
                id: frame.id,
                timestamp: frame.timestamp,
                snippet: snippet,
                matchedText: snippet.components(separatedBy: " ").prefix(5).joined(separator: " "),
                relevanceScore: Double(candidate.similarity),
                metadata: frame.metadata,
                segmentID: frame.segmentID,
                videoID: frame.videoID,
                frameIndex: frame.frameIndexInSegment,
                matchSource: .semantic
            ))
        }
        return out
    }

    public func search(text: String, limit: Int) async throws -> SearchResults {
        return try await search(query: SearchQuery(text: text, limit: limit))
    }

    public func getSuggestions(prefix: String, limit: Int) async throws -> [String] {
        guard isInitialized else {
            throw SearchError.indexNotReady
        }

        // Use prefix search to find matching terms
        // Search for "prefix*" to get documents containing words starting with prefix.
        // Sanitize first: an unescaped literal paren/quote/etc. in `prefix` (e.g. typed while
        // autocompleting `foo(bar`) would otherwise flow straight into the text:()/otherText:()
        // wrap below and produce a malformed FTS5 MATCH expression — the same root cause as
        // finding #19, just for the suggestions path rather than the main search path.
        let sanitizedPrefix = QueryTokenizer.sanitizeFTSTerm(prefix)
        let prefixQuery = scopeToSearchableColumns("\(sanitizedPrefix)*")

        do {
            let results = try await ftsEngine.search(
                query: prefixQuery,
                filters: SearchFilters(),
                limit: min(limit * 3, 100),  // Get more results to extract unique words
                offset: 0
            )

            // Extract unique words from snippets that start with prefix
            var suggestions = Set<String>()
            let lowercasePrefix = prefix.lowercased()

            for match in results {
                // Parse words from snippet
                let words = match.snippet
                    .components(separatedBy: CharacterSet.whitespacesAndNewlines)
                    .map { word in
                        // Remove punctuation
                        word.trimmingCharacters(in: CharacterSet.punctuationCharacters)
                            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
                            .lowercased()
                    }
                    .filter { word in
                        // Only keep words that start with prefix
                        !word.isEmpty && word.hasPrefix(lowercasePrefix)
                    }

                suggestions.formUnion(words)

                if suggestions.count >= limit {
                    break
                }
            }

            // Return sorted suggestions
            return Array(suggestions)
                .sorted()
                .prefix(limit)
                .map { $0 }
        } catch {
            // If prefix search fails (e.g., empty prefix), return empty
            return []
        }
    }


    // MARK: - SearchProtocol: Indexing

    public func index(text: ExtractedText, segmentId: Int64, frameId: Int64) async throws -> Int64 {
        guard isInitialized else {
            throw SearchError.indexNotReady
        }

        // Skip empty text
        guard !text.isEmpty else {
            // Return 0 for empty text (no docid assigned)
            return 0
        }

        // Use Rewind-compatible FTS insertion:
        // 1. INSERT INTO searchRanking_content (c0, c1, c2) → get docid
        // 2. INSERT INTO doc_segment (docid, segmentId, frameId)
        // chromeText is now populated from UI chrome separation (menu bar, dock, status bar)
        let docid = try await database.indexFrameText(
            mainText: text.fullText,                       // c0: Main OCR text (excluding chrome)
            chromeText: text.chromeText.isEmpty ? nil : text.chromeText, // c1: UI chrome text
            windowTitle: text.metadata.windowName,         // c2: Window title
            segmentId: segmentId,
            frameId: frameId
        )

        // Log.debug("Indexed FTS content \(docid) for frame \(frameId)", category: .search)

        return docid
    }

    public func removeFromIndex(frameID: FrameID) async throws {
        // Delete FTS content and doc_segment for this frame
        try await database.deleteFTSContent(frameId: frameID.value)
        Log.debug("Removed FTS content for frame \(frameID.value)", category: .search)
    }

    public func rebuildIndex() async throws {
        Log.info("Rebuilding FTS index", category: .search)
        try await ftsEngine.rebuildIndex()
        Log.info("FTS index rebuild complete", category: .search)
    }

    // MARK: - SearchProtocol: Statistics

    public func getStatistics() async -> SearchStatistics {
        let dbStats = (try? await database.getStatistics()) ?? DatabaseStatistics(
            frameCount: 0,
            segmentCount: 0,
            documentCount: 0,
            databaseSizeBytes: 0,
            oldestFrameDate: nil,
            newestFrameDate: nil
        )

        let avgSearchTime = searchTimes.isEmpty ? 0.0 : searchTimes.reduce(0, +) / Double(searchTimes.count)

        return SearchStatistics(
            totalDocuments: dbStats.documentCount,
            totalSearches: totalSearches,
            averageSearchTimeMs: avgSearchTime
        )
    }

    // MARK: - Private Helpers

    /// Normalize BM25 rank to 0-1 relevance score
    private func normalizeRank(_ bm25Rank: Double) -> Double {
        // BM25 returns negative values (more negative = better match)
        // Normalize to 0-1 range: higher score for more negative BM25
        return -bm25Rank / (1.0 + abs(bm25Rank))
    }

    /// Scope a plain FTS query to OCR columns only (`text` + `otherText`), excluding `title`.
    /// This is used for include-only helper queries (e.g. suggestions).
    private func scopeToSearchableColumns(_ query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return query }
        return "((text:(\(trimmed))) OR (otherText:(\(trimmed))))"
    }

    /// Build an FTS query that searches OCR columns and applies exclusions globally.
    /// Example: `haseab -wave` becomes:
    /// `((text:(haseab*)) OR (otherText:(haseab*))) NOT ((text:(wave)) OR (otherText:(wave)))`
    public static func buildScopedFTSQuery(for parsed: ParsedQuery, matchAny: Bool = false) -> String {
        let includeQuery = buildIncludeFTSQuery(for: parsed, matchAny: matchAny)
        let trimmedInclude = includeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInclude.isEmpty else { return includeQuery }

        var query = "((text:(\(trimmedInclude))) OR (otherText:(\(trimmedInclude))))"
        for excluded in parsed.excludedTerms {
            let escaped = QueryTokenizer.sanitizeFTSTerm(excluded)
            let excludedToken = excluded.contains(where: \.isWhitespace) ? "\"\(escaped)\"" : escaped
            let excludedScope = "((text:(\(excludedToken))) OR (otherText:(\(excludedToken))))"
            query = "(\(query) NOT \(excludedScope))"
        }

        return query
    }

    /// Build an FTS query for the semantic (AI description) index. Unlike
    /// `buildScopedFTSQuery`, this is NOT column-scoped — `semanticRanking` has a single
    /// `description` column, so a `text:`/`otherText:` prefix (valid only on the OCR table)
    /// would be a malformed FTS5 column reference here.
    public static func buildSemanticFTSQuery(for parsed: ParsedQuery, matchAny: Bool = false) -> String {
        let includeQuery = buildIncludeFTSQuery(for: parsed, matchAny: matchAny)
        let trimmedInclude = includeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedInclude.isEmpty else { return includeQuery }

        var query = trimmedInclude
        for excluded in parsed.excludedTerms {
            let escaped = QueryTokenizer.sanitizeFTSTerm(excluded)
            let excludedToken = excluded.contains(where: \.isWhitespace) ? "\"\(escaped)\"" : escaped
            query = "(\(query) NOT \(excludedToken))"
        }

        return query
    }

    /// Common words dropped only in `matchAny` mode — ORing them in would match nearly every
    /// frame's OCR text and drown out the terms that actually distinguish the query.
    /// `matchAny` mode is used for AI-context gathering, not user-facing keyword search, where
    /// dropping stopwords the user explicitly typed would be surprising.
    private static let aiContextStopwords: Set<String> = [
        "a", "an", "the", "of", "to", "in", "on", "for", "and", "or", "but", "was", "were",
        "is", "are", "am", "be", "been", "being", "my", "your", "his", "her", "its", "our",
        "their", "i", "you", "he", "she", "it", "we", "they", "when", "what", "where", "who",
        "why", "how", "did", "do", "does", "had", "have", "has", "having", "last", "going",
        "with", "at", "as", "by", "from", "about", "this", "that", "these", "those", "will",
        "would", "could", "should", "can", "not", "no"
    ]

    private static func buildIncludeFTSQuery(for parsed: ParsedQuery, matchAny: Bool = false) -> String {
        var parts: [String] = []

        for term in parsed.searchTerms {
            if matchAny && aiContextStopwords.contains(term.lowercased()) { continue }
            let escaped = QueryTokenizer.sanitizeFTSTerm(term)
            parts.append("\(escaped)*")
        }

        for phrase in parsed.phrases {
            let escaped = QueryTokenizer.sanitizeFTSTerm(phrase)
            parts.append("\"\(escaped)\"")
        }

        // A pure-stopword question ("how did you do that", "what was it about") can leave
        // `parts` empty once every term is filtered out above — FTS5 rejects an empty MATCH
        // expression outright, which would make the AI-context fallback throw and silently fall
        // back to zero context (exactly the failure this fallback exists to avoid). Degrade to
        // ORing every term unfiltered rather than producing a query FTS5 can't even parse; at
        // worst that's a weak, low-precision match, which is still strictly better than none.
        if matchAny && parts.isEmpty && !parsed.searchTerms.isEmpty {
            parts = parsed.searchTerms.map { "\(QueryTokenizer.sanitizeFTSTerm($0))*" }
        }

        return parts.joined(separator: matchAny ? " OR " : " ")
    }
}
