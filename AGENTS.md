# Retrace - Agent Guide

> **Standard**: This file follows the [AGENTS.md](https://agents.md) specification - a vendor-agnostic standard for AI agent guidance. For human-readable project information, see [README.md](README.md).

Retrace is a local-first screen recording and search application for macOS, inspired by Rewind AI. It captures screens, extracts text via OCR, and makes everything searchable—all locally on-device.

**Status**: Core screen capture (CGWindowListCapture), OCR (Vision), full-text search (FTS5), dense vector/semantic search and the Cognitive Memory System (`Search/VectorSearch/`, `Search/EntityMesh/`, `Search/Episodic/`, `Search/Reasoning/`), HEVC encoding, and Rewind import are working. Audio transcription is planned for a future release.

---

## Quick Reference

- **Module-Specific Instructions**: Each module has its own `AGENTS.md` file in its directory
- **Human Documentation**: [README.md](README.md), [CONTRIBUTING.md](CONTRIBUTING.md), and [AI_ISSUE_TEMPLATE.md](AI_ISSUE_TEMPLATE.md)
- **Issue Reporting**: Use `AI_ISSUE_TEMPLATE.md` and `gh issue create --body-file ...` for AI-authored GitHub issues
- **Bug Fixes by Non-Owners**: If the user is fixing a bug/crash and does not appear to be the repo owner, encourage them to create or link a GitHub issue before making code changes
- **Technical Audit Docs**: `local/docs/` (includes deep-dive implementation and performance audit notes)

---

## Project Commands

### Build & Test

```bash
# Build all targets
swift build

# Run all tests
swift test

# Run specific module tests
swift test --filter DatabaseTests

# Run specific test
swift test --filter testSpecificMethod

# Clean build artifacts
rm -rf .build/
```

### Building & Running the App (Signed, Permissions-Stable)

Raw `swift build` / `.build/debug/Retrace` is fine for compiling, but running
the app that way (or via an ad-hoc-signed `.app`) makes macOS re-prompt for
Screen Recording/Accessibility on every rebuild. Use these instead, which
sign with a stable local identity so permission grants persist:

```bash
# One-time per machine: create + trust the stable dev signing identity
./scripts/setup_dev_signing_identity.sh

# Debug build, runs in place (hot-reload friendly)
./dev.sh

# Release build, packages a .app, installs to /Applications
./build_and_sign.sh
```

> **The installed app is stale until you rebuild it.** The Retrace in
> `/Applications` is whatever `./build_and_sign.sh` last installed. `swift build`
> and `swift test` do **not** update it. Before any live testing of your changes
> in the real app (computer-use, manual smoke checks, screenshots of the running
> app), run `./build_and_sign.sh` first. See
> [Critical Rule 9](#9-rebuild-the-installed-app-before-live-testing).

Why this exists, full setup/renewal/troubleshooting steps, and the rule for
future changes to the signing logic: see
[Code Signing for Local Development](#code-signing-for-local-development)
below.

---

## Code Signing for Local Development

This section exists so the fix for a real recurring pain point — macOS
re-asking for Screen Recording/Accessibility permission after every single
dev rebuild — doesn't get silently undone by a future change. Read this
before touching signing logic in `build_and_sign.sh`, `dev.sh`, or
`scripts/setup_dev_signing_identity.sh`.

**The problem.** macOS ties Screen Recording/Accessibility grants (TCC) to a
build's code identity, not its bundle ID or path. `codesign --sign -`
(ad-hoc signing) derives that identity from the binary's own content hash,
so it's different on every build. Every rebuild therefore looks like a brand
new app to TCC, and macOS makes you re-grant both permissions again.

**The fix.** Sign dev builds with a *stable* identity instead: a self-signed
code-signing certificate named `Retrace Dev Local` that doesn't change from
build to build even though the binary's hash does. macOS then recognizes
each rebuild as "still the same app" and the grant survives. This is purely
a local dev concern — actual releases (`scripts/create-release.sh`) already
sign with a real `Developer ID Application` identity via Xcode, which is
stable for the same reason; nothing here touches that path.

**One-time setup (per machine):**

```bash
./scripts/setup_dev_signing_identity.sh
```

Creates a self-signed, 10-year, code-signing-only certificate named
`Retrace Dev Local` and trusts it for the Code Signing policy, scoped to the
login keychain only (no sudo). It self-verifies with a real test sign before
declaring success, and is idempotent — re-running it when the identity
already exists is a safe no-op. macOS may show a one-time "codesign wants to
use your confidential information in Retrace Dev Local" keychain prompt
during this — click **Always Allow** so future builds never ask again. (If
the very next codesign attempt then fails with `errSecInternalComponent`,
that's a known transient macOS quirk right after granting that prompt — the
script retries once automatically.)

After setup, the *next* `./build_and_sign.sh` or `./dev.sh` build prompts
for Screen Recording/Accessibility **one more time** (new identity = new app
to TCC). Grant it once — every rebuild after that keeps the identity and the
grant persists indefinitely. `dev.sh` signs with a distinct bundle
identifier (`io.retrace.app.dev`) from the installed release build
(`io.retrace.app`), so the two variants carry independent, equally stable
grants rather than fighting over one.

**What the build scripts do.** Both scripts look for a trusted
`Retrace Dev Local` identity and sign with it if found. If it's missing (or
present but untrusted/expired), **they fail the build** with a pointer to
`./scripts/setup_dev_signing_identity.sh`, rather than silently falling back
to ad-hoc signing. That's deliberate: a silent ad-hoc fallback is exactly
how this problem reappears — the build keeps "working," just with the
permission churn this setup exists to eliminate, and nobody notices until
permissions start resetting again. Set `RETRACE_ALLOW_ADHOC_SIGN=1` to
explicitly opt into ad-hoc signing anyway (fresh clone, CI, a one-off build
you won't iterate on).

**Renewing/replacing the identity.** The cert is generated with a 10-year
validity specifically so expiry isn't a near-term problem. If you ever hand
create one via Keychain Access → Certificate Assistant instead, note its
*default* validity is 1 year, and an expired cert quietly drops out of
`security find-identity -p codesigning`'s output — both scripts then hit
their "no identity found" failure a year later for no reason anyone
immediately remembers. Always let the setup script generate the cert. To
replace an existing identity (expired, untrusted, or just want a fresh one):

```bash
./scripts/setup_dev_signing_identity.sh --replace
```

This deletes the existing `Retrace Dev Local` certificate(s) and generates a
new one — expect one more permission re-grant afterward, inherent to
changing the identity.

**Troubleshooting:**

- *"No trusted identity found" but you set one up*: check
  `security find-identity -v -p codesigning | grep "Retrace Dev Local"` — a
  `CSSMERR_TP_NOT_TRUSTED` annotation means it exists but isn't trusted; fix
  with `--replace`.
- *Check expiry*:
  `security find-certificate -c "Retrace Dev Local" -p | openssl x509 -noout -dates`
- *"ambiguous identity" from codesign*: two certs share the name (e.g. one
  hand-created, one from the script). List with
  `security find-certificate -a -c "Retrace Dev Local" -Z ~/Library/Keychains/login.keychain-db`,
  delete both by SHA-1 hash with
  `security delete-certificate -Z <hash> ~/Library/Keychains/login.keychain-db`,
  then re-run the setup script.
- *Permissions still not persisting*: confirm the installed app is actually
  using the identity —
  `codesign -dvvv /Applications/Retrace.app 2>&1 | grep -E "Authority|CDHash"`
  should show `Authority=Retrace Dev Local` staying constant across rebuilds
  while `CDHash` changes each time. If `Authority=` shows `-`, the build
  fell back to ad-hoc — check `RETRACE_ALLOW_ADHOC_SIGN` isn't set and the
  identity is trusted.
- *A stale grant tied to an old/deleted identity is stuck*: remove it once
  via System Settings → Privacy & Security → Screen Recording and
  Accessibility (renamed on newer macOS to "Screen & System Audio Recording"
  and "Device Control and Data Access") → select Retrace → `−` → relaunch
  and re-grant.

**Rule for future changes: never make `build_and_sign.sh` or `dev.sh` fall
back to `--sign -` (ad-hoc) silently.** If signing fails, the fix is running
`./scripts/setup_dev_signing_identity.sh` (or `--replace`), not changing the
script to tolerate ad-hoc signing by default.

---

## Project Structure

```
retrace/
├── AGENTS.md                    # This file - main agent coordination
├── .env.example                 # Template for local release credentials (copy to .env)
├── .github/                     # GitHub configuration
│   ├── CODEOWNERS
│   ├── FUNDING.yml
│   └── ISSUE_TEMPLATE/
│       └── bug_report.yml       # GitHub bug report form aligned with AI issue template
├── AI_ISSUE_TEMPLATE.md         # Canonical markdown template for AI-authored bug reports
├── README.md                    # Human-readable project overview
├── CONTRIBUTING.md              # Contribution guidelines
├── Package.swift                # Swift Package Manager configuration
├── scripts/                     # Build/release/validation scripts
│   ├── create-release.sh        # Release build + packaging helper
│   ├── summarize_launch_traces.py # Summarize launch trace JSON (slowest phases, stalls, post-boot machine state)
│   ├── check_no_nanoseconds_sleep.sh # Guardrail for Task.sleep(nanoseconds:)
│   ├── analyze_ui_trace.py      # Summarises ~/Library/Logs/Retrace/ui-trace.jsonl (hitches, hot frames, storms, MARKs)
│   ├── validate_sleep_wake_stability.sh # Sleep/wake soak validation workflow
│   └── validate_darkwake_watchdog.sh # Automated darkwake watchdog regression validation
│
├── Sources/                     # Standalone executables
│   ├── RetraceCLI/              # retrace-cli: AI search/indexing harness (search, ask-plan, ask-local, memory, ai-context, bench, index-bench, rebuild-vectors, vector-status, ask) + export (privacy-filtered input events + frames) and frame-image; snapshot-DB only, except shared-copy (read-only source, writes a copy the official app can also open)
│   ├── ArchiveSpikeRunner/      # Runs the archive spike against a scratch DB copy (refuses the live store)
│   ├── QueryRewindApps/
│   └── TestMostRecentFrame/
│
├── Shared/                      # CRITICAL: Shared types and protocols
│   ├── Logging.swift            # Central log utility (Log.debug/info/warning/error)
│   ├── AppPaths.swift           # Application path configuration
│   ├── BGRAImageUtilities.swift # Shared BGRA conversion + patch extraction helpers
│   ├── MasterKeyManager.swift   # Keychain-backed master key creation + recovery phrase export
│   ├── OpenRouterCredentialsManager.swift # Keychain-backed OpenRouter API key management
│   ├── LaunchTrace.swift        # Launch-phase timeline, boot context, machine snapshots, launch stall monitor -> ~/Library/Logs/Retrace/launch/*.json
│   ├── ResourcePressureMonitor.swift # Reactive system memory, thermal, and footprint resource guard
│   ├── ReversibleOCRScrambler.swift # Deterministic reversible OCR patch scrambling + text protection
│   ├── Models/                  # Data types used across modules
│   │   ├── Frame.swift          # FrameID, CapturedFrame, VideoSegment
│   │   ├── Text.swift           # ExtractedText, OCRTextRegion
│   │   ├── TextRegion.swift     # OCR text region types
│   │   ├── Search.swift         # SearchQuery, SearchResult
│   │   ├── Segment.swift        # Segment data model
│   │   ├── Config.swift         # Configuration types
│   │   ├── Errors.swift         # Error types
│   │   ├── Audio.swift          # Audio model types (Release 2)
│   │   ├── FilterCriteria.swift # Timeline/search filter criteria
│   │   ├── Source.swift         # Data source enum (native, rewind, etc.)
│   │   ├── Tag.swift            # Tag model types
│   │   ├── InputEvent.swift     # Input event logging models (InputEvent, InputEventKind, InputAXTarget, InputDisplayGeometry, link summary)
│   │   └── Comment.swift        # Segment comment and attachment models
│   └── Protocols/               # Module interfaces
│       ├── DatabaseProtocol.swift
│       ├── StorageProtocol.swift
│       ├── CaptureProtocol.swift
│       ├── AudioCaptureProtocol.swift
│       ├── ProcessingProtocol.swift
│       ├── SearchProtocol.swift
│       ├── VectorSearchProtocol.swift # Legacy EmbeddingProtocol/VectorStoreProtocol (pre-CMS, unused)
│       ├── CognitiveMemoryProtocols.swift # CMS: entity mesh, episodic sessionizer, vector engine, reasoner
│       ├── TranscriptionProtocol.swift
│       └── MigrationProtocol.swift
│
├── Database/                    # SQLite + FTS5 storage
│   ├── AGENTS.md                # Module-specific agent instructions
│   ├── DatabaseManager.swift    # Main database coordinator
│   ├── DatabaseConnection.swift # SQLite connection management
│   ├── DatabaseConfig.swift     # Database configuration
│   ├── FTSManager.swift         # Full-text search management
│   ├── IDMappingService.swift   # ID mapping between sources
│   ├── Schema.swift             # Current schema definition
│   ├── Migrations/              # Schema migration scripts (incl. V21_CognitiveMemorySystem.swift)
│   ├── Queries/                 # Query implementations (incl. CognitiveMemoryQueries.swift, InputEventQueries.swift)
│   └── Tests/
│
├── Storage/                     # File I/O, HEVC encoding (no file-level encryption; segments live at chunks/YYYYMM/DD/<id>)
│   ├── AGENTS.md
│   ├── StorageManager.swift
│   ├── ImageExtractor.swift     # Extract frames from video files
│   ├── FrameImageEncoder.swift  # Max-side downscale + JPEG/PNG encode of a decoded frame (CoreGraphics/ImageIO, off-main safe)
│   ├── ImageExtractor.swift.bak # Stray tracked backup file (remove)
│   ├── IncrementalSegmentWriter.swift # Production segment writer (WAL + HEVC encoder)
│   ├── SegmentWriterImpl.swift  # Simpler writer; currently unreferenced
│   ├── GeneratorCachePolicy.swift # Idle/LRU eviction for AVAssetImageGenerator caches
│   ├── StorageModuleError.swift # Storage-local error cases
│   ├── Audio/                   # AudioSegmentWriter (dormant, audio not wired in)
│   ├── FileManager/             # DirectoryManager (chunks layout), StorageHealthMonitor, TemporaryVideoLink (scoped .mp4 reader links)
│   ├── VideoEncoder/            # HEVC video encoding
│   ├── WAL/                     # Write-Ahead Log (WALManager, RecoveryManager)
│   └── Tests/
│
├── Capture/                     # CGWindowList one-shot capture + priority scheduler (no ScreenCaptureKit stream)
│   ├── AGENTS.md
│   ├── CaptureManager.swift     # Priority scheduler (interval p1 / window change p2 / click p3), dedup pipeline
│   ├── ScreenCapture/           # CGWindowListCapture, Display/DisplaySwitch/MouseClick/Permission/ScreenLock monitors, PrivateWindowDetector, ExclusionPatternMatcher, ExcludedWindowMasker (drops the frame if masking fails), WindowServerAccess
│   ├── Input/                   # Input event logging: aggregator, listen-only tap monitor, AX/display context provider, fail-closed privacy policy (off by default)
│   ├── Audio/                   # Audio capture (dormant: built but not wired into ServiceContainer)
│   ├── Deduplication/           # Sampled-pixel FrameDeduplicator (PerceptualHash.swift dHash is unreferenced)
│   ├── Metadata/                # AppInfoProvider, BrowserURLExtractor
│   ├── AppleScriptHelper/       # Bundled non-interactive helper executable for AppleScript-based browser URL extraction
│   └── Tests/
│
├── Processing/                  # OCR and text extraction
│   ├── AGENTS.md
│   ├── ProcessingManager.swift
│   ├── FrameProcessingQueue.swift # Async frame processing queue
│   ├── URLExtractor.swift       # URL extraction from OCR text
│   ├── SemanticIndexer.swift    # OpenRouter-backed CMS semantic indexing actor
│   ├── SemanticBatchController.swift # Pure batch-size controller (5→8→12, permanent N=5 control arm, size-signal hard stops, yield stop-loss) + SemanticOutcomePolicy + SemanticQuotaTime
│   ├── SemanticFrameGrouper.swift # Pure near-duplicate grouping (one representative per unchanged screen; description is copied to its run) + SemanticFailureBackoff (spaces retries during provider outages)
│   ├── OCR/                     # Vision framework OCR
│   ├── Accessibility/           # Accessibility API integration
│   ├── TextMerger/              # Text merging utilities
│   └── Tests/
│
├── Search/                      # Full-text search + Cognitive Memory System (CMS)
│   ├── AGENTS.md
│   ├── SearchManager.swift
│   ├── IngestionManager.swift   # Search index ingestion
│   ├── QueryParser/             # Query parsing (app:, date:, -exclude)
│   ├── Ranking/                 # Result ranking implementation
│   ├── VectorSearch/            # AcceleratedVectorEngine: Accelerate BLAS + NaturalLanguage embeddings
│   ├── EntityMesh/              # EntityMeshManager: knowledge graph over extracted entities
│   ├── Episodic/                # CognitiveSessionizer: episodic clustering of frames
│   ├── Reasoning/               # CognitiveReasoner: multi-hop reasoning over mesh + episodes
│   ├── AIQuery/                 # Ask AI engine: AIScreenAgent + AIAgentTools (tool-use: isolate app → search words; preferred cloud path) with fallback AIQueryPlanner → AIEvidenceRetriever (+AISearchMemory learned hints, AIQueryRefiner model-assisted refinement) → passage-level evidence
│   ├── OnDevice/                # OnDeviceLanguageModel: Apple FoundationModels provider for Ask AI answers + query refinement (fallback when the cloud model is unavailable)
│   ├── OpenRouter/              # OpenRouter-backed semantic indexing pipeline (OpenRouterClient, DescriptionSalvageParser: tolerant per-entry parser for truncated/odd vision replies)
│   └── Tests/
│
├── Archive/                     # Spike, off by default (`archiveEnabled`): compresses old frames into iCloud Drive buckets + on-device recall. Never deletes local data on its own
│   ├── ArchiveManager.swift     # Select → compress → upload → index loop; gated reclaimLocalStorage (no callers)
│   ├── ArchiveCompressor.swift  # Bucket manifest + thumbnails, gzip
│   ├── ArchiveCloudStore.swift  # Plain-file bucket storage under iCloud Drive
│   ├── ArchiveRecall.swift      # Search over bucket embeddings
│   ├── ArchiveTypes.swift       # Config and manifest types
│   ├── SemanticIndex/           # EmbeddingService, BucketSummarizer
│   └── Tests/
│
├── Export/                      # Privacy-filtered input-event + frame export (used by retrace-cli only)
│   ├── AGENTS.md
│   ├── ExportDenyList.swift     # retrace_mcp.toml [privacy] parser + matching
│   ├── InputEventExporter.swift # Gates, decodes/downscales frames, writes events.jsonl/frames/manifest.json
│   └── Tests/
│
├── Migration/                   # Import from other apps
│   ├── AGENTS.md
│   ├── MigrationManager.swift
│   └── Importers/               # Source-specific importers (Rewind)
│
├── App/                         # Main application coordinator
│   ├── AppCoordinator.swift     # Central coordinator (orchestrates all modules)
│   ├── DataAdapter.swift        # Data layer adapter (DB queries, transformations)
│   ├── FeedbackRecentMetricSupport.swift # Shared feedback-export metric models and sanitization helpers
│   ├── InputEventWriter.swift   # Buffers/batch-inserts input events, correlates the forced mouse-down frame, runs the lazy frame-link resolver, aggregated metrics
│   ├── ServiceContainer.swift   # Dependency injection container
│   ├── AppLifecycle.swift       # App lifecycle management
│   ├── ModelManager.swift       # Model management
│   ├── OnboardingManager.swift  # First-run onboarding flow
│   ├── RetentionManager.swift   # Data retention policies
│   └── Tests/
│       ├── FeedbackRecentMetricSupportTests.swift # Feedback-export metric sanitization coverage
│       ├── InputEventWriterTests.swift # Writer against a real in-memory DB: linking, forced-frame report races, retry, metrics
│       ├── InPageURLCaptureRoutingTests.swift
│       ├── LogFileTests.swift       # Log file: ordering, tail reads, rotation, non-blocking appends
│       ├── LoggingSystemTests.swift # Structured error context, error frequency, and crash logging coverage
│       ├── MasterKeyManagerTests.swift
│       ├── ServiceContainerRewindCutoffTests.swift # Rewind cutoff defaults and latest-frame probe coverage
│       ├── TestLogger.swift
│       ├── RecordingRecoveryTests.swift # Real pipeline, storage and DB: failed inserts, storage outages, bad frames, stop/timeline during an outage
│       ├── TimelineStillDiskWriterTests.swift
│       └── UnexpectedRecordingStopHeuristicTests.swift # Unexpected-stop watchdog heuristic coverage
│
└── UI/                          # SwiftUI interface
    ├── AGENTS.md
    ├── RetraceApp.swift         # App entry point
    ├── ContentView.swift        # Root content view
    ├── Fonts/                   # Bundled OFL fonts (Source Serif 4, IBM Plex Mono); Package.swift `.copy("Fonts")`, build_and_sign.sh copies to Resources/Fonts
    ├── CrashRecoveryHelper/     # Bundled crash-recovery XPC helper executable
    ├── CrashRecoverySupport/    # Shared crash-recovery support code for app + helper targets
    ├── LaunchAgents/            # Embedded SMAppService launch-agent plists
    ├── Diagnostics/             # Opt-in deep UI trace: run-loop hitch monitor + main-thread stack sampler, breadcrumbs, 1s ticks (see UI/AGENTS.md)
    ├── Components/              # Reusable UI components (MenuBarManager, HotkeyManager, etc.)
    │   ├── AppTheme.swift       # Linen/Dusk tokens (adaptive colors), type scale, spacing/radius, elevation, button + card styles
    │   ├── AIAskResultExport.swift # Exports retrace://ask run state/result to ai_ask_last.json (opt-in deeplink, used by retracectl)
    │   ├── RetraceIcon.swift    # Code-drawn icon set, SF Symbol → Retrace icon table, RetraceSymbol, mark/wordmark, NSImage helpers
    │   ├── RetraceComponents.swift # Badge, Meter, Switch, Field, Tile, SectionHeader
    │   ├── RetraceFontRegistry.swift # One-time registration of bundled fonts
    │   ├── MasterKeyRedactionFlowCoordinator.swift # Shared missing-master-key prompt/recovery coordinator
    │   ├── CapturedURLPolicy.swift # HTTP(S)-only check before opening links found in recordings
    │   ├── HoverLatchedScrollMonitor.swift # Shared nested-scroll latch helper for hover-routed inner scroll regions
    │   └── ProcessMonitorModels.swift # System Monitor snapshot/models + ranking helpers
    ├── ViewModels/              # View models (Dashboard, Search, Timeline, Feedback, Settings)
    │   └── Settings/            # Settings-specific view models and extracted helper logic
    ├── Views/
    │   ├── Dashboard/           # App usage analytics views
    │   ├── FullscreenTimeline/  # Timeline scrubbing & playback (10 views)
    │   ├── Settings/            # Settings shell, support components, and extracted section/action files
    │   │   └── Sections/        # Concern-split settings sections, verification flows, and shared actions
    │   ├── Onboarding/          # Onboarding flow
    │   └── Feedback/            # Feedback form, diagnostics presentation, and submission/export helpers
    └── Tests/
        ├── Dashboard/           # Dashboard-specific XCTestCase files
        ├── MenuBar/             # Menu bar XCTestCase files
        ├── Search/              # Search/deeplink XCTestCase files
        ├── Settings/            # Settings XCTestCase files
        ├── Support/             # Shared XCTest helpers and support-only tests (incl. RetraceIconTests: icon table/geometry + font registration)
        ├── SystemMonitor/       # System monitor XCTestCase files
        └── Timeline/            # Timeline XCTestCase files
```

---

## Module Ownership & Responsibilities

| Module         | Directory     | Agent File             | Responsibility                                                     |
| -------------- | ------------- | ---------------------- | ------------------------------------------------------------------ |
| **DATABASE**   | `Database/`   | `Database/AGENTS.md`   | SQLite schema, FTS5, CRUD operations, migrations                   |
| **STORAGE**    | `Storage/`    | `Storage/AGENTS.md`    | File I/O, HEVC video encoding (working, not optimized), WAL; no file-level encryption |
| **CAPTURE**    | `Capture/`    | `Capture/AGENTS.md`    | CGWindowList capture + scheduler, redaction, deduplication, metadata |
| **PROCESSING** | `Processing/` | `Processing/AGENTS.md` | Vision OCR, Accessibility API (no audio transcription yet)         |
| **SEARCH**     | `Search/`     | `Search/AGENTS.md`     | Query parsing, FTS5 queries, result ranking, Cognitive Memory System (dense vector search, entity mesh, episodic clustering, multi-hop reasoning) |
| **EXPORT**     | `Export/`     | `Export/AGENTS.md`     | Privacy-filtered input-event + frame export for `retrace-cli export` |
| **ARCHIVE**    | `Archive/`    | —                      | iCloud archive tier spike, off by default                          |
| **MIGRATION**  | `Migration/`  | `Migration/AGENTS.md`  | Import from Rewind AI (Rewind only, others planned)                |
| **APP**        | `App/`        | —                      | Coordinator, DI container, data adapter, lifecycle management      |
| **UI**         | `UI/`         | `UI/AGENTS.md`         | SwiftUI interface (timeline, dashboard, settings, search)          |

**Rule**: Each agent should **ONLY** modify files in their assigned module directory. Cross-module changes require explicit coordination.

---

## Coding Conventions

### Language & Style

- **Language**: Swift 5.9+
- **Async/Await**: Required for all I/O operations
- **Actors**: Use for stateful classes needing synchronization
- **Sendable**: All public APIs must be `Sendable`
- **Value Types**: Prefer structs/enums over classes

### Module Boundaries

1. **Depend only on protocols** - Import from `Shared/Protocols/` only
2. **Use shared types** - All cross-module data uses `Shared/Models/`
3. **No direct imports** - Never import from another module's directory
4. **Protocol conformance** - Each module implements its protocol from `Shared/`

### Error Handling

- Use error types from `Shared/Models/Errors.swift`
- Throw specific errors, not generic ones
- Add new error cases to your module's directory only

### Testing

- **Write tests first when behavior changes in a meaningful, testable way** - Follow TDD: RED -> GREEN -> REFACTOR when a reliable behavioral test exists
- **Test locations**: `{Module}/Tests/`
- **Test against protocols** - Not implementations
- **Mock dependencies** - Using protocol conformance
- **Do not widen tiny fixes into test work by default** - Single-line fixes, constant/default/threshold changes, disabling a debug guardrail, log-only changes, copy edits, formatting, and straightforward wiring corrections usually should not get new tests unless they add new branching logic or there is a clear regression case worth locking down
- **Do not add contrived tests for insignificant or non-behavioral edits** - Skip tests for copy tweaks, comments, formatting, tiny visual polish, mechanical renames, or other changes where no meaningful behavioral assertion exists
- **Prefer existing verification for narrow fixes** - For small changes, run the closest existing targeted tests or build checks first; add a new test only when it materially reduces recurrence risk
- **If tests are skipped, say why briefly** - Note that the change is insignificant or not behaviorally testable

### ⚠️ CRITICAL: Test with REAL Input Data, Not Fake Structures

Many tests "play cop and thief" - creating fake data structures and validating the fake data they created. This provides **zero confidence** about real system behavior.

**USELESS** — tests that Swift can assign struct fields:

```swift
let appInfo = AppInfo(bundleID: "com.apple.Safari", ...)
let result = AccessibilityResult(appInfo: appInfo, ...)
XCTAssertEqual(result.appInfo.bundleID, "com.apple.Safari")  // circular
```

**USEFUL** — tests that exercise real system APIs:

```swift
let tables = try await database.getTables()
XCTAssertTrue(tables.contains("segment"))  // validates real SQLite schema
```

**What makes a test useful:**

- ✅ Tests real system APIs (SQLite, FileManager, Vision OCR)
- ✅ Uses real production input (real screenshots, real OCR output)
- ✅ Validates end-to-end workflows (screenshot → OCR → database → search)
- ❌ NOT testing struct field assignment or string concatenation
- ❌ NOT adding low-signal tests just to satisfy policy for insignificant or non-behavioral edits

---

## Architecture & Data Flow

### Data Flow by Module

```
CAPTURE Module:
  Input:  CGWindowList one-shot capture, scheduled by interval (default 2 s) / window-change / optional click triggers
  Output: BGRA CapturedFrame + app/window/URL metadata (excluded windows redacted) → sampled-pixel deduplication

STORAGE Module (Video Path):
  Input:  CGImage stream
  Output: .mp4 file (HEVC encoded) → {AppPaths.storageRoot}/chunks/YYYYMM/DD/<id> (no extension)

PROCESSING Module (OCR Path):
  Input:  CGImage
  Output: ExtractedText with OCRRegion[] (bounds + text)

DATABASE Module:
  Input:  AppInfo + ExtractedText + Video metadata
  Output: Core tables:
    • segment (app/window context)
    • frame (screenshot metadata)
    • node (OCR bounding boxes)
    • searchRanking (FTS5 full-text index)
    • doc_segment (linking table)
    • video (file metadata)

SEARCH Module:
  Input:  Query string (with filters: app:, date:, -exclude)
  Output: SearchResult[] with frameId + snippet + highlighting
```

### Database Relationships

```sql
segment (1) ──< (N) frame (N) >── (1) video
                    │
                    └──< (N) node

frame (1) ──< (1) doc_segment >── (1) searchRanking_content
```

### Architecture Diagram

```
                +---------------------------+
                |        App Layer          |
                |  (Integration + UI)       |
                +------------+--------------+
                             |
     +-----------------------+-----------------------+
     |                       |                       |
     v                       v                       v
+----------------+     +------------------+     +----------------+
|    Capture     |     |   Processing     |     |     Search     |
|    Module      |     |     Module       |     |     Module     |
+-------+--------+     +--------+---------+     +-------+--------+
        |                       |                       |
        v                       v                       v
+----------------+     +------------------+     +----------------+
|    Storage     |     |    Database      |     |    Database    |
|    Module      |     |     (FTS)        |     |   (Vectors)    |
+----------------+     +------------------+     +----------------+
```

---

## Tech Stack

| Component           | Technology              | Notes                                  |
| ------------------- | ----------------------- | -------------------------------------- |
| Language            | Swift 5.9+              | Actors, async/await, Sendable required |
| UI Framework        | SwiftUI                 | Fully implemented                      |
| Screen Capture      | CGWindowListCapture     | Legacy API, no privacy indicator       |
| Video Encoding      | AVAssetWriter / VideoToolbox (HEVC) | Hardware encoding on Apple Silicon |
| OCR                 | Vision framework        | macOS native OCR                       |
| Database            | SQLite + FTS5           | Full-text search built-in              |
| Encryption          | SQLCipher (DB, opt-in) + CryptoKit | Keychain master key (`Shared/MasterKeyManager`), AES-GCM text protection; video files are not encrypted |
| Audio Transcription | whisper.cpp             | Planned (bundled but disabled)         |
| Vector Search       | Accelerate (BLAS) + NaturalLanguage | Implemented — `AcceleratedVectorEngine` (Cognitive Memory System) |

---

## System Requirements

- **macOS**: 13.0+ (Ventura or later)
- **Hardware**: **Apple Silicon required** (M1/M2/M3) - Intel not supported
- **Permissions**:
  - Screen Recording permission (required)
  - Accessibility permission (required for app context extraction)

---

## Performance Targets

- **CPU**: <20% of single core during capture
- **Memory**: <1GB total app usage
- **Storage**: ~15-20GB per month of continuous use
- **Search**: <100ms for keyword search
- **OCR**: <500ms per frame on Apple Silicon

---

## Debug Logging

Use `Shared/Logging.swift` (`Log.debug`, `Log.info`, `Log.warning`, `Log.error`) with the correct category.

### Writing Debug Logs

```swift
Log.debug("[TIMELINE] Play button tapped", category: .ui)
Log.info("[TIMELINE] Playback started at \(position)", category: .ui)
```

### Best Practice: Scope Logs to User Actions

Prefer event-scoped logging over high-frequency frame-by-frame logging during normal debugging.

### Debugging Philosophy: Trace Execution First

**When debugging, add logging to trace the actual execution path BEFORE making assumptions.**

Don't assume you know which code is running. Add logs at each layer to verify:

```swift
Log.debug("[VM] Calling coordinator", category: .ui)
Log.debug("[COORDINATOR] Calling adapter", category: .app)
Log.debug("[ADAPTER] Taking FILTERED path", category: .database)  // Reveals which path
```

Then check which path actually executes and fix the right code.

---

## Critical Rules for All Agents

### 0. Issue-First Guidance for External Contributors

- If the user is fixing a **bug or crash** and does **not** appear to be the repo owner/maintainer, encourage them to create or link a GitHub issue before making code changes
- If an issue does not exist yet, point them to [AI_ISSUE_TEMPLATE.md](AI_ISSUE_TEMPLATE.md) and suggest `gh issue create --title ... --body-file ...` if they want to post it directly
- If ownership is unclear, make the recommendation as a lightweight prompt rather than a blocker

### 1. Stay In Your Lane

- **ONLY** modify files in your assigned directory
- **NEVER** modify files in `Shared/` without explicit coordination
- **NEVER** modify another agent's directory

### 2. Depend Only on Protocols

- Import from `Shared/` only
- Never import from another module's directory
- Your implementation must conform to protocols in `Shared/Protocols/`

### 3. Use Shared Types

- All data passed between modules uses types from `Shared/Models/`
- Don't create duplicate types - use what exists
- If you need a new shared type, document the need (don't create it)

### 4. Testing is Required for Meaningful Behavior Changes

- Write tests BEFORE implementation when the change has meaningful, behaviorally testable impact
- Test against protocols, not implementations
- Cover edge cases thoroughly when behavior changes
- Do not treat every behavior-affecting tweak as a new-test trigger; one-line fixes and config/default/threshold flips should usually rely on existing coverage unless the bug has a stable reproducer or the new test is obviously high-value
- Do not add contrived tests for insignificant or non-behavioral edits
- All relevant tests must pass before submitting changes

### 5. Keep AGENTS.md Up-to-Date

- **Whenever you add, rename, move, or delete files/directories**, update the relevant `AGENTS.md` (root or module-level) in the **same commit**
- This includes: new Swift files, new subdirectories, new model/protocol types in `Shared/`, and changes to module structure
- If you notice AGENTS.md is out of date while working, fix it immediately — don't leave it for later
- The project structure tree, module ownership table, and shared type listings must always reflect reality

### 6. Main Thread & Hang Prevention (Mandatory)

- Treat the main thread as **UI-only**: state publication, view updates, input handling, and presentation.
- **Never** do blocking work on main for timeline/search open paths, startup checks, or settings pickers.
- Move heavy work off main (`Task.detached`, actors, background queues): SQLite/file validation, OCR, screenshot capture, metadata/icon lookup, image decode, and large layout calculations.
- **Do not use blocking primitives on UI paths**: `DispatchSemaphore.wait()`, `DispatchQueue.sync`, `Thread.sleep`, or equivalent blocking waits.
- For duplicate triggers (`onAppear` + controller calls), **coalesce** with an in-flight task/join pattern; do not silently skip important loads.
- In SwiftUI render paths (`body`, cell builders), avoid synchronous system/file APIs (`NSWorkspace`, `FileManager`, SQLite, image decoding). Use async caches/view models.
- Keep list/grid identity stable (`result.id`, model IDs). Avoid index-based IDs and avoid forcing full subtree recreation via generation `.id(...)` on large containers.
- Guard geometry/preference-driven state writes with an epsilon to prevent layout/preference feedback loops.
- Cache expensive derived layout data (timeline/treemap block geometry) with explicit invalidation keys (snapshot revision, frame count, zoom, etc.).
- Prefer natural `@Published` updates; avoid manual broad invalidation (`objectWillChange.send()`) unless there is a documented, minimal-scope reason.
- Instrument critical UX paths with `Log.recordLatency` and watch p50/p95 (timeline open, search open, live screenshot/OCR, picker validation). Regressions should block merge.
- Required smoke checks before merge for UI/perf-sensitive changes:
  - Timeline close → reopen (prerendered path): no stale tape, no hitching.
  - Search overlay open and navigate: no full-grid teardown thrash.
  - Settings/storage picker validation: no UI freeze while verifying paths.

### 7. Daily Metrics Instrumentation (Mandatory)

- **Any newly added feature or user action must add `daily_metrics` instrumentation in the same change**.
- Add a new `DailyMetricsQueries.MetricType` (and metadata schema) when no existing metric accurately represents the action.
- Wire the metric emission at the action entry/outcome points (for example: opened, submitted, succeeded, failed/no-results where applicable).

### 8. Never Fall Back to Ad-Hoc Signing in Dev Build Scripts

- `build_and_sign.sh` and `dev.sh` sign dev builds with a stable local identity (`Retrace Dev Local`) instead of ad-hoc (`--sign -`) so macOS Screen Recording/Accessibility grants (TCC) survive every rebuild. If signing fails, both scripts **fail the build** rather than silently falling back to ad-hoc.
- `build_and_sign.sh` also enforces `Authority=Retrace Dev Local` via `codesign --verify --deep --strict` and `Authority` checks pre- and post-install (for both the app bundle and nested helpers), disarms any running or staged Sparkle updaters before replacing `/Applications/Retrace.app`, and marks `RetraceIsDevBuild = true` (with Sparkle auto-update disabled in dev builds).
- **Do not "fix" a signing failure by reverting that identity to `--sign -` or otherwise making the fallback silent** — that reintroduces the exact permission-churn problem this setup exists to eliminate, and it won't be obvious until permissions start resetting again. The correct fix is `./scripts/setup_dev_signing_identity.sh` (or `--replace`), never a script change.
- Full explanation and troubleshooting: see [Code Signing for Local Development](#code-signing-for-local-development) above.

### 9. Rebuild the Installed App Before Live Testing

- The app in `/Applications` only contains your changes after `./build_and_sign.sh` has run. `swift build` / `swift test` leave it untouched, so a live pass without a rebuild tests old code and can hide or invent bugs.
- **Before any live run of the real app** (computer-use or other UI automation, manual smoke checks, screenshots of the running app, verifying a fix "in the app"), run `./build_and_sign.sh` first and confirm it succeeded. Quit any running Retrace so the new build is the one launched.
- Offscreen/headless checks (unit tests, `swift test --filter RetraceTests.DesignSystemGalleryTests` snapshot rendering) don't need the installed app and don't need this rebuild.
- `./dev.sh` is the debug alternative: it runs in place under a separate bundle ID (`io.retrace.app.dev`) with its own permission grants, and does not touch `/Applications`.
- If signing fails, follow Rule 8 (run `./scripts/setup_dev_signing_identity.sh`); never switch to ad-hoc signing.

---

## Additional Resources

- **AGENTS.md Specification**: https://agents.md
- **Contribution Guide**: [CONTRIBUTING.md](CONTRIBUTING.md)
- **Human README**: [README.md](README.md)

---

_This file follows the AGENTS.md standard for AI agent guidance. Last updated: 2026-04-04_
