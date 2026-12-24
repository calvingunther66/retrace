import Foundation
import Vision
import CoreGraphics
import Shared

// MARK: - VisionOCR

/// Vision framework implementation of OCRProtocol
public final class VisionOCR: OCRProtocol, @unchecked Sendable {
    /// Recognition languages for OCR
    private let recognitionLanguages: [String]

    public init(recognitionLanguages: [String] = ["en-US"]) {
        self.recognitionLanguages = recognitionLanguages
    }

    public func recognizeText(
        imageData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: ProcessingConfig
    ) async throws -> [TextRegion] {
        try await recognizeText(
            imageData: imageData,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            config: config,
            extractInstrumentation: nil
        )
    }

    func recognizeText(
        imageData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: ProcessingConfig,
        extractInstrumentation: ProcessingExtractRequestInstrumentation?
    ) async throws -> [TextRegion] {
        let requestConfig = Self.fullFrameRecognitionRequestConfig()
        if let extractInstrumentation {
            await extractInstrumentation.prepareForOCR(reason: requestConfig.memoryReason)
        } else {
            await ProcessingExtractMemoryLedger.reconcileHandoffObservedResidualToCurrentFootprint(
                reason: requestConfig.memoryReason
            )
        }
        Self.resetRequestScopedTags(Self.fullFrameResetSpecs)
        let fullFrameBaselineSnapshot = await Self.synchronizedLedgerSnapshot()
        let fullFrameRecognition = try await recognizeTextWithEnvelope(
            imageData: imageData,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            config: config,
            requestConfig: requestConfig
        )
        let postFullFrameSnapshot = await Self.synchronizedLedgerSnapshot()
        let fullFramePayloadBytes = Self.estimatedTextRegionBufferBytes(fullFrameRecognition.regions)
        let blindResidualClaimBytes = max(0, fullFrameRecognition.blindResidualClaim?.bytes ?? 0)
        VisionOCRMemoryLedger.setObservedResidual(
            tag: "processing.ocr.fullFrameOCRResultRetention",
            function: "processing.ocr.full_frame",
            reason: "processing.ocr.vision_full_frame",
            bytes: fullFramePayloadBytes,
            kind: "full-frame-ocr-results",
            note: "estimated-results-payload",
            delay: 4,
            forceSummary: true
        )
        let fullFrameOCRCallResidualBytes = max(
            0,
            Self.measuredLedgerResidualBytes(
                before: fullFrameBaselineSnapshot,
                after: postFullFrameSnapshot,
                subtractingBytes: fullFramePayloadBytes
            ) - blindResidualClaimBytes
        )
        VisionOCRMemoryLedger.setObservedResidual(
            tag: "processing.ocr.fullFrameOCRCallResidual",
            function: "processing.ocr.full_frame",
            reason: "processing.ocr.vision_full_frame",
            bytes: fullFrameOCRCallResidualBytes,
            kind: "full-frame-ocr-call-residual",
            note: "observed-minus-results-payload-net-blind-residual",
            delay: 4,
            forceSummary: true
        )
        if let extractInstrumentation {
            await extractInstrumentation.finalizeFullFrameResiduals(
                reason: requestConfig.memoryReason,
                blindResidualClaimBytes: blindResidualClaimBytes,
                callResidualBytes: fullFrameOCRCallResidualBytes
            )
        } else {
            await ProcessingExtractRequestInstrumentation.reconcileFullFrameResiduals(
                reason: requestConfig.memoryReason,
                blindResidualClaimBytes: blindResidualClaimBytes,
                callResidualBytes: fullFrameOCRCallResidualBytes
            )
            Self.handoffCurrentFullFrameBlindResidualToExtract(reason: requestConfig.memoryReason)
            ProcessingExtractRequestInstrumentation.scheduleFullFrameBlindResidualClear(reason: requestConfig.memoryReason)
        }
        return fullFrameRecognition.regions
    }

    // MARK: - Live Screenshot OCR

    /// Perform OCR directly on a CGImage (for live screenshot use case)
    /// Uses the same .accurate pipeline as frame processing
    /// Returns TextRegions with **normalized coordinates** (0.0-1.0) for direct use with OCRNodeWithText
    ///
    /// The Vision call runs under `performWithWatchdog` (off the cooperative pool, bounded
    /// wait) so a hung request can no longer pin a pool thread forever. Live timeouts are
    /// logged and counted in `liveTimeoutGate`, not the shared pipeline breaker (see
    /// `LiveOCRTimeoutGate` for the reasoning); an already-open shared breaker still makes
    /// this fail fast.
    public func recognizeTextFromCGImage(_ cgImage: CGImage) async throws -> [TextRegion] {
        // Suspend on the shared warm-up gate first so a cold model compile (which can
        // exceed the watchdog) is not mistaken for a hang and no lease is held meanwhile.
        let warmUp = await Self.ensureAccurateModelWarm(
            languages: recognitionLanguages,
            usesLanguageCorrection: true
        )
        guard warmUp == .warm else {
            throw ProcessingError.ocrFailed(
                underlying: "OCR paused: the Vision accurate text model failed to warm up"
            )
        }

        // The lease spans the await below, so it cannot live inside an autoreleasepool closure.
        let memoryLease = VisionOCRMemoryLedger.begin(
            tag: "processing.ocr.liveScreenshotVisionRequest",
            function: "ui.live_screenshot_ocr",
            reason: "ui.live_screenshot_ocr",
            width: cgImage.width,
            height: cgImage.height,
            privateHeapTag: "processing.ocr.liveScreenshotPrivateHeap",
            privateHeapFunction: "ui.live_screenshot_ocr"
        )
        defer {
            VisionOCRMemoryLedger.end(lease: memoryLease, reason: "ui.live_screenshot_ocr")
        }

        // Shared single CGImage per tick: Vision reads the caller's image
        // directly (no BGRA/Data copy); scoped pools release transients promptly.
        let (textRequest, handler) = autoreleasepool { () -> (VNRecognizeTextRequest, VNImageRequestHandler) in
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let textRequest = VNRecognizeTextRequest()
            textRequest.recognitionLevel = .accurate
            textRequest.recognitionLanguages = recognitionLanguages
            textRequest.usesLanguageCorrection = true
            return (textRequest, handler)
        }

        let startedAt = Date()
        do {
            try await Self.performWithWatchdog(
                request: textRequest,
                handler: handler,
                timeoutSeconds: Self.ocrRequestTimeoutSeconds,
                liveGate: Self.liveTimeoutGate
            )
        } catch {
            Log.recordLatency(
                "processing.live_screenshot_ocr_failed_ms",
                valueMs: Date().timeIntervalSince(startedAt) * 1000,
                category: .processing
            )
            throw error
        }
        Log.recordLatency(
            "processing.live_screenshot_ocr_ms",
            valueMs: Date().timeIntervalSince(startedAt) * 1000,
            category: .processing,
            warningThresholdMs: 2_000
        )

        return autoreleasepool {
            guard let observations = textRequest.results else {
                return []
            }

            return observations.compactMap { observation -> TextRegion? in
                guard observation.confidence >= 0.5 else { return nil }
                guard let topCandidate = observation.topCandidates(1).first else { return nil }
                let text = topCandidate.string
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

                let box = observation.boundingBox
                let flippedY = 1.0 - box.origin.y - box.height
                let normalizedBox = CGRect(
                    x: box.origin.x,
                    y: flippedY,
                    width: box.width,
                    height: box.height
                )

                return TextRegion(
                    frameID: FrameID(value: 0),
                    text: text,
                    bounds: normalizedBox,
                    confidence: Double(observation.confidence)
                )
            }
        }
    }

    // MARK: - Image Processing

    // MARK: - Region-Based OCR

    /// Region-based OCR - uses tiles for CHANGE DETECTION only, not for OCR bounding boxes
    /// Preserves paragraph-level bounding boxes from full-frame OCR
    /// Only re-OCRs regions that touch changed tiles
    ///
    /// - Parameters:
    ///   - frame: Current frame to process
    ///   - previousFrame: Previous frame for change detection (nil = full OCR)
    ///   - cache: Full-frame OCR cache for storing/retrieving results
    ///   - config: Processing configuration
    /// - Returns: RegionOCRResult with merged regions and statistics
    public func recognizeTextRegionBased(
        frame: CapturedFrame,
        previousFrame: CapturedFrame?,
        cache: FullFrameOCRCache,
        config: ProcessingConfig
    ) async throws -> RegionOCRResult {
        try await recognizeTextRegionBased(
            frame: frame,
            previousFrame: previousFrame,
            cache: cache,
            config: config,
            extractInstrumentation: nil
        )
    }

    func recognizeTextRegionBased(
        frame: CapturedFrame,
        previousFrame: CapturedFrame?,
        cache: FullFrameOCRCache,
        config: ProcessingConfig,
        extractInstrumentation: ProcessingExtractRequestInstrumentation?
    ) async throws -> RegionOCRResult {
        let totalStartTime = Date()
        let regionReason = "processing.ocr.vision_region"
        if let extractInstrumentation {
            await extractInstrumentation.prepareForOCR(reason: regionReason)
        } else {
            await ProcessingExtractMemoryLedger.reconcileHandoffObservedResidualToCurrentFootprint(
                reason: regionReason
            )
        }
        Self.resetRequestScopedTags(Self.regionResetSpecs)

        // Check if cache is valid for this frame (resolution/app change invalidates)
        let cacheInvalidated = await cache.validateForFrame(
            width: frame.width,
            height: frame.height,
            appBundleID: frame.metadata.appBundleID
        )

        let tileConfig = TileGridConfig.default
        let changeDetector = TileChangeDetector(config: tileConfig)

        // Check if we have cached regions (must await before condition)
        let hasCached = await cache.hasCachedRegions()

        // If cache was invalidated or no previous frame, do full-frame OCR
        if cacheInvalidated || previousFrame == nil || !hasCached {
            let ocrStartTime = Date()

            // Do standard full-frame OCR (preserves paragraph-level bounding boxes)
            let regions = try await recognizeText(
                imageData: frame.imageData,
                width: frame.width,
                height: frame.height,
                bytesPerRow: frame.bytesPerRow,
                config: config,
                extractInstrumentation: extractInstrumentation
            )
            let ocrTime = Date().timeIntervalSince(ocrStartTime) * 1000

            // Create tile grid and store in cache for future change detection
            let allTiles = changeDetector.createTileGrid(frameWidth: frame.width, frameHeight: frame.height)
            await cache.setFullFrameResults(regions: regions, tileGrid: allTiles)

            return RegionOCRResult(
                regions: regions,
                stats: RegionOCRStats(
                    tilesOCRed: allTiles.count,
                    tilesCached: 0,
                    totalTiles: allTiles.count,
                    changeDetectionTimeMs: 0,
                    ocrTimeMs: ocrTime,
                    mergeTimeMs: 0
                )
            )
        }

        let regionResidualEpoch = await MemoryLedger.beginResidualEpoch(
            ownerFunction: "processing.ocr.region_reocr",
            candidateConcurrentFunctions: ["capture.screen_capture"]
        )
        defer {
            Task(priority: .utility) {
                await MemoryLedger.endResidualEpoch(regionResidualEpoch)
            }
        }
        let changeDetectionBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Detect changed tiles using original frame dimensions
        guard let changeResult = changeDetector.detectChanges(
            current: frame,
            previous: previousFrame!
        ) else {
            // Dimensions changed (shouldn't happen after validation, but handle gracefully)
            let regions = try await recognizeText(
                imageData: frame.imageData,
                width: frame.width,
                height: frame.height,
                bytesPerRow: frame.bytesPerRow,
                config: config,
                extractInstrumentation: extractInstrumentation
            )
            let allTiles = changeDetector.createTileGrid(frameWidth: frame.width, frameHeight: frame.height)
            await cache.setFullFrameResults(regions: regions, tileGrid: allTiles)
            return RegionOCRResult(
                regions: regions,
                stats: RegionOCRStats.fullFrame(
                    totalTiles: allTiles.count,
                    ocrTimeMs: Date().timeIntervalSince(totalStartTime) * 1000
                )
            )
        }

        // If nothing changed, return all cached results
        if changeResult.changedTiles.isEmpty {
            let cachedRegions = await cache.getCachedRegions()
            return RegionOCRResult(
                regions: cachedRegions,
                stats: RegionOCRStats(
                    tilesOCRed: 0,
                    tilesCached: changeResult.totalTiles,
                    totalTiles: changeResult.totalTiles,
                    changeDetectionTimeMs: changeResult.detectionTimeMs,
                    ocrTimeMs: 0,
                    mergeTimeMs: 0
                )
            )
        }

        let postChangeDetectionSnapshot = await Self.synchronizedLedgerSnapshot()
        Self.publishPhaseResidual(
            tag: "processing.ocr.regionChangeDetection",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            kind: "region-change-detection",
            note: "observed-plus-buffer",
            before: changeDetectionBaselineSnapshot,
            after: postChangeDetectionSnapshot,
            structuralBytes: Self.estimatedTileBufferBytes(changeResult.changedTiles) +
                Self.estimatedTileBufferBytes(changeResult.unchangedTiles)
        )
        let partitionBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Find which cached regions are affected by the changed tiles.
        let (affectedRegions, unaffectedRegions) = await cache.findAffectedRegions(changedTiles: changeResult.changedTiles)
        let postPartitionSnapshot = await Self.synchronizedLedgerSnapshot()
        Self.publishPhaseResidual(
            tag: "processing.ocr.regionCachePartition",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            kind: "region-cache-partition",
            note: "observed-plus-buffer",
            before: partitionBaselineSnapshot,
            after: postPartitionSnapshot,
            structuralBytes: Self.estimatedTextRegionBufferBytes(affectedRegions) +
                Self.estimatedTextRegionBufferBytes(unaffectedRegions)
        )
        let expansionBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Expand OCR coverage to whole tiles touched by affected regions.
        // This avoids a boundary case where a region intersects changed tiles by only a few pixels.
        let reOCRTtiles = expandReOCRTiles(
            changedTiles: changeResult.changedTiles,
            affectedRegions: affectedRegions,
            frameWidth: frame.width,
            frameHeight: frame.height,
            changeDetector: changeDetector
        )
        let reOCRBounds = calculateBoundingBox(for: reOCRTtiles)
        let postExpansionSnapshot = await Self.synchronizedLedgerSnapshot()
        Self.publishPhaseResidual(
            tag: "processing.ocr.regionTileExpansion",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            kind: "region-tile-expansion",
            note: "observed-plus-buffer",
            before: expansionBaselineSnapshot,
            after: postExpansionSnapshot,
            structuralBytes: Self.estimatedTileBufferBytes(reOCRTtiles)
        )
        let regionOCRBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Perform OCR only on the affected region using regionOfInterest
        let ocrStartTime = Date()
        let regionRecognition = try await recognizeTextInRegion(
            imageData: frame.imageData,
            width: frame.width,
            height: frame.height,
            bytesPerRow: frame.bytesPerRow,
            region: reOCRBounds,
            config: config,
            extractInstrumentation: extractInstrumentation
        )
        let newRegions = regionRecognition.regions
        let ocrTime = Date().timeIntervalSince(ocrStartTime) * 1000
        let postRegionOCRSnapshot = await Self.synchronizedLedgerSnapshot()
        let newRegionsPayloadBytes = Self.estimatedTextRegionBufferBytes(newRegions)
        let blindResidualClaimBytes = max(0, regionRecognition.blindResidualClaim?.bytes ?? 0)
        VisionOCRMemoryLedger.setObservedResidual(
            tag: "processing.ocr.regionOCRResultRetention",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            bytes: newRegionsPayloadBytes,
            kind: "region-ocr-results",
            note: "estimated-results-payload",
            delay: 4,
            forceSummary: true
        )
        VisionOCRMemoryLedger.setObservedResidual(
            tag: "processing.ocr.regionOCRCallResidual",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            bytes: max(
                0,
                Self.measuredLedgerResidualBytes(
                    before: regionOCRBaselineSnapshot,
                    after: postRegionOCRSnapshot,
                    subtractingBytes: newRegionsPayloadBytes
                ) - blindResidualClaimBytes
            ),
            kind: "region-ocr-call-residual",
            note: "observed-minus-results-payload-net-blind-residual",
            delay: 4,
            forceSummary: true
        )
        let mergeBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Merge unaffected cached regions with new OCR results
        // Key insight: if a new region overlaps with an unaffected cached region,
        // the cached region likely has the full paragraph text while the new one
        // only has a partial view. Keep the cached version in that case.
        let mergeStartTime = Date()

        // Filter out new regions that overlap significantly with unaffected cached regions
        let filteredNewRegions = newRegions.filter { newRegion in
            // Check if this new region overlaps with any unaffected cached region
            let overlapsWithCached = unaffectedRegions.contains { cachedRegion in
                boundsOverlapSignificantly(newRegion.bounds, cachedRegion.bounds)
            }
            // Keep the new region only if it doesn't overlap with cached
            return !overlapsWithCached
        }

        var mergedRegions = unaffectedRegions + filteredNewRegions

        // Sort by reading order: top-to-bottom, then left-to-right
        mergedRegions.sort { a, b in
            if abs(a.bounds.origin.y - b.bounds.origin.y) < 20 {
                return a.bounds.origin.x < b.bounds.origin.x
            }
            return a.bounds.origin.y < b.bounds.origin.y
        }
        let mergeTime = Date().timeIntervalSince(mergeStartTime) * 1000
        let postMergeSnapshot = await Self.synchronizedLedgerSnapshot()
        Self.publishPhaseResidual(
            tag: "processing.ocr.regionMergeScratch",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            kind: "region-merge-scratch",
            note: "observed-plus-buffer",
            before: mergeBaselineSnapshot,
            after: postMergeSnapshot,
            structuralBytes: Self.estimatedTextRegionBufferBytes(filteredNewRegions) +
                Self.estimatedTextRegionBufferBytes(mergedRegions)
        )
        let cacheRefreshBaselineSnapshot = await Self.synchronizedLedgerSnapshot()

        // Update cache with merged results
        let allTiles = changeDetector.createTileGrid(frameWidth: frame.width, frameHeight: frame.height)
        await cache.setFullFrameResults(regions: mergedRegions, tileGrid: allTiles)
        let postCacheRefreshSnapshot = await Self.synchronizedLedgerSnapshot()
        Self.publishPhaseResidual(
            tag: "processing.ocr.regionCacheRefresh",
            function: "processing.ocr.region_reocr",
            reason: regionReason,
            kind: "region-cache-refresh",
            note: "observed-plus-buffer",
            before: cacheRefreshBaselineSnapshot,
            after: postCacheRefreshSnapshot,
            structuralBytes: Self.estimatedTileBufferBytes(allTiles)
        )
        let postRegionReturnSnapshot = await Self.synchronizedLedgerSnapshot()
        let regionReturnResidualRequestBytes = Self.netNewUnattributedBytes(
            baselineSnapshot: changeDetectionBaselineSnapshot,
            currentSnapshot: postRegionReturnSnapshot
        )
        await MemoryLedger.flushPendingUpdates()
        let regionReturnResidualClaim = await MemoryLedger.claimCurrentUnattributed(
            epoch: regionResidualEpoch,
            requestedBytes: regionReturnResidualRequestBytes
        )
        let regionCallResidualBytes = VisionOCRMemoryLedger.currentTrackedBytes(tag: "processing.ocr.regionOCRCallResidual")
        if let extractInstrumentation {
            await extractInstrumentation.finalizeRegionResiduals(
                reason: regionReason,
                blindResidualBytes: blindResidualClaimBytes,
                regionReturnResidualClaim: regionReturnResidualClaim,
                callResidualBytes: regionCallResidualBytes,
                requestBaselineSnapshot: regionOCRBaselineSnapshot,
                requestPayloadBytes: newRegionsPayloadBytes,
                cacheBaselineSnapshot: cacheRefreshBaselineSnapshot
            )
        } else {
            Self.handoffRegionBlindResidualToExtract(
                reason: regionReason,
                blindResidualBytes: blindResidualClaimBytes,
                subtractingReturnResidualBytes: max(0, regionReturnResidualClaim.bytes)
            )
            switch regionReturnResidualClaim.target {
            case .owner:
                ProcessingExtractMemoryLedger.absorbRegionReturnResidualBytesIntoHandoff(
                    reason: regionReason,
                    regionReturnResidualBytes: max(0, regionReturnResidualClaim.bytes)
                )
                Self.clearRegionReturnResidualForHandoff(reason: regionReason)
            case .concurrent:
                Self.publishArbitedResidualClaim(
                    claim: regionReturnResidualClaim,
                    ownerTag: "processing.ocr.regionReturnResidual",
                    ownerFunction: "processing.ocr.region_reocr",
                    ownerKind: "region-return-residual",
                    ownerNote: "epoch-arbited-current-unattributed-after-cache-refresh",
                    delay: Self.blindResidualHoldSeconds,
                    reason: regionReason
                )
            case .none:
                break
            }
            await ProcessingExtractRequestInstrumentation.reconcileRegionResiduals(
                reason: regionReason,
                blindResidualClaimBytes: blindResidualClaimBytes,
                returnResidualClaimBytes: max(0, regionReturnResidualClaim.bytes),
                callResidualBytes: regionCallResidualBytes
            )
            ProcessingExtractRequestInstrumentation.scheduleRegionSettledReconciliation(
                reason: regionReason,
                blindResidualClaimBytes: blindResidualClaimBytes,
                returnResidualClaimBytes: max(0, regionReturnResidualClaim.bytes),
                callResidualBytes: regionCallResidualBytes
            )
            ProcessingExtractRequestInstrumentation.scheduleRegionTailResidual(
                reason: regionReason,
                requestBaselineSnapshot: regionOCRBaselineSnapshot,
                requestPayloadBytes: newRegionsPayloadBytes,
                cacheBaselineSnapshot: cacheRefreshBaselineSnapshot
            )
        }
        let tilesOCRed = min(changeResult.totalTiles, reOCRTtiles.count)
        let tilesCached = max(0, changeResult.totalTiles - tilesOCRed)

        return RegionOCRResult(
            regions: mergedRegions,
            stats: RegionOCRStats(
                tilesOCRed: tilesOCRed,
                tilesCached: tilesCached,
                totalTiles: changeResult.totalTiles,
                changeDetectionTimeMs: changeResult.detectionTimeMs,
                ocrTimeMs: ocrTime,
                mergeTimeMs: mergeTime
            )
        )
    }

    /// Perform OCR on a specific region of the frame using regionOfInterest
    /// Returns TextRegions with bounds in full frame coordinates
    private func recognizeTextInRegion(
        imageData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        region: CGRect,
        config: ProcessingConfig,
        extractInstrumentation: ProcessingExtractRequestInstrumentation?
    ) async throws -> EnvelopeRecognitionOutput {
        // If region covers the full frame, use standard OCR
        if region.minX <= 0 && region.minY <= 0 &&
           region.maxX >= CGFloat(width) && region.maxY >= CGFloat(height) {
            return EnvelopeRecognitionOutput(
                regions: try await recognizeText(
                    imageData: imageData,
                    width: width,
                    height: height,
                    bytesPerRow: bytesPerRow,
                    config: config,
                    extractInstrumentation: extractInstrumentation
                ),
                blindResidualClaim: nil
            )
        }

        // Convert pixel region to normalized coordinates for Vision
        // Vision uses bottom-left origin (y=0 at bottom)
        let normalizedX = region.minX / CGFloat(width)
        let normalizedWidth = region.width / CGFloat(width)
        let normalizedHeight = region.height / CGFloat(height)
        // Flip Y: our y=0 at top, Vision y=0 at bottom
        let normalizedY = 1.0 - (region.maxY / CGFloat(height))

        let normalizedRegion = CGRect(
            x: normalizedX,
            y: normalizedY,
            width: normalizedWidth,
            height: normalizedHeight
        )
        let requestConfig = Self.regionRecognitionRequestConfig(
            regionOfInterest: normalizedRegion,
            usesLanguageCorrection: config.ocrAccuracyLevel == .accurate
        )

        return try await recognizeTextWithEnvelope(
            imageData: imageData,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow,
            config: config,
            requestConfig: requestConfig
        )
    }

    private func recognizeTextWithEnvelope(
        imageData: Data,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        config: ProcessingConfig,
        requestConfig: RecognitionRequestConfig
    ) async throws -> EnvelopeRecognitionOutput {
        let residualEpoch = await MemoryLedger.beginResidualEpoch(
            ownerFunction: requestConfig.memoryFunction,
            candidateConcurrentFunctions: ["capture.screen_capture"]
        )

        do {
            let envelopeBaselineSnapshot = await Self.synchronizedLedgerSnapshot()
            // Single CGImage per tick: bridged once here, released immediately
            // after performRecognition returns (scoped autoreleasepool).
            guard let cgImage = autoreleasepool(invoking: {
                createCGImage(from: imageData, width: width, height: height, bytesPerRow: bytesPerRow)
            }) else {
                throw ProcessingError.imageConversionFailed
            }
            // NOTE: `cgImage` is last used by performRecognition below, so ARC
            // releases it immediately after that call (before the ledger-tail
            // snapshots); do not capture it past that point.

            let postImageBridgeSnapshot = await Self.synchronizedLedgerSnapshot()
            let imageBridgeBytes = Self.measuredLedgerResidualBytes(
                before: envelopeBaselineSnapshot,
                after: postImageBridgeSnapshot
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.envelopeImageBridgeTag,
                function: requestConfig.envelopeImageBridgeFunction,
                reason: requestConfig.memoryReason,
                bytes: imageBridgeBytes,
                kind: "cgimage-bridge",
                note: "observed-footprint-delta",
                delay: requestConfig.phaseResidualDuration
            )

            let recognitionOutput = try await performRecognition(
                on: cgImage,
                outputWidth: width,
                outputHeight: height,
                config: config,
                requestConfig: requestConfig
            )

            let postEnvelopeSnapshot = await Self.synchronizedLedgerSnapshot()
            let blindResidualRequestBytes = Self.netNewUnattributedBytes(
                baselineSnapshot: envelopeBaselineSnapshot,
                currentSnapshot: postEnvelopeSnapshot
            )
            await MemoryLedger.flushPendingUpdates()
            let blindResidualClaim = await MemoryLedger.claimCurrentUnattributed(
                epoch: residualEpoch,
                requestedBytes: blindResidualRequestBytes
            )
            Self.publishBlindResidualClaim(
                claim: blindResidualClaim,
                ownerTag: requestConfig.envelopeResidualTag,
                ownerFunction: requestConfig.envelopeResidualFunction,
                reason: requestConfig.memoryReason
            )

            await MemoryLedger.endResidualEpoch(residualEpoch)
            return EnvelopeRecognitionOutput(
                regions: recognitionOutput.regions,
                blindResidualClaim: blindResidualClaim.bytes > 0 ? blindResidualClaim : nil
            )
        } catch {
            await MemoryLedger.endResidualEpoch(residualEpoch)
            throw error
        }
    }

    /// Hard ceiling on a single Vision text-recognition call. Vision's internal
    /// detector queue occasionally wedges on a semaphore and never returns
    /// (observed in production: `VNCRImageReaderDetector` blocked indefinitely
    /// inside the private TextRecognition framework). Without a bound, the
    /// worker that issued the call is lost forever, and because Vision serializes
    /// concurrent requests through a shared capacity-limited queue, each such
    /// loss eventually blocks every other OCR worker behind it too. 20s is
    /// ~40x the <500ms performance target, so it only fires on a genuine hang.
    private static let ocrRequestTimeoutSeconds: TimeInterval = 20

    /// Trips after 2 *consecutive* watchdog timeouts, bounding the worst-case
    /// thread/memory leak from a wedged Vision internal queue to 2 abandoned
    /// threads (per trip) instead of one per OCR attempt forever. See
    /// OCRCircuitBreaker's doc comment for the full incident this addresses
    /// (confirmed in production via `sample`: dozens of `processing.ocr.vision_watchdog`
    /// threads permanently blocked inside `VNControlledCapacityTasksQueue`).
    static let circuitBreaker = OCRCircuitBreaker(threshold: 2)

    /// Isolated timeout accounting for live-screenshot OCR. See `LiveOCRTimeoutGate`.
    static let liveTimeoutGate = LiveOCRTimeoutGate()

    /// Whether Vision OCR is currently refusing new calls after repeated hangs.
    /// Exposed so callers (FrameProcessingQueue, UI) can check cheaply without
    /// provoking another failed attempt.
    public static var isPermanentlyDegraded: Bool {
        circuitBreaker.isOpen
    }

    /// Consecutive timeout count so far (for diagnostics/UI).
    public static var consecutiveTimeoutCount: Int {
        circuitBreaker.consecutiveTimeoutCount
    }

    /// User-initiated recovery hook for the "Restart OCR" UI action: clears the
    /// breaker so the next call is allowed to try Vision again. Does NOT and
    /// cannot unwedge Vision's own internal queue if it's genuinely stuck —
    /// that's process-global framework state outside this app's control. If
    /// the wedge is still there, the next call(s) will simply re-trip the
    /// breaker within one more timeout cycle; the caller should treat that as
    /// a signal that a full app relaunch is required.
    public static func resetCircuitBreaker() {
        circuitBreaker.reset()
        liveTimeoutGate.reset()
        // A wedged or restarted Vision may need to recompile its model, so let the next
        // request run a fresh (bounded, single-flight) warm-up instead of the 20s watchdog.
        accurateWarmUp.reset()
        Log.info("[VisionOCR] Circuit breaker reset by user-initiated OCR restart", category: .processing)
    }

    /// Runs `handler.perform([request])` off the calling (Swift concurrency
    /// cooperative pool) thread and bounds how long the caller waits for it.
    /// On timeout, `request.cancel()` is issued (Vision's supported mechanism
    /// for aborting in-flight work) and the caller is freed immediately so the
    /// worker can move on; the abandoned call keeps running to completion on
    /// its own dedicated queue rather than continuing to occupy a cooperative
    /// pool thread other async work across the app depends on.
    ///
    /// IMPORTANT: `request.cancel()` does not unblock a thread already stuck
    /// inside Vision's internal `VNControlledCapacityTasksQueue` -- it only
    /// stops the caller from waiting on it. Each timeout is a real, permanent
    /// leak of one thread plus its retained image buffer. circuitBreaker
    /// exists specifically to bound how many times that can happen.
    ///
    /// `liveGate` selects live-screenshot accounting: timeouts/successes are recorded in
    /// that gate instead of the shared breaker (which still fails the call fast when open).
    private static func performWithWatchdog(
        request: VNRecognizeTextRequest,
        handler: VNImageRequestHandler,
        timeoutSeconds: TimeInterval,
        liveGate: LiveOCRTimeoutGate? = nil
    ) async throws {
        guard !circuitBreaker.isOpen else {
            throw ProcessingError.ocrFailed(
                underlying: "OCR circuit breaker open: Vision text recognition repeatedly hung or "
                    + "failed and appears wedged in this process. OCR is paused; use Restart OCR, "
                    + "or relaunch the app if that doesn't clear it."
            )
        }

        if let liveGate, !liveGate.allowsAttempt() {
            throw ProcessingError.ocrFailed(
                underlying: "Live OCR is temporarily paused after repeated timeouts; "
                    + "it will retry automatically in a few minutes, or use Restart OCR."
            )
        }

        // A cold `.accurate` model compile (new binary / purged model cache) takes longer
        // than the watchdog below and would be misread as a wedge, so the first request in
        // the process absorbs it through the single-flight warm-up gate instead. Other
        // workers suspend here rather than each starting (and abandoning) their own compile.
        if request.recognitionLevel == .accurate {
            let warmUp = await ensureAccurateModelWarm(
                languages: request.recognitionLanguages,
                usesLanguageCorrection: request.usesLanguageCorrection
            )
            if warmUp == .failed || circuitBreaker.isOpen {
                throw ProcessingError.ocrFailed(
                    underlying: "OCR paused: the Vision accurate text model failed to warm up "
                        + "and appears wedged. Use Restart OCR to retry."
                )
            }
        }

        // The actual Vision call runs on this dedicated (non-cooperative-pool) serial
        // queue, exactly as before. The timeout, however, must NOT be scheduled on
        // this same queue: if `handler.perform` wedges, it occupies the queue's one
        // worker forever, so a same-queue `asyncAfter` timeout would never even be
        // dequeued -- turning a bounded 20s wait into an unbounded hang. Scheduling
        // it on the global queue instead keeps it firing independently of whether
        // `watchdogQueue` is wedged.
        let watchdogQueue = DispatchQueue(label: "processing.ocr.vision_watchdog", qos: .utility)
        let resumeGuard = WatchdogResumeGuard()

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let timeoutWorkItem = DispatchWorkItem {
                resumeGuard.fireOnce {
                    request.cancel()
                    if let liveGate {
                        // Live-screenshot timeout: bounded by its own gate; the shared
                        // pipeline breaker is intentionally left alone.
                        let justTripped = liveGate.recordTimeout()
                        Log.warning(
                            "[VisionOCR] Live screenshot OCR exceeded \(Int(timeoutSeconds))s and was cancelled"
                                + (justTripped ? "; live OCR paused for \(Int(liveGate.cooldown))s" : ""),
                            category: .processing
                        )
                    } else {
                        let justTripped = circuitBreaker.recordTimeout()
                        if justTripped {
                            Log.error(
                                "[VisionOCR] Circuit breaker OPEN after \(circuitBreaker.threshold) consecutive "
                                    + "\(Int(timeoutSeconds))s timeouts -- Vision text recognition appears wedged. "
                                    + "OCR is paused until the breaker is reset (Restart OCR or automatic "
                                    + "recovery once pressure is nominal) or the app is relaunched, to stop "
                                    + "leaking threads/memory.",
                                category: .processing
                            )
                        } else {
                            Log.warning(
                                "[VisionOCR] Request exceeded \(Int(timeoutSeconds))s and was cancelled "
                                    + "(consecutive timeout \(circuitBreaker.consecutiveTimeoutCount)/\(circuitBreaker.threshold)); "
                                    + "frame will be retried",
                                category: .processing
                            )
                        }
                    }
                    continuation.resume(throwing: ProcessingError.ocrFailed(
                        underlying: "Vision OCR request timed out after \(Int(timeoutSeconds))s and was cancelled"
                    ))
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWorkItem)

            watchdogQueue.async {
                do {
                    try autoreleasepool {
                        try handler.perform([request])
                    }
                    // Drop the pending timeout immediately on success so it doesn't
                    // keep `request` retained (and fire uselessly) for the rest of
                    // `timeoutSeconds` after every normal, fast OCR call.
                    timeoutWorkItem.cancel()
                    resumeGuard.fireOnce {
                        if let liveGate { liveGate.recordSuccess() } else { circuitBreaker.recordSuccess() }
                        continuation.resume()
                    }
                } catch {
                    timeoutWorkItem.cancel()
                    resumeGuard.fireOnce {
                        if let liveGate {
                            liveGate.recordSuccess()
                        } else if circuitBreaker.recordError() {
                            Log.error(
                                "[VisionOCR] Circuit breaker OPEN after \(circuitBreaker.errorThreshold) consecutive errors "
                                    + "-- Vision text recognition appears stuck in this process. OCR is paused and frames "
                                    + "wait until the breaker is reset or the app is relaunched. Last error: \(error.localizedDescription)",
                                category: .processing
                            )
                        }
                        continuation.resume(throwing: ProcessingError.ocrFailed(underlying: error.localizedDescription))
                    }
                }
            }
        }
    }

    /// Lock-guarded single-fire gate ensuring only the watchdog's completion or its
    /// timeout -- whichever happens first -- resumes the continuation, never both.
    final class WatchdogResumeGuard {
        private let lock = NSLock()
        private var hasFired = false

        func fireOnce(_ action: () -> Void) {
            lock.lock()
            let alreadyFired = hasFired
            hasFired = true
            lock.unlock()
            guard !alreadyFired else { return }
            action()
        }
    }

    private func performRecognition(
        on image: CGImage,
        outputWidth: Int,
        outputHeight: Int,
        config: ProcessingConfig,
        requestConfig: RecognitionRequestConfig
    ) async throws -> VisionRecognitionOutput {
        var retainedAdjustmentBytes: Int64 = 0
        var retainedMeasurementOverride: (bytes: Int64, note: String)?
        let memoryLease = VisionOCRMemoryLedger.begin(
            tag: requestConfig.memoryTag,
            function: requestConfig.memoryFunction,
            reason: requestConfig.memoryReason,
            width: outputWidth,
            height: outputHeight,
            privateHeapTag: requestConfig.privateHeapTag,
            privateHeapFunction: requestConfig.privateHeapFunction,
            retainedHeapTag: requestConfig.retainedHeapTag,
            retainedHeapFunction: requestConfig.retainedHeapFunction,
            retainedHeapDuration: requestConfig.retainedHeapDuration
        )
        defer {
            VisionOCRMemoryLedger.end(
                lease: memoryLease,
                reason: requestConfig.memoryReason,
                retainedAdjustmentBytes: retainedAdjustmentBytes,
                retainedMeasurementOverride: retainedMeasurementOverride
            )
        }

        // Split into two autoreleasepool scopes (setup, then results-processing)
        // straddling the `await` below: `autoreleasepool(invoking:)` only accepts a
        // synchronous closure, so it cannot wrap a suspension point directly.
        let (request, handler, performBaselineFootprintBytes, setupResidualBytes) = autoreleasepool {
            () -> (VNRecognizeTextRequest, VNImageRequestHandler, UInt64?, Int64) in
            let setupBaselineFootprintBytes = VisionOCRMemoryLedger.currentFootprintBytes()
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = Self.recognitionLevel(for: config)
            request.recognitionLanguages = recognitionLanguages
            request.usesLanguageCorrection = requestConfig.usesLanguageCorrection
            request.preferBackgroundProcessing = config.preferBackgroundProcessing
            request.regionOfInterest = requestConfig.regionOfInterest ?? CGRect(x: 0, y: 0, width: 1, height: 1)

            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            let postSetupFootprintBytes = VisionOCRMemoryLedger.currentFootprintBytes()
            let setupResidualBytes = VisionOCRMemoryLedger.measuredPhaseResidualBytes(
                baselineFootprintBytes: setupBaselineFootprintBytes ?? memoryLease?.baselineFootprintBytes,
                currentFootprintBytes: postSetupFootprintBytes
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.setupResidualTag,
                function: requestConfig.setupResidualFunction,
                reason: requestConfig.memoryReason,
                bytes: setupResidualBytes,
                kind: "vision-request-setup",
                note: "observed-footprint-delta",
                delay: requestConfig.phaseResidualDuration
            )

            return (request, handler, postSetupFootprintBytes, setupResidualBytes)
        }

        try await Self.performWithWatchdog(
            request: request,
            handler: handler,
            timeoutSeconds: Self.ocrRequestTimeoutSeconds
        )

        return try autoreleasepool {
            let postPerformFootprintBytes = VisionOCRMemoryLedger.currentFootprintBytes()
            let observations = request.results ?? []
            let postObservationBridgeFootprintBytes = VisionOCRMemoryLedger.currentFootprintBytes()
            let observationBridgeBytes = VisionOCRMemoryLedger.measuredPhaseResidualBytes(
                baselineFootprintBytes: postPerformFootprintBytes,
                currentFootprintBytes: postObservationBridgeFootprintBytes
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.observationBridgeTag,
                function: requestConfig.observationBridgeFunction,
                reason: requestConfig.memoryReason,
                bytes: observationBridgeBytes,
                kind: "vision-observation-bridge",
                note: "observed-footprint-delta",
                delay: requestConfig.phaseResidualDuration
            )
            let runtimeResidualBytes = VisionOCRMemoryLedger.measuredPhaseResidualBytes(
                baselineFootprintBytes: performBaselineFootprintBytes ?? memoryLease?.baselineFootprintBytes,
                currentFootprintBytes: postPerformFootprintBytes,
                subtractingBytes: (memoryLease?.requestBytes ?? 0) + (memoryLease?.privateHeapBytes ?? 0)
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.runtimeResidualTag,
                function: requestConfig.runtimeResidualFunction,
                reason: requestConfig.memoryReason,
                bytes: runtimeResidualBytes,
                kind: "vision-runtime-residual",
                note: "observed-footprint-delta",
                delay: requestConfig.phaseResidualDuration
            )

            var regions: [TextRegion] = []
            regions.reserveCapacity(observations.count)
            var retainedUTF16Units = 0
            var retainedObservationCount = 0

            for observation in observations {
                guard observation.confidence >= config.minimumConfidence else { continue }
                guard let topCandidate = observation.topCandidates(1).first else { continue }
                let text = topCandidate.string
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                retainedObservationCount += 1
                retainedUTF16Units += text.utf16.count

                let roiBox = observation.boundingBox

                let fullImageX: CGFloat
                let fullImageY: CGFloat
                let fullImageWidth: CGFloat
                let fullImageHeight: CGFloat

                if let regionOfInterest = requestConfig.regionOfInterest {
                    fullImageX = regionOfInterest.origin.x + (roiBox.origin.x * regionOfInterest.width)
                    fullImageY = regionOfInterest.origin.y + (roiBox.origin.y * regionOfInterest.height)
                    fullImageWidth = roiBox.width * regionOfInterest.width
                    fullImageHeight = roiBox.height * regionOfInterest.height
                } else {
                    fullImageX = roiBox.origin.x
                    fullImageY = roiBox.origin.y
                    fullImageWidth = roiBox.width
                    fullImageHeight = roiBox.height
                }

                let flippedY = 1.0 - fullImageY - fullImageHeight
                let pixelBounds = CGRect(
                    x: fullImageX * CGFloat(outputWidth),
                    y: flippedY * CGFloat(outputHeight),
                    width: fullImageWidth * CGFloat(outputWidth),
                    height: fullImageHeight * CGFloat(outputHeight)
                )

                regions.append(TextRegion(
                    frameID: FrameID(value: 0),
                    text: text,
                    bounds: pixelBounds,
                    confidence: Double(observation.confidence)
                ))
            }

            let resultsGraphBytes = VisionOCRMemoryLedger.estimatedResultsGraphBytes(
                observationCount: retainedObservationCount,
                retainedUTF16Units: retainedUTF16Units,
                regionCount: regions.count
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.resultsGraphTag,
                function: requestConfig.resultsGraphFunction,
                reason: requestConfig.memoryReason,
                bytes: resultsGraphBytes,
                kind: "ocr-results-graph",
                note: "estimated-results",
                delay: requestConfig.phaseResidualDuration
            )

            let postMaterializationFootprintBytes = VisionOCRMemoryLedger.currentFootprintBytes()
            let materializationResidualBytes = VisionOCRMemoryLedger.measuredPhaseResidualBytes(
                baselineFootprintBytes: postObservationBridgeFootprintBytes ?? postPerformFootprintBytes,
                currentFootprintBytes: postMaterializationFootprintBytes,
                subtractingBytes: resultsGraphBytes
            )
            VisionOCRMemoryLedger.setObservedResidual(
                tag: requestConfig.materializationResidualTag,
                function: requestConfig.materializationResidualFunction,
                reason: requestConfig.memoryReason,
                bytes: materializationResidualBytes,
                kind: "ocr-materialization-residual",
                note: "observed-footprint-delta",
                delay: requestConfig.phaseResidualDuration
            )
            retainedAdjustmentBytes =
                setupResidualBytes +
                runtimeResidualBytes +
                observationBridgeBytes +
                resultsGraphBytes +
                materializationResidualBytes

            retainedMeasurementOverride = VisionOCRMemoryLedger.retainedMeasurement(
                lease: memoryLease,
                subtractingBytes: retainedAdjustmentBytes
            )

            let totalAttributedBytes =
                (memoryLease?.requestBytes ?? 0) +
                (memoryLease?.privateHeapBytes ?? 0) +
                setupResidualBytes +
                runtimeResidualBytes +
                observationBridgeBytes +
                resultsGraphBytes +
                materializationResidualBytes +
                (retainedMeasurementOverride?.bytes ?? 0)

            return VisionRecognitionOutput(
                regions: regions,
                attributedBytes: totalAttributedBytes
            )
        }
    }
}
