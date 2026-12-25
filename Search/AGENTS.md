# SEARCH Agent Instructions

You are responsible for the **Search** module of Retrace. Your job is to implement search functionality including query parsing, full-text search via SQLite FTS5, and result ranking.

**Status**: ✅ Full-text search with FTS5 fully implemented. Query parser supports filters (app:, date:, -exclude). ✅ Dense vector/semantic search is also implemented — collectively the **Cognitive Memory System (CMS)**: a SIMD/BLAS vector engine (`AcceleratedVectorEngine`, using Apple Accelerate + NaturalLanguage embeddings — **not** llama.cpp), a knowledge graph over extracted entities (`EntityMeshManager`), episodic clustering of frames into sessions (`CognitiveSessionizer`), a multi-hop reasoner over the mesh/episodes (`CognitiveReasoner`), and an OpenRouter-backed semantic indexing pipeline (`Search/OpenRouter/`).

## Your Directory

```
Search/
├── SearchManager.swift            # Main SearchProtocol implementation (FTS5)
├── IngestionManager.swift         # Search index ingestion pipeline
├── QueryParser/
│   ├── QueryParser.swift          # QueryParserProtocol implementation
│   └── QueryTokenizer.swift       # Shared query tokenization + shell-option classification
├── Ranking/
│   └── ResultRanker.swift         # Rank and sort results
├── VectorSearch/
│   └── AcceleratedVectorEngine.swift # Dense vector engine: Accelerate BLAS + NaturalLanguage embeddings
├── EntityMesh/
│   └── EntityMeshManager.swift    # Knowledge graph built from entities extracted from indexed text
├── Episodic/
│   └── CognitiveSessionizer.swift # Clusters frames into episodic sessions
├── Reasoning/
│   └── CognitiveReasoner.swift    # Multi-hop reasoning over the entity mesh + episodic sessions
├── AIQuery/
│   ├── AIAgentTools.swift         # Tool-use agent tools (list_apps, search_screen with single-app isolation + word search, browse_app, get_frame_text); pure query parsing/app resolution
│   ├── AIScreenAgent.swift        # Tool-calling answer loop over OpenRouter; primary Ask-AI path, falls back to planner/retriever on failure
│   ├── AIQueryPlanner.swift       # Deterministic question planner: facets, app scope, recency, time range
│   ├── AIEvidenceRetriever.swift  # Executes a plan: relaxing FTS tiers, progressive recency windows, episodes, keyword-in-context evidence
│   ├── AISearchMemory.swift       # Persistent learned search hints (bundle IDs + phrases) in <storage>/ai_search_memory.json — structured only, never prompt text
│   ├── AISearchLearning.swift     # Learns from cited, covering evidence after an answer; feedback/eviction for hints
│   ├── AITimeResolver.swift       # Resolves "Resets in 4 hr" / "Resets Sat 12:00 PM" into absolute times against the capture time (in code, not by the model)
│   └── AIQueryRefiner.swift       # Model-assisted query refinement for weak facets (sees question + stats, never screen text); evidence merging
├── OnDevice/
│   └── OnDeviceLanguageModel.swift # Apple FoundationModels provider: on-device (default) + Private Cloud Compute tier; token-budgeted prompts; OnDeviceTransport
├── OpenRouter/
│   ├── OpenRouterClient.swift               # OpenRouter API client (describeFramesDetailed returns finish_reason/usage/bytes/latency; max_tokens scales with batch size)
│   ├── OpenRouterToolChat.swift             # chatWithTools: one function-calling chat completion (tools/tool_calls)
│   ├── DescriptionSalvageParser.swift       # Per-entry tolerant parser for batched vision replies (keeps every complete entry; never indexes a half-written one)
│   └── OpenRouterGranularSearchCoordinator.swift # OpenRouter-backed semantic indexing pipeline
└── Tests/
    ├── QueryParserTests.swift
    ├── AIAgentToolsTests.swift
    ├── AIQueryPlannerTests.swift
    ├── AISearchMemoryTests.swift
    ├── AIQueryRefinerTests.swift
    ├── AITimeResolverTests.swift
    ├── OnDeviceLanguageModelTests.swift
    ├── DescriptionSalvageParserTests.swift
    ├── CognitiveMemorySystemTests.swift
    └── TestLogger.swift
```

Dense vectors persist as `vectors.bin` plus an append-only `vectors.journal` under the storage root (`VectorSearch/AcceleratedVectorEngine.swift`); anything that copies or deletes one must handle both. CMS persistence lives outside this directory: `Database/Queries/CognitiveMemoryQueries.swift`, `Database/Migrations/V21_CognitiveMemorySystem.swift`, and the shared protocols in `Shared/Protocols/CognitiveMemoryProtocols.swift` (`CognitiveSessionizerProtocol`, `EntityMeshProtocol`, `AcceleratedVectorEngineProtocol`, `CognitiveReasonerProtocol`).

## Protocols You Must Implement

### 1. `SearchProtocol` (from `Shared/Protocols/SearchProtocol.swift`)
- Full-text search via FTS5
- Indexing text content
- Search statistics

### 2. `QueryParserProtocol` (from `Shared/Protocols/SearchProtocol.swift`)
- Parse query syntax
- Extract filters (app:, date:, -exclude)

### 3. CMS Protocols (from `Shared/Protocols/CognitiveMemoryProtocols.swift`)
- `AcceleratedVectorEngineProtocol` — dense vector indexing/search (implemented by `AcceleratedVectorEngine`)
- `EntityMeshProtocol` — knowledge graph over extracted entities (implemented by `EntityMeshManager`)
- `CognitiveSessionizerProtocol` — episodic clustering (implemented by `CognitiveSessionizer`)
- `CognitiveReasonerProtocol` — multi-hop reasoning (implemented by `CognitiveReasoner`)

**Note**: `EmbeddingProtocol`/`VectorStoreProtocol` in `Shared/Protocols/VectorSearchProtocol.swift` are legacy — they backed the pre-CMS `HybridSearchManager`/llama.cpp design and are not used by the shipped CMS path above.

## Key Implementation Details

### 1. Query Parser

Support rich query syntax:
- `error message` - Basic keyword search
- `"exact phrase"` - Exact phrase matching
- `-excluded` - Exclude term
- `app:Chrome` - Filter by app
- `after:2024-01-01` - Date filters

```swift
struct QueryParser: QueryParserProtocol {
    func parse(rawQuery: String) throws -> ParsedQuery {
        var searchTerms: [String] = []
        var phrases: [String] = []
        var excludedTerms: [String] = []
        var appFilter: String? = nil
        var startDate: Date? = nil
        var endDate: Date? = nil

        // Tokenize preserving quotes
        let tokens = tokenize(rawQuery)

        for token in tokens {
            if token.hasPrefix("\"") && token.hasSuffix("\"") {
                // Exact phrase
                let phrase = String(token.dropFirst().dropLast())
                phrases.append(phrase)
            } else if token.hasPrefix("-") {
                // Excluded term
                excludedTerms.append(String(token.dropFirst()))
            } else if token.lowercased().hasPrefix("app:") {
                // App filter
                appFilter = String(token.dropFirst(4))
            } else if token.lowercased().hasPrefix("after:") {
                // Start date
                let dateStr = String(token.dropFirst(6))
                startDate = parseDate(dateStr)
            } else if token.lowercased().hasPrefix("before:") {
                // End date
                let dateStr = String(token.dropFirst(7))
                endDate = parseDate(dateStr)
            } else {
                // Regular search term
                searchTerms.append(token)
            }
        }

        return ParsedQuery(
            searchTerms: searchTerms,
            phrases: phrases,
            excludedTerms: excludedTerms,
            appFilter: appFilter,
            dateRange: (startDate, endDate)
        )
    }

    private func tokenize(_ query: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false

        for char in query {
            if char == "\"" {
                inQuotes.toggle()
                current.append(char)
            } else if char == " " && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(char)
            }
        }

        if !current.isEmpty {
            tokens.append(current)
        }

        return tokens
    }

    private func parseDate(_ str: String) -> Date? {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: str)
    }
}
```

### 2. FTS Query Builder

Convert parsed query to SQLite FTS5 syntax:

```swift
extension ParsedQuery {
    func toFTSQuery() -> String {
        var parts: [String] = []

        // Regular terms (with prefix matching)
        for term in searchTerms {
            parts.append("\(term)*")  // Prefix match
        }

        // Exact phrases
        for phrase in phrases {
            parts.append("\"\(phrase)\"")
        }

        // Excluded terms
        for term in excludedTerms {
            parts.append("NOT \(term)")
        }

        return parts.joined(separator: " ")
    }
}
```

### 3. Search Manager

```swift
public actor SearchManager: SearchProtocol {
    private let database: any FTSProtocol
    private let embeddingManager: EmbeddingManager?
    private let vectorStore: VectorStore?
    private let queryParser: QueryParser
    private let resultRanker: ResultRanker
    private var config: SearchConfig

    public func search(query: SearchQuery) async throws -> SearchResults {
        let startTime = Date()

        // Parse query
        let parsed = try queryParser.parse(rawQuery: query.text)

        // Build FTS query
        let ftsQuery = parsed.toFTSQuery()

        // Build filters
        var filters = query.filters
        if let appFilter = parsed.appFilter {
            filters = SearchFilters(
                startDate: filters.startDate ?? parsed.dateRange.start,
                endDate: filters.endDate ?? parsed.dateRange.end,
                appBundleIDs: [appFilter],
                excludedAppBundleIDs: filters.excludedAppBundleIDs
            )
        }

        // Execute FTS search
        let ftsMatches = try await database.search(
            query: ftsQuery,
            filters: filters,
            limit: query.limit,
            offset: query.offset
        )

        // Get total count for pagination
        let totalCount = try await database.getMatchCount(query: ftsQuery, filters: filters)

        // Convert to SearchResults
        let results = ftsMatches.map { match in
            SearchResult(
                id: match.frameID,
                timestamp: match.timestamp,
                snippet: match.snippet,
                matchedText: extractMatchedText(from: match.snippet),
                relevanceScore: normalizeRank(match.rank),
                metadata: FrameMetadata(
                    appName: match.appName,
                    windowTitle: match.windowTitle
                ),
                segmentID: SegmentID(), // Would need to join with frames table
                frameIndex: 0
            )
        }

        // Rank results
        let rankedResults = resultRanker.rank(results, forQuery: query.text)

        let searchTimeMs = Int(Date().timeIntervalSince(startTime) * 1000)

        return SearchResults(
            query: query,
            results: rankedResults,
            totalCount: totalCount,
            searchTimeMs: searchTimeMs
        )
    }

    public func search(text: String, limit: Int) async throws -> SearchResults {
        return try await search(query: SearchQuery(text: text, limit: limit))
    }

    private func normalizeRank(_ bm25Rank: Double) -> Double {
        // BM25 returns negative values (more negative = better match)
        // Normalize to 0-1 range
        return 1.0 / (1.0 + abs(bm25Rank))
    }

    private func extractMatchedText(from snippet: String) -> String {
        // Extract text between <mark> tags
        let pattern = "<mark>(.*?)</mark>"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: snippet, range: NSRange(snippet.startIndex..., in: snippet)),
              let range = Range(match.range(at: 1), in: snippet) else {
            return snippet
        }
        return String(snippet[range])
    }
}
```

### 4. Result Ranker

Apply additional ranking on top of FTS:

```swift
struct ResultRanker {
    func rank(_ results: [SearchResult], forQuery query: String) -> [SearchResult] {
        let queryTerms = Set(query.lowercased().split(separator: " ").map(String.init))

        return results.sorted { a, b in
            let scoreA = computeScore(a, queryTerms: queryTerms)
            let scoreB = computeScore(b, queryTerms: queryTerms)
            return scoreA > scoreB
        }
    }

    private func computeScore(_ result: SearchResult, queryTerms: Set<String>) -> Double {
        var score = result.relevanceScore

        // Boost for recency
        let ageInDays = Date().timeIntervalSince(result.timestamp) / 86400
        let recencyBoost = max(0, 1.0 - (ageInDays / 30.0)) * 0.2
        score += recencyBoost

        // Boost if query appears in window title
        if let title = result.metadata.windowTitle?.lowercased() {
            let titleMatches = queryTerms.filter { title.contains($0) }.count
            score += Double(titleMatches) * 0.1
        }

        return score
    }
}
```

### 5. Autocomplete Suggestions

```swift
extension SearchManager {
    public func getSuggestions(prefix: String, limit: Int) async throws -> [String] {
        // Query FTS for terms starting with prefix
        let sql = """
            SELECT DISTINCT term FROM documents_fts_vocab
            WHERE term LIKE ? || '%'
            ORDER BY doc_count DESC
            LIMIT ?
        """
        // Note: This requires creating an FTS vocab table:
        // CREATE VIRTUAL TABLE documents_fts_vocab USING fts5vocab(documents_fts, instance);

        // Execute and return suggestions
        return []  // Implement with actual query
    }
}
```

### 6. Indexing Pipeline

`SearchManager.index(text:segmentId:frameId:)` skips empty text, writes the rest through `database.indexFrameText(...)` (`searchRanking` plus `doc_segment`) and returns the docid. `removeFromIndex(frameID:)` deletes that frame's FTS content. Dense vectors are handled separately by `Search/VectorSearch/AcceleratedVectorEngine.swift`.

## Error Handling

Use errors from `Shared/Models/Errors.swift`:
```swift
throw SearchError.invalidQuery(reason: "Empty query")
throw SearchError.indexNotReady
throw SearchError.modelLoadFailed(modelName: "MiniLM")
```

## Testing Strategy

1. Test query parsing with various syntax
2. Test FTS query generation
3. Test result ranking
4. Test autocomplete suggestions
5. Test semantic search (if implemented)
6. Test indexing and removal
7. Test edge cases (empty queries, special characters)

## Dependencies

- **Input from**: PROCESSING module (ExtractedText to index)
- **Output to**: UI (SearchResults)
- **Uses**: DATABASE module (FTSProtocol for queries)
- **Uses types**: `SearchQuery`, `SearchResults`, `SearchResult`, `ExtractedText`, `ParsedQuery`

## DO NOT

- Modify any files outside `Search/`
- Import from other module directories (only `Shared/`)
- Implement database operations (use DATABASE's FTSProtocol)
- Handle OCR or text extraction (that's PROCESSING's job)

## Performance Targets

- Search: <100ms for typical queries
- Autocomplete: <50ms
- Indexing: <10ms per document
- Semantic search: <500ms (acceptable since it's optional)

---

## Known Issues

### Cloud frame descriptions fail: NVIDIA free endpoint outage (since 2026-12-18)

- **Symptom**: every request to the default indexing model, `nvidia/nemotron-3-nano-omni-30b-a3b-reasoning:free`, fails with 503 or times out after 90 s. The last successful request was on 2026-12-17.
- **Cause**: external. When routed through `openrouter/free`, NVIDIA's reply was `content safety screening is temporarily unavailable`. `nvidia/nemotron-3.5-super-vl:free` also returned 503. It is not a rate limit, and OpenRouter's status data still showed the endpoints as up.
- **Impact**: new frames get no cloud description and stay queued. Capture, OCR, text search and on-device indexing are not affected.
- **What to do**: nothing in code. The indexer retries at least every 20 minutes and resumes by itself. To avoid waiting, set another vision model in Settings; the free Gemma models returned 429 on every request on 2026-12-24, and `openrouter/auto` is billed.
- **Check**: `SELECT id, status, httpStatus, errorMessage FROM semantic_index_requests ORDER BY id DESC LIMIT 5;`. Remove this entry once requests succeed again.
