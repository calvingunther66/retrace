import Foundation
import AppKit
import ImageIO
import Shared
import Database
import Storage
import Search

/// Background actor that describes screenshots with a vision-capable LLM (via OpenRouter)
/// and writes the descriptions into a searchable FTS5 index, so search can match on visual
/// content (icons, diagrams, photos, layout) that OCR text alone never captures.
///
/// Runs a single serial polling loop (like `RetentionManager`, not `FrameProcessingQueue`'s
/// worker pool — a daily request budget serializes throughput regardless of concurrency).
///
/// Two lanes, ordered by priority but sharing ONE daily attempt budget:
///  - **Fresh lane**: frames captured within the last 72 hours, selected before any backlog.
///  - **Backfill lane**: everything older.
///  Both are capped by `dailyBackfillBudget` (default 600) request *attempts*/day — failed attempts count — tracked
///  via the `semantic_index_requests` table (a DB row, not UserDefaults, so a crash mid-request still counts
///  against the day's budget).
///
/// How many frames each request carries is decided by `SemanticBatchController` (5 → 8 → 12 behind a permanent
/// N=5 control arm); see that type for why larger batches are the lever and how they are kept safe.
public actor SemanticIndexer {
    private let database: DatabaseManager
    private let storage: StorageManager
    private let openRouterClient: OpenRouterClient
    private let entityMesh: any EntityMeshProtocol
    private let cognitiveSessionizer: any CognitiveSessionizerProtocol
    private let vectorEngine: any AcceleratedVectorEngineProtocol
    // Deliberately NOT `.allowAll` by default — see `hasReceivedPolicySync` below. The actual
    // policy value here doesn't matter until that flag is true, since `processNextBatch`
    // refuses to dispatch anything before then.
    private var appFilterPolicy: AppFilterPolicy = .allowAll

    // `AppCoordinator.applyPowerSettings()` computes the real exclusion policy from settings
    // and calls `updateAppFilterPolicy`, but that happens only after `ServiceContainer`
    // constructs and starts this actor — there's a real window at app launch where the loop
    // could run a batch against the still-default `.allowAll` policy, uploading screenshots
    // from apps the user excluded from OCR before the exclusion list ever reaches this actor.
    // Refusing to dispatch until the first sync closes that window without needing
    // `ServiceContainer` to duplicate `AppCoordinator`'s settings-parsing logic just to pass an
    // initial value into the constructor.
    private var hasReceivedPolicySync = false

    private var loopTask: Task<Void, Never>?
    private var isRunning = false
    public private(set) var currentStatus: SemanticIndexStatus = .idle
    public private(set) var currentStatusMessage: String? = nil

    /// Live-toggle read from UserDefaults every loop iteration, so flipping this in Settings
    /// takes effect without an app restart (there's no push notification wiring the way
    /// `FrameProcessingQueue.ocrEnabled` gets pushed via `updatePowerConfig`, so this polls).
    ///
    /// Retired: AI visual indexing is permanently off (the settings toggle was removed and `ServiceContainer` no
    /// longer starts this actor). Kept hard-off here so a stale persisted flag can never re-enable uploads.
    private var isEnabled: Bool { false }

    /// Defaults key for the largest batch the controller may ramp to (clamped to the controller's steps; default 12).
    public static let batchCeilingDefaultsKey = "semanticIndexBatchCeiling"
    private static let batchControllerSnapshotKey = "semanticIndexBatchControllerSnapshot"
    /// Defaults key: set to false to send every pending frame to the model instead of one per near-identical run.
    public static let neighborDedupDefaultsKey = "semanticIndexNeighborDedup"
    private var batchController: SemanticBatchController
    private var failureBackoff = SemanticFailureBackoff()
    private let frameGrouper = SemanticFrameGrouper()
    private var batchControllerCeiling: Int
    /// Single source of truth for the backfill request budget — also read by
    /// `AppCoordinator.getSemanticIndexStatistics()` for the System Monitor readout, so that
    /// display can never drift from what actually governs throttling here.
    public static let dailyBackfillBudget = 600
    private let freshLaneWindow: TimeInterval = 72 * 3600
    private let idlePollInterval: Duration = .seconds(30)
    // OpenRouter's free-tier shared pool caps at 20 requests/minute across ALL free models a
    // key uses (including interactive "Ask AI" calls happening concurrently) — 4s keeps this
    // indexer's own contribution to ~15/min, leaving headroom rather than sitting at the edge.
    private let interBatchDelay: Duration = .seconds(4)

    public init(
        database: DatabaseManager,
        storage: StorageManager,
        entityMesh: any EntityMeshProtocol,
        cognitiveSessionizer: any CognitiveSessionizerProtocol,
        vectorEngine: any AcceleratedVectorEngineProtocol,
        openRouterClient: OpenRouterClient = OpenRouterClient()
    ) {
        self.database = database
        self.storage = storage
        self.openRouterClient = openRouterClient
        self.entityMesh = entityMesh
        self.cognitiveSessionizer = cognitiveSessionizer
        self.vectorEngine = vectorEngine
        let ceiling = Self.readBatchCeiling()
        var config = SemanticBatchController.Config()
        config.ceiling = ceiling
        self.batchControllerCeiling = ceiling
        self.batchController = SemanticBatchController(
            config: config,
            restoring: Self.loadBatchControllerSnapshot(),
            nowMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
    }

    // MARK: - Lifecycle

    public func start() async {
        guard !isRunning else {
            Log.warning("[SemanticIndexer] Already running", category: .processing)
            return
        }
        isRunning = true
        Log.info("[SemanticIndexer] Started", category: .processing)

        loopTask = Task {
            while !Task.isCancelled {
                let outcome = await self.processNextBatch()
                let delay: Duration
                switch outcome {
                case .processed:
                    delay = self.interBatchDelay
                case .emptyQueue, .budgetExhausted, .disabled, .noAPIKey, .awaitingPolicySync:
                    delay = self.idlePollInterval
                case .rateLimited(let retryAfterSeconds):
                    delay = .seconds(max(retryAfterSeconds, 5))
                case .error:
                    // During a provider outage, space retries out instead of burning the daily cap on them.
                    delay = self.failureBackoff.delaySeconds.map { .seconds($0) } ?? self.idlePollInterval
                case .pausedForPressure:
                    delay = self.idlePollInterval
                case .quotaExhausted(let until):
                    // Sleep toward the reset in bounded slices so stop() and the Settings toggle still take effect.
                    delay = .seconds(min(900, max(30, Int(until.timeIntervalSinceNow))))
                }
                try? await Task.sleep(for: delay, clock: .continuous)
            }
        }
    }

    public func stop() async {
        guard isRunning else { return }
        loopTask?.cancel()
        loopTask = nil
        isRunning = false
        currentStatus = .idle
        currentStatusMessage = nil
        Log.info("[SemanticIndexer] Stopped", category: .processing)
    }

    /// Returns current status snapshot for System Monitor & UI readout.
    public func getStatusInfo() -> (status: SemanticIndexStatus, message: String?) {
        guard isEnabled else {
            return (.disabled, nil)
        }
        return (currentStatus, currentStatusMessage)
    }

    /// Interrupts any running batch or sleep backoff, resets stalled & retryable frames in SQLite,
    /// cleans up dangling requests, and immediately launches a fresh indexing cycle.
    @discardableResult
    public func forceRestart(resetFailedFrames: Bool = true) async -> (resetFrameCount: Int, cleanedRequestCount: Int) {
        Log.info("[SemanticIndexer] Force restart requested", category: .processing)
        currentStatus = .restarting
        currentStatusMessage = "Restarting indexer and resetting backlog..."

        // 1. Cancel active loop
        loopTask?.cancel()
        loopTask = nil
        isRunning = false

        // 2. Clean up database state
        var resetCount = 0
        var cleanedCount = 0
        if resetFailedFrames {
            resetCount = (try? await database.resetStalledAndFailedSemanticFrames(includePermanentlyFailed: false)) ?? 0
        }
        cleanedCount = (try? await database.cleanDanglingDispatchedSemanticRequests()) ?? 0

        Log.info(
            "[SemanticIndexer] Reset \(resetCount) stalled frames and \(cleanedCount) dangling requests",
            category: .processing
        )

        // 3. Restart loop immediately
        await start()

        return (resetFrameCount: resetCount, cleanedRequestCount: cleanedCount)
    }

    public func updateAppFilterPolicy(_ policy: AppFilterPolicy) {
        appFilterPolicy = policy
        hasReceivedPolicySync = true
    }

    // MARK: - Batch processing

    private enum BatchOutcome {
        case processed(count: Int)
        case emptyQueue
        case budgetExhausted
        case disabled
        case noAPIKey
        case awaitingPolicySync
        case rateLimited(retryAfterSeconds: Int)
        case error(String)
        case pausedForPressure
        /// Provider's daily free-model quota is exhausted; nothing can succeed until `until`.
        case quotaExhausted(until: Date)
    }

    private let appleFoundationModelService = AppleFoundationModelService.shared

    private func processNextBatch() async -> BatchOutcome {
        guard isEnabled else {
            currentStatus = .disabled
            currentStatusMessage = nil
            Log.debug("[SemanticIndexer] Skipping cycle: disabled in Settings", category: .processing)
            return .disabled
        }

        // Both stages below do local, memory-resident work (on-device NL/Foundation
        // Model inference, CGImageSource decoding, growing the in-memory vector
        // buffer in AcceleratedVectorEngine) on top of capture/encoding/OCR, which
        // are already the machine's biggest consumers. Skipping a cycle entirely
        // under critical system pressure — rather than only reacting to this
        // actor's own footprint — keeps this background indexing from adding load
        // at exactly the moment the system can least afford it (see
        // FrameProcessingQueue's OCR backpressure for the same reasoning).
        guard ResourcePressureMonitor.shared.currentLevel != .critical else {
            currentStatus = .pausedForPressure
            currentStatusMessage = "Paused: system memory pressure is critical"
            Log.warning("[SemanticIndexer] Skipping cycle: system pressure critical", category: .processing)
            return .pausedForPressure
        }

        // Never dispatch before the real app-exclusion policy has arrived from
        // AppCoordinator — see `hasReceivedPolicySync`'s doc comment.
        guard hasReceivedPolicySync else {
            currentStatus = .idle
            currentStatusMessage = "Awaiting policy sync"
            Log.debug("[SemanticIndexer] Skipping cycle: awaiting first app-filter policy sync", category: .processing)
            return .awaitingPolicySync
        }

        let model = Self.readIndexingModel()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let freshCutoffMs = nowMs - Int64(freshLaneWindow * 1000)

        // Stage 0: line the dense vector file up with its registry and re-embed lost vectors.
        await reconcileVectorIndex()

        // Stage 1: Fast on-device baseline sweep using Apple Foundation Models / NaturalLanguage
        // Runs independently of OpenRouter API key so local entity mesh, cognitive episodes,
        // and on-device vector embeddings are always generated.
        await processBaselineStage(nowMs: nowMs)

        let apiKey = OpenRouterCredentialsManager.getAPIKey() ?? ""
        guard !apiKey.isEmpty else {
            currentStatus = .awaitingKey
            currentStatusMessage = "OpenRouter API Key not configured (Stage 1 on-device active)"
            Log.info("[SemanticIndexer] OpenRouter API key not configured; Stage 1 baseline on-device indexing active", category: .processing)
            return .noAPIKey
        }

        // Stage 2: Deep visual indexing via vision LLM, strictly governed by daily request budget
        do {
            let dailyRemaining = try await remainingDailyBudgetToday(nowMs: nowMs)
            guard dailyRemaining >= 1 else {
                currentStatus = .budgetExhausted
                currentStatusMessage = "Daily request limit (\(Self.dailyBackfillBudget)) reached · Resets at UTC midnight"
                Log.info("[SemanticIndexer] Daily budget exhausted (\(Self.dailyBackfillBudget) requests used today)", category: .processing)
                return .budgetExhausted
            }

            refreshBatchControllerCeiling(nowMs: nowMs)
            let plan = batchController.plan(nowMs: nowMs)
            let dedupEnabled = Self.neighborDedupEnabled()
            // With grouping on, a batch is filled with one frame per distinct screen, so the pool must be wide
            // enough to hold a full batch of distinct groups even when most pending frames are repeats.
            let poolLimit = dedupEnabled ? max(96, batchController.maxN * 8) : batchController.maxN * 3 / 2
            let candidates = try await database.selectPendingSemanticFrames(
                limit: poolLimit, // headroom in case some get filtered out below
                freshCutoffMs: freshCutoffMs
            )

            guard !candidates.isEmpty else {
                currentStatus = .idle
                currentStatusMessage = "All eligible frames indexed"
                Log.debug("[SemanticIndexer] Skipping cycle: no pending frames match selection criteria", category: .processing)
                return .emptyQueue
            }

            var lane: String?
            var pool: [SemanticIndexQueries.PendingFrame] = []

            var denylistedFrameIDs: [Int64] = []
            var denylistKinds = Set<String>()
            for candidate in candidates {
                guard appFilterPolicy.allows(bundleID: candidate.bundleID) else {
                    try await database.markSemanticFramesSkipped([candidate.frameID])
                    continue
                }

                // Built-in cloud-upload denylist (password managers and their web vaults): these
                // frames never leave the device, regardless of the user's per-app exclusions.
                if let denial = CloudIndexingPolicy.denial(bundleID: candidate.bundleID, browserURL: candidate.browserUrl) {
                    denylistedFrameIDs.append(candidate.frameID)
                    denylistKinds.insert(denial.kind)
                    continue
                }

                let candidateLane = candidate.createdAtMs >= freshCutoffMs ? "fresh" : "backfill"
                if let lane, candidateLane != lane {
                    continue // wrong lane for this batch — leave it for a later cycle
                }

                lane = candidateLane
                pool.append(candidate)
            }

            if !denylistedFrameIDs.isEmpty {
                try await database.markSemanticFramesSkipped(denylistedFrameIDs)
                try? await database.recordMetricEvent(
                    metricType: .semanticIndexDenylistSkip,
                    metadata: "{\"count\":\(denylistedFrameIDs.count),\"stage\":\"deep\",\"matched\":\"\(denylistKinds.sorted().joined(separator: "+"))\"}"
                )
                Log.info("[SemanticIndexer] Skipped \(denylistedFrameIDs.count) frames from the cloud-upload denylist", category: .processing)
            }

            guard let resolvedLane = lane, !pool.isEmpty else {
                currentStatus = .idle
                currentStatusMessage = "No pending frames match selection"
                return .emptyQueue
            }

            var batch: [SemanticIndexQueries.PendingFrame] = []
            var siblingsByRepresentative: [Int64: [SemanticIndexQueries.PendingFrame]] = [:]
            if dedupEnabled {
                let groups = await groupNearIdenticalFrames(pool)
                let byID = Dictionary(pool.map { ($0.frameID, $0) }, uniquingKeysWith: { first, _ in first })
                for group in groups.prefix(plan.targetN) {
                    guard let representative = byID[group.representative.frameID] else { continue }
                    batch.append(representative)
                    siblingsByRepresentative[representative.frameID] = group.siblings.compactMap { byID[$0.frameID] }
                }
            } else {
                batch = Array(pool.prefix(plan.targetN))
            }

            // Sort batch chronologically (oldest to newest) so the vision model sees the
            // true forward temporal progression of the user's workflow.
            let sortedBatch = batch.sorted { $0.createdAtMs < $1.createdAtMs }

            currentStatus = .running
            currentStatusMessage = "Deep indexing \(sortedBatch.count) frames..."

            return await dispatch(
                batch: sortedBatch, siblings: siblingsByRepresentative,
                lane: resolvedLane, model: model, apiKey: apiKey, plan: plan
            )
        } catch {
            currentStatus = .error
            currentStatusMessage = error.localizedDescription
            Log.error("[SemanticIndexer] Batch selection failed: \(error.localizedDescription)", category: .processing)
            return .error(error.localizedDescription)
        }
    }

    /// Stage 1: Fast image-free on-device baseline indexing using Apple Foundation Models & NaturalLanguage.
    /// Operates purely on OCR text and window metadata without network calls or vision token spend.
    private func processBaselineStage(nowMs: Int64) async {
        guard let pendingFrames = try? await database.selectPendingBaselineSemanticFrames(limit: 50),
              !pendingFrames.isEmpty else {
            return
        }

        for frame in pendingFrames {
            guard appFilterPolicy.allows(bundleID: frame.bundleID) else {
                try? await database.markSemanticFramesSkipped([frame.frameID])
                continue
            }

            let ocrData = try? await database.getOCRTextForFrame(frameID: frame.frameID)

            let baselineDesc = await appleFoundationModelService.generateBaselineSemanticDescription(
                appName: frame.bundleID,
                windowTitle: frame.windowName ?? ocrData?.title,
                browserURL: frame.browserUrl ?? ocrData?.chromeText,
                ocrText: ocrData?.mainText ?? ""
            )

            let finalDesc = baselineDesc ?? "App: \(frame.bundleID ?? "System")"
            try? await database.writeBaselineSemanticDescription(
                frameID: frame.frameID,
                description: finalDesc,
                indexedAtMs: nowMs
            )

            // Stage 1 Cognitive Memory System Integration
            // 1. Harvest entities into Knowledge Mesh
            _ = try? await entityMesh.harvestEntities(
                from: ocrData?.mainText ?? "",
                appName: frame.bundleID,
                windowTitle: frame.windowName ?? ocrData?.title,
                browserURL: frame.browserUrl ?? ocrData?.chromeText,
                frameID: frame.frameID,
                episodeID: nil
            )

            // 2. Cluster into cognitive episodes and score keyframe salience
            let pending = PendingCognitiveFrame(
                frameID: frame.frameID,
                timestamp: Date(timeIntervalSince1970: Double(frame.createdAtMs) / 1000.0),
                appName: frame.bundleID ?? "Unknown",
                windowTitle: frame.windowName ?? ocrData?.title,
                browserURL: frame.browserUrl ?? ocrData?.chromeText,
                ocrText: ocrData?.mainText ?? ""
            )
            _ = try? await cognitiveSessionizer.clusterFrames([pending])

            // 3. Generate on-device dense vector embedding
            await embedAndIndex(text: finalDesc, frameID: frame.frameID, stage: "baseline")
        }
        await vectorEngine.flushPendingPersist()
    }

    /// Embeds `text` on-device and adds it to the dense index.
    private func embedAndIndex(text: String, frameID: Int64, stage: String) async {
        await indexVector(await vectorEngine.embedTextOnDevice(text), frameID: frameID, stage: stage)
    }

    /// Adds an embedding to the dense index. A wrong-sized or all-zero embedding (no embeddable
    /// words, model unavailable) is logged and skipped rather than stored: the engine rejects both,
    /// and the old code swallowed that silently.
    private func indexVector(_ embedding: [Float], frameID: Int64, stage: String) async {
        do {
            try await vectorEngine.addVector(frameID: FrameID(value: frameID), vector: embedding)
        } catch {
            Log.debug("[SemanticIndexer] Not indexing vector for frame \(frameID) (\(stage)): \(error.localizedDescription)", category: .processing)
        }
    }

    private var vectorReconcileReported = false
    private static let reembedSliceSize = 25

    /// Emits the engine's load-time reconcile report once per launch, then re-embeds a bounded slice
    /// of frames whose vectors were lost (registry row but no vector in `vectors.bin`, e.g. after a
    /// crash inside the persist debounce window).
    ///
    /// Re-embedding is on-device and uses window title + OCR text, not the original description:
    /// the original vision/baseline description is not retrievable by frame ID. It is the same NL
    /// embedder, so the vectors are comparable, just built from different text. Frames that no
    /// longer exist, belong to excluded apps, or carry a redaction reason are dropped from the
    /// to-do list instead of embedded.
    private func reconcileVectorIndex() async {
        guard let engine = vectorEngine as? AcceleratedVectorEngine else { return }
        do { try await engine.initialize() } catch {
            Log.warning("[SemanticIndexer] Vector index init failed: \(error.localizedDescription)", category: .processing)
            return
        }

        if !vectorReconcileReported {
            vectorReconcileReported = true
            if let report = await engine.takeReconcileReport() {
                try? await database.recordMetricEvent(
                    metricType: .vectorIndexReconcile,
                    metadata: "{\"event\":\"load\",\"source\":\"\(report.source.rawValue)\",\"loaded\":\(report.loadedVectors),\"droppedGone\":\(report.droppedGoneFrames),\"healedMetadata\":\(report.healedMetadataRows),\"missing\":\(report.missingVectors),\"unverified\":\(report.unverifiedVectors)}"
                )
            }
        }

        let missing = await engine.missingVectorFrameIDs
        guard !missing.isEmpty else { return }

        var handled: [Int64] = []
        var reembedded = 0
        var skipped = 0
        for frameID in missing.prefix(Self.reembedSliceSize) {
            let frame: FrameReference?
            do {
                frame = try await database.getFrame(id: FrameID(value: frameID))
            } catch {
                continue // transient DB error: leave it on the list for the next cycle
            }
            handled.append(frameID)

            guard let frame,
                  frame.metadata.redactionReason == nil,
                  appFilterPolicy.allows(bundleID: frame.metadata.appBundleID) else {
                skipped += 1
                continue
            }

            let ocr = try? await database.getOCRTextForFrame(frameID: frameID)
            let text = [frame.metadata.windowName ?? ocr?.title, ocr.map { String($0.mainText.prefix(600)) }]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: ". ")
            guard !text.isEmpty else {
                skipped += 1
                continue
            }

            let embedding = await engine.embedTextOnDevice(text)
            do {
                try await engine.addVector(frameID: FrameID(value: frameID), vector: embedding)
                reembedded += 1
            } catch {
                skipped += 1
            }
        }

        await engine.acknowledgeMissingVectors(handled)
        await engine.flushPendingPersist()
        let remaining = await engine.missingVectorFrameIDs.count
        try? await database.recordMetricEvent(
            metricType: .vectorIndexReconcile,
            metadata: "{\"event\":\"reembed\",\"reembedded\":\(reembedded),\"skipped\":\(skipped),\"remaining\":\(remaining)}"
        )
        Log.info("[SemanticIndexer] Vector re-embed: \(reembedded) restored, \(skipped) skipped, \(remaining) remaining", category: .processing)
    }

    private func remainingDailyBudgetToday(nowMs: Int64) async throws -> Int {
        let utcCalendar = { () -> Calendar in
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC")!
            return cal
        }()
        let now = Date(timeIntervalSince1970: Double(nowMs) / 1000)
        let dayStart = utcCalendar.startOfDay(for: now)
        let dayStartMs = Int64(dayStart.timeIntervalSince1970 * 1000)

        // Visual indexing ONLY counts its own requests (lane != 'search') so direct timeline searches never consume this budget
        let usedToday = try await database.countVisualIndexingSemanticRequestsToday(utcDayStartMs: dayStartMs)
        return max(0, Self.dailyBackfillBudget - usedToday)
    }

    private func dispatch(
        batch: [SemanticIndexQueries.PendingFrame],
        siblings: [Int64: [SemanticIndexQueries.PendingFrame]] = [:],
        lane: String,
        model: String,
        apiKey: String,
        plan: SemanticBatchController.Plan
    ) async -> BatchOutcome {
        var frameInputs: [OpenRouterClient.SemanticFrameInput] = []
        let baseTimeMs = batch.first?.createdAtMs ?? 0

        for frame in batch {
            do {
                let jpeg = try await extractDownscaledJPEG(for: frame)
                let deltaSeconds = max(0, (frame.createdAtMs - baseTimeMs) / 1000)
                var timeDesc = "+\(deltaSeconds)s"
                if let run = siblings[frame.frameID], !run.isEmpty {
                    // Tell the model this one image stands for a longer unchanged stretch.
                    let times = run.map(\.createdAtMs) + [frame.createdAtMs]
                    let spanSeconds = ((times.max() ?? 0) - (times.min() ?? 0)) / 1000
                    timeDesc += ", screen unchanged for ~\(Self.humanDuration(seconds: spanSeconds)) across \(run.count + 1) captures"
                }
                frameInputs.append(OpenRouterClient.SemanticFrameInput(
                    frameID: frame.frameID,
                    jpegData: jpeg,
                    appName: frame.bundleID,
                    windowTitle: frame.windowName.map(CloudIndexingPolicy.scrubURLs(in:)),
                    browserURL: frame.browserUrl.map(CloudIndexingPolicy.scrubURLField),
                    relativeTimeDescription: timeDesc
                ))
            } catch {
                Log.warning(
                    "[SemanticIndexer] Failed to extract frame \(frame.frameID): \(error.localizedDescription)",
                    category: .processing
                )
                try? await database.markSemanticFramesFailed([frame.frameID], permanently: false)
            }
        }

        guard !frameInputs.isEmpty else { return .emptyQueue }

        let requestedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
        let requestRowID: Int64
        do {
            requestRowID = try await database.recordSemanticIndexDispatch(
                frameIDs: frameInputs.map(\.frameID),
                lane: lane,
                requestedAtMs: requestedAtMs,
                batchTarget: plan.targetN,
                arm: plan.arm
            )
        } catch {
            currentStatus = .error
            currentStatusMessage = "Failed to record dispatch: \(error.localizedDescription)"
            Log.error("[SemanticIndexer] Failed to record dispatch: \(error.localizedDescription)", category: .processing)
            return .error(error.localizedDescription)
        }

        // Tracks which frames actually committed a description (each `writeSemanticDescription`
        // call commits its own transaction) so a throw partway through the loop below only
        // reconsiders the frames that never got written — see the catch block.
        var writtenFrameIDs: [Int64] = []
        var propagatedCount = 0
        do {
            let outcome = try await openRouterClient.describeFramesDetailed(
                frames: frameInputs,
                apiKey: apiKey,
                model: model
            )
            let parsed = outcome.parsed

            let indexedAtMs = Int64(Date().timeIntervalSince1970 * 1000)
            for result in parsed {
                try await database.writeSemanticDescription(
                    frameID: result.frameID,
                    description: result.description,
                    indexedAtMs: indexedAtMs
                )
                writtenFrameIDs.append(result.frameID)

                // Update vector embedding with deep visual affordances
                let deepVec = await vectorEngine.embedTextOnDevice(result.description)
                await indexVector(deepVec, frameID: result.frameID, stage: "deep")

                // The rest of this frame's near-identical run shares its description. Each sibling gets its own
                // FTS row (retention deletes per frame, so rows must not be shared). Best-effort: a sibling that
                // fails to write simply stays pending and is described on a later cycle.
                for sibling in siblings[result.frameID] ?? [] {
                    do {
                        try await database.writeSemanticDescription(
                            frameID: sibling.frameID, description: result.description, indexedAtMs: indexedAtMs
                        )
                        await indexVector(deepVec, frameID: sibling.frameID, stage: "deep-sibling")
                        propagatedCount += 1
                    } catch {
                        Log.warning("[SemanticIndexer] Could not propagate description to frame \(sibling.frameID): \(error.localizedDescription)", category: .processing)
                    }
                }
            }
            failureBackoff.recordSuccess()
            if propagatedCount > 0 {
                let runs = siblings.values.filter { !$0.isEmpty }
                try? await database.recordMetricEvent(
                    metricType: .semanticIndexFramesPropagated,
                    metadata: "{\"reps\":\(parsed.count),\"propagated\":\(propagatedCount),\"groups\":\(runs.count),\"maxRun\":\((runs.map(\.count).max() ?? 0) + 1)}"
                )
            }
            await vectorEngine.flushPendingPersist()

            // Frames the reply did not describe: a reply cut off by the output limit that still produced entries
            // says the REQUEST was too big, so those frames go back without spending a retry strike.
            let decision = SemanticOutcomePolicy.classify(
                parsedCount: parsed.count,
                unparsedFrameIDs: outcome.unparsedFrameIDs,
                truncated: outcome.truncated
            )
            if !decision.transientFrameIDs.isEmpty {
                try await database.markSemanticFramesTransientRetry(decision.transientFrameIDs)
            }
            if !decision.strikeFrameIDs.isEmpty {
                try await database.markSemanticFramesRetryPending(decision.strikeFrameIDs)
            }
            let unparsedFrameIDs = outcome.unparsedFrameIDs

            let outcomeStatus = unparsedFrameIDs.isEmpty ? "success" : "partial"
            try await database.updateSemanticIndexRequestOutcome(
                requestRowID: requestRowID,
                status: outcomeStatus,
                httpStatus: 200,
                errorMessage: nil
            )
            try? await database.updateSemanticIndexRequestTelemetry(
                requestRowID: requestRowID,
                telemetry: SemanticIndexQueries.RequestTelemetry(
                    bodyBytes: outcome.bodyBytes,
                    promptTokens: outcome.promptTokens,
                    completionTokens: outcome.completionTokens,
                    finishReason: outcome.finishReason,
                    latencyMs: outcome.latencyMs,
                    parsedCount: parsed.count,
                    contentEmpty: outcome.contentWasEmpty
                )
            )
            let meanChars: Double? = parsed.isEmpty ? nil : Double(parsed.reduce(0) { $0 + $1.description.count }) / Double(parsed.count)
            await recordBatchOutcome(
                .completed(sent: frameInputs.count, parsed: parsed.count, truncated: outcome.truncated, meanChars: meanChars),
                plan: plan
            )

            currentStatus = .running
            currentStatusMessage = "Indexed \(parsed.count) frames (lane=\(lane))"

            Log.info(
                "[SemanticIndexer] Batch complete: \(parsed.count) described, \(unparsedFrameIDs.count) unparsed (lane=\(lane))",
                category: .processing
            )
            try? await database.recordMetricEvent(
                metricType: .semanticIndexBatchOutcome,
                metadata: "{\"outcome\":\"\(outcomeStatus)\",\"lane\":\"\(lane)\",\"count\":\(parsed.count),\"n\":\(frameInputs.count),\"arm\":\"\(plan.arm)\",\"finish\":\"\(outcome.finishReason ?? "none")\",\"truncated\":\(outcome.truncated)}"
            )
            return .processed(count: parsed.count)
        } catch {
            // A cancelled task (app quit mid-batch, `stop()` racing an in-flight request) is not
            // a per-frame failure — the frames never got a real chance to succeed or fail against
            // the API. Leave their status untouched so they're simply reselected next launch,
            // rather than spending a retry attempt; three quits that happen to race the same
            // frames would otherwise strand them at `semanticStatus = 8` forever.
            let isCancellation = Task.isCancelled
                || error is CancellationError
                || (error as NSError).code == NSURLErrorCancelled
            if isCancellation {
                Log.debug("[SemanticIndexer] Batch cancelled mid-dispatch — leaving unwritten frames pending", category: .processing)
                try? await database.updateSemanticIndexRequestOutcome(
                    requestRowID: requestRowID,
                    status: "cancelled",
                    httpStatus: 0,
                    errorMessage: "cancelled"
                )
                return .error("cancelled")
            }

            let nsError = error as NSError
            let isTransient = Self.isTransientError(nsError)
            // Only frames that never committed a description need to be reconsidered — anything
            // in `writtenFrameIDs` already durably committed its own transaction (status=2)
            // before this frame threw; reverting it to pending would have the next cycle's
            // `writeDescriptionUnguarded` delete a still-valid description and re-spend a
            // daily-budget slot re-describing something already correctly indexed.
            let unwrittenFrameIDs = frameInputs.map(\.frameID).filter { !writtenFrameIDs.contains($0) }
            if !unwrittenFrameIDs.isEmpty {
                if isTransient {
                    // Rate limits, 5xx, and transport failures are lane/API-wide, not a property
                    // of these specific frames — reset to pending without spending a retry
                    // attempt, so a blip doesn't permanently strand frames that had the bad luck
                    // to be in-flight during it (see markTransientRetry's doc comment).
                    try? await database.markSemanticFramesTransientRetry(unwrittenFrameIDs)
                } else {
                    try? await database.markSemanticFramesFailed(unwrittenFrameIDs, permanently: false)
                }
            }
            try? await database.updateSemanticIndexRequestOutcome(
                requestRowID: requestRowID,
                status: "failed",
                httpStatus: nsError.code,
                errorMessage: nsError.localizedDescription
            )
            let errorKind = Self.errorKind(of: nsError)
            try? await database.updateSemanticIndexRequestTelemetry(
                requestRowID: requestRowID,
                telemetry: SemanticIndexQueries.RequestTelemetry(
                    bodyBytes: nsError.userInfo[OpenRouterClient.requestBytesKey] as? Int,
                    errorKind: errorKind
                )
            )
            try? await database.recordMetricEvent(
                metricType: .semanticIndexBatchOutcome,
                metadata: "{\"outcome\":\"failed\",\"lane\":\"\(lane)\",\"transient\":\(isTransient),\"n\":\(frameInputs.count),\"arm\":\"\(plan.arm)\",\"errorKind\":\"\(errorKind)\"}"
            )
            // Only API/transport errors are evidence about batch size; a local DB failure is not.
            if let controllerOutcome = Self.controllerOutcome(for: nsError, sent: frameInputs.count) {
                await recordBatchOutcome(controllerOutcome, plan: plan)
                switch controllerOutcome {
                case .availabilityFailure, .timedOut:
                    failureBackoff.recordAvailabilityFailure()
                    if let delay = failureBackoff.delaySeconds {
                        Log.warning("[SemanticIndexer] \(failureBackoff.consecutiveFailures) availability failures in a row — backing off \(delay)s", category: .processing)
                        try? await database.recordMetricEvent(
                            metricType: .semanticIndexBackoff,
                            metadata: "{\"streak\":\(failureBackoff.consecutiveFailures),\"delaySec\":\(delay)}"
                        )
                    }
                default:
                    break
                }
            }

            if nsError.code == 429 {
                let desc = nsError.localizedDescription
                let isDailyQuota = desc.contains("free-models-per-day") || desc.contains("per-day") || desc.contains("quota")
                if isDailyQuota {
                    // Every retry before the reset is a doomed request that still counts against the budget:
                    // wait for 00:00 UTC instead of probing every few minutes.
                    let resumeAt = SemanticQuotaTime.nextUTCMidnight(after: Date())
                    currentStatus = .rateLimited
                    currentStatusMessage = "OpenRouter free model daily limit reached · Resumes at UTC midnight. Switch model in Settings to continue sooner."
                    Log.warning("[SemanticIndexer] Daily quota exhausted — pausing until \(resumeAt): \(desc)", category: .processing)
                    try? await database.recordMetricEvent(
                        metricType: .semanticIndexQuotaStop,
                        metadata: "{\"kind\":\"daily_429\",\"resumeAtUtc\":\"\(ISO8601DateFormatter().string(from: resumeAt))\"}"
                    )
                    return .quotaExhausted(until: resumeAt)
                }
                let retryAfter = (nsError.userInfo[OpenRouterClient.retryAfterKey] as? Double).map { Int($0.rounded(.up)) } ?? 30
                currentStatus = .rateLimited
                currentStatusMessage = "Rate limited by OpenRouter (429). Retrying shortly..."
                Log.warning("[SemanticIndexer] Rate limited (burst): \(desc)", category: .processing)
                return .rateLimited(retryAfterSeconds: min(max(retryAfter, 30), 300))
            }

            currentStatus = .error
            currentStatusMessage = nsError.localizedDescription
            Log.error("[SemanticIndexer] Dispatch failed: \(nsError.localizedDescription)", category: .processing)
            return .error(nsError.localizedDescription)
        }
    }

    // MARK: - Near-duplicate grouping

    /// Fetches each pool frame's OCR tokens and groups runs of near-identical screens (see `SemanticFrameGrouper`).
    private func groupNearIdenticalFrames(_ pool: [SemanticIndexQueries.PendingFrame]) async -> [SemanticFrameGrouper.Group] {
        var frames: [SemanticFrameGrouper.Frame] = []
        frames.reserveCapacity(pool.count)
        for frame in pool {
            var tokens: Set<String>?
            if let ocr = try? await database.getOCRTextForFrame(frameID: frame.frameID) {
                tokens = SemanticFrameGrouper.tokens(from: [ocr.mainText, ocr.chromeText, ocr.title].compactMap { $0 }.joined(separator: " "))
            }
            frames.append(SemanticFrameGrouper.Frame(
                frameID: frame.frameID,
                segmentID: frame.segmentID,
                bundleID: frame.bundleID,
                contextKey: [frame.bundleID, frame.windowName, frame.browserUrl].map { $0 ?? "" }.joined(separator: "|"),
                createdAtMs: frame.createdAtMs,
                tokens: tokens
            ))
        }
        return frameGrouper.group(frames)
    }

    private static func neighborDedupEnabled() -> Bool {
        let defaults = UserDefaults(suiteName: OpenRouterCredentialsManager.settingsSuiteName) ?? .standard
        return defaults.object(forKey: neighborDedupDefaultsKey) as? Bool ?? true
    }

    static func humanDuration(seconds: Int64) -> String {
        if seconds < 90 { return "\(max(seconds, 1))s" }
        return "\((seconds + 30) / 60)m"
    }

    // MARK: - Batch-size controller plumbing

    private func recordBatchOutcome(_ outcome: SemanticBatchController.Outcome, plan: SemanticBatchController.Plan) async {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let transition = batchController.record(outcome, plan: plan, nowMs: nowMs)
        Self.saveBatchControllerSnapshot(batchController.snapshot)
        switch transition {
        case .none:
            return
        case let .steppedUp(from, to):
            Log.info("[SemanticIndexer] Batch size stepped up \(from) -> \(to)", category: .processing)
            try? await database.recordMetricEvent(
                metricType: .semanticIndexBatchSizeChange,
                metadata: "{\"from\":\(from),\"to\":\(to),\"reason\":\"promoted\"}"
            )
        case let .reverted(from, to, reason):
            Log.warning("[SemanticIndexer] Batch size reverted \(from) -> \(to) (\(reason))", category: .processing)
            try? await database.recordMetricEvent(
                metricType: .semanticIndexBatchSizeChange,
                metadata: "{\"from\":\(from),\"to\":\(to),\"reason\":\"\(reason)\"}"
            )
        }
    }

    /// Rebuilds the controller if the ceiling default changed, keeping its persisted step/cap.
    private func refreshBatchControllerCeiling(nowMs: Int64) {
        let ceiling = Self.readBatchCeiling()
        guard ceiling != batchControllerCeiling else { return }
        var config = SemanticBatchController.Config()
        config.ceiling = ceiling
        batchControllerCeiling = ceiling
        batchController = SemanticBatchController(config: config, restoring: batchController.snapshot, nowMs: nowMs)
        Self.saveBatchControllerSnapshot(batchController.snapshot)
        Log.info("[SemanticIndexer] Batch ceiling set to \(ceiling)", category: .processing)
    }

    private static func readBatchCeiling() -> Int {
        let defaults = UserDefaults(suiteName: OpenRouterCredentialsManager.settingsSuiteName) ?? .standard
        let stored = defaults.integer(forKey: batchCeilingDefaultsKey)
        return stored >= 5 ? min(stored, 12) : 12
    }

    private static func loadBatchControllerSnapshot() -> SemanticBatchController.Snapshot? {
        let defaults = UserDefaults(suiteName: OpenRouterCredentialsManager.settingsSuiteName) ?? .standard
        guard let data = defaults.data(forKey: batchControllerSnapshotKey) else { return nil }
        return try? JSONDecoder().decode(SemanticBatchController.Snapshot.self, from: data)
    }

    private static func saveBatchControllerSnapshot(_ snapshot: SemanticBatchController.Snapshot) {
        let defaults = UserDefaults(suiteName: OpenRouterCredentialsManager.settingsSuiteName) ?? .standard
        if let data = try? JSONEncoder().encode(snapshot) { defaults.set(data, forKey: batchControllerSnapshotKey) }
    }

    private static func errorKind(of error: NSError) -> String {
        if let kind = error.userInfo[OpenRouterClient.errorKindKey] as? String { return kind }
        return error.domain == NSURLErrorDomain ? (error.code == NSURLErrorTimedOut ? "timeout" : "transport") : "other"
    }

    /// Maps a thrown error to what it says about batch size. Returns nil for errors that say nothing about it.
    static func controllerOutcome(for error: NSError, sent: Int) -> SemanticBatchController.Outcome? {
        if error.domain == NSURLErrorDomain {
            switch error.code {
            case NSURLErrorCancelled: return nil
            case NSURLErrorTimedOut: return .timedOut(sent: sent)
            default: return .availabilityFailure(sent: sent)
            }
        }
        guard error.domain == "OpenRouterClient" else { return nil }
        switch error.code {
        case 400, 413, 422:
            let message = error.localizedDescription.lowercased()
            let sizeWords = ["image", "payload", "too large", "too many", "request size", "body", "exceed"]
            return sizeWords.contains(where: message.contains) ? .sizeRejected(sent: sent) : .ignored
        case 401, 402, 403:
            return .ignored
        default:
            return .availabilityFailure(sent: sent)   // 408/429/5xx and embedded-200 errors
        }
    }

    // MARK: - Frame extraction

    private func extractDownscaledJPEG(for frame: SemanticIndexQueries.PendingFrame) async throws -> Data {
        guard let frameWithInfo = try await database.getFrameWithVideoInfoByID(id: FrameID(value: frame.frameID)) else {
            throw ProcessingError.invalidVideoPath(path: "frame \(frame.frameID) not found")
        }
        guard let videoSegment = try await database.getVideoSegment(id: frameWithInfo.frame.videoID) else {
            throw ProcessingError.invalidVideoPath(path: "video \(frameWithInfo.frame.videoID.value) not found")
        }
        let actualSegmentID = try Self.parseActualSegmentID(from: videoSegment.relativePath)
        let fullResJPEG = try await storage.readFrame(
            segmentID: actualSegmentID,
            frameIndex: frameWithInfo.frame.frameIndexInSegment
        )
        return try Self.downscale(fullResJPEG, maxLongEdge: 1280, quality: 0.6)
    }

    private static func parseActualSegmentID(from relativePath: String) throws -> VideoSegmentID {
        let pathComponents = relativePath.split(separator: "/")
        guard let lastComponent = pathComponents.last,
              let actualSegmentID = Int64(lastComponent) else {
            throw ProcessingError.invalidVideoPath(path: relativePath)
        }
        return VideoSegmentID(value: actualSegmentID)
    }

    /// `NSImage.lockFocus()`/`unlockFocus()` manipulate per-thread `NSGraphicsContext` state and
    /// are main-thread-only by AppKit convention — this runs on `SemanticIndexer`'s (non-main)
    /// actor executor, so it deliberately avoids them in favor of `CGImageSource`/
    /// `CGImageDestination`, which are documented thread-safe and never touch
    /// `NSGraphicsContext`. Off-main `lockFocus` use is a known source of sporadic blank/
    /// corrupted output — here that would silently ship a corrupted frame to OpenRouter, get a
    /// plausible-sounding hallucinated description back, and write it into `semanticRanking` as
    /// if it were real, permanently poisoning search for that frame while still burning budget.
    private static func downscale(_ jpegData: Data, maxLongEdge: CGFloat, quality: CGFloat) throws -> Data {
        // Per-image pool: ImageIO creates autoreleased temporaries per
        // thumbnail/encode that would otherwise accumulate on the indexer.
        try autoreleasepool {
            // Never let ImageIO retain decoded surfaces behind our back; the
            // caller holds only the re-encoded JPEG. MaxPixelSize stays exactly
            // the needed long edge (no upscaling below it), so output is unchanged.
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(jpegData as CFData, sourceOptions as CFDictionary) else {
                throw ProcessingError.invalidVideoPath(path: "undecodable JPEG")
            }
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxLongEdge),
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: false
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
                throw ProcessingError.invalidVideoPath(path: "failed to downscale JPEG")
            }

            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
                throw ProcessingError.invalidVideoPath(path: "failed to re-encode downscaled JPEG")
            }
            let destinationOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(destination, thumbnail, destinationOptions as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw ProcessingError.invalidVideoPath(path: "failed to re-encode downscaled JPEG")
            }
            return output as Data
        }
    }

    // MARK: - Settings

    private static func readIndexingModel() -> String {
        let defaults = UserDefaults(suiteName: OpenRouterCredentialsManager.settingsSuiteName) ?? .standard
        let stored = defaults.string(forKey: OpenRouterCredentialsManager.indexingModelDefaultsKey)
        // Defensively reject the Settings UI's "custom" picker sentinel (and empty strings) —
        // it must never be sent to OpenRouter as a literal model slug. The Settings UI itself
        // is now fixed to never persist the sentinel, but this guard means a stale/corrupted
        // default can't silently burn through the daily budget on requests doomed to 400/404.
        guard let stored, !stored.isEmpty, stored != "custom" else {
            return OpenRouterCredentialsManager.defaultIndexingModel
        }
        return stored
    }

    // MARK: - Error Classification

    /// Rate limits, 5xx, and network-transport failures say nothing about whether the specific
    /// frames in this batch are processable — they're conditions of the API/network at that
    /// moment. Distinguishing them from genuine per-batch failures lets the caller retry without
    /// spending one of the frame's 3 retry attempts on bad luck.
    private static func isTransientError(_ error: NSError) -> Bool {
        if error.domain == "OpenRouterClient" {
            return error.code == 429 || (500...599).contains(error.code)
        }
        if error.domain == NSURLErrorDomain {
            let transientCodes: Set<Int> = [
                NSURLErrorTimedOut,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet,
                NSURLErrorDNSLookupFailed
            ]
            return transientCodes.contains(error.code)
        }
        return false
    }
}
