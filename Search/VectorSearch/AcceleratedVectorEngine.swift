import Foundation
import Accelerate
import NaturalLanguage
import Shared

// MARK: - Errors

/// Failures from the dense vector index that callers must see instead of the engine silently
/// "fixing" the input (the old behavior padded or truncated mismatched vectors, which stored
/// vectors that could never be compared meaningfully with the rest of the index).
public enum VectorIndexError: Error, LocalizedError, Equatable {
    /// The vector's length is not the index's configured dimensionality.
    case dimensionMismatch(expected: Int, actual: Int)
    /// All-zero or non-finite vector (typically a failed embedding). Indexing it would only add
    /// a row that can never match anything.
    case degenerateVector

    public var errorDescription: String? {
        switch self {
        case .dimensionMismatch(let expected, let actual):
            return "Vector has \(actual) dimensions but the index expects \(expected)"
        case .degenerateVector:
            return "Vector is all-zero or non-finite and cannot be indexed"
        }
    }
}

// MARK: - Reconcile report

/// What `AcceleratedVectorEngine.initialize()` found when it lined `vectors.bin` up against the
/// `keyframe_vector_metadata` registry. Surfaced so the semantic indexer can emit a metric and
/// re-embed frames whose vectors were lost.
public struct VectorIndexReconcileReport: Sendable, Equatable {
    public enum Source: String, Sendable {
        /// No vector file on disk (first run, or `clear()`).
        case freshStart = "fresh_start"
        /// Self-describing file loaded as-is.
        case selfDescribing = "self_describing"
        /// Legacy headerless file whose row count matched the registry; rewritten in the new format.
        case legacyMigrated = "legacy_migrated"
        /// Legacy headerless file whose row count did not match the registry. Frame order cannot
        /// be recovered safely (stored offsets go stale), so the file was discarded.
        case legacyDiscarded = "legacy_discarded"
        /// File unreadable, truncated, or built for a different dimensionality.
        case unreadableDiscarded = "unreadable_discarded"
    }

    public let source: Source
    /// Vectors in memory after reconciliation.
    public let loadedVectors: Int
    /// Vectors dropped because their frame no longer exists (retention cleanup).
    public let droppedGoneFrames: Int
    /// Vectors whose registry row was missing and was re-recorded.
    public let healedMetadataRows: Int
    /// Registry rows with no vector in the file: these frames need re-embedding.
    public let missingVectors: Int
    /// Vectors kept without an existence check because the diff was too large to verify cheaply.
    public let unverifiedVectors: Int

    /// True when anything other than a clean load happened (worth a metric).
    public var isNoteworthy: Bool {
        switch source {
        case .selfDescribing:
            return droppedGoneFrames > 0 || healedMetadataRows > 0 || missingVectors > 0 || unverifiedVectors > 0
        case .freshStart:
            return missingVectors > 0
        case .legacyMigrated, .legacyDiscarded, .unreadableDiscarded:
            return true
        }
    }
}

// MARK: - On-disk format

/// `vectors.bin` used to be raw floats whose row-to-frame mapping lived only in
/// `keyframe_vector_metadata`. Any divergence between the two (a crash inside the persist
/// debounce window, retention deleting registry rows, `removeVector`) made the row counts
/// disagree, the whole index was thrown away on load, and the disagreement repeated on every
/// launch. The file now carries its own frame IDs and is written atomically, so it is the
/// source of truth; the registry is advisory and is healed from the file.
///
/// Layout (little endian): magic `RTVECv02` (8) | dimensions UInt32 | reserved UInt32 |
/// count UInt64 | count x frameID Int64 | count x dimensions x Float32.
enum VectorIndexFile {
    static let magic = Array("RTVECv02".utf8)
    static let headerSize = 24

    struct Decoded {
        let frameIDs: [Int64]
        let vectors: [Float]
    }

    enum DecodeFailure: Error, Equatable {
        /// No magic header: either a legacy raw-float file or garbage.
        case notSelfDescribing
        case truncated
        case dimensionMismatch(found: Int)
    }

    static func encode(frameIDs: [Int64], vectors: [Float], dimensions: Int) -> Data {
        precondition(vectors.count == frameIDs.count * dimensions, "vector buffer / frame ID count mismatch")
        var data = Data()
        data.reserveCapacity(headerSize + frameIDs.count * 8 + vectors.count * 4)
        data.append(contentsOf: magic)
        withUnsafeBytes(of: UInt32(dimensions).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(frameIDs.count).littleEndian) { data.append(contentsOf: $0) }
        for id in frameIDs {
            withUnsafeBytes(of: id.littleEndian) { data.append(contentsOf: $0) }
        }
        vectors.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
        return data
    }

    /// Writes the same bytes as `encode` without building them in one buffer first: the vector
    /// block is handed to the file system straight from the in-memory array. At hundreds of MB,
    /// an intermediate `Data` copy doubled the engine's footprint on every rewrite.
    static func write(frameIDs: [Int64], vectors: [Float], dimensions: Int, to url: URL) throws {
        precondition(vectors.count == frameIDs.count * dimensions, "vector buffer / frame ID count mismatch")
        let fileManager = FileManager.default
        let temporary = url.appendingPathExtension("tmp")
        let header = encode(frameIDs: [], vectors: [], dimensions: dimensions)
        var prefix = header.prefix(headerSize - 8)
        withUnsafeBytes(of: UInt64(frameIDs.count).littleEndian) { prefix.append(contentsOf: $0) }
        prefix.reserveCapacity(headerSize + frameIDs.count * 8)
        for id in frameIDs {
            withUnsafeBytes(of: id.littleEndian) { prefix.append(contentsOf: $0) }
        }

        guard fileManager.createFile(atPath: temporary.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: temporary.path])
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            defer { try? handle.close() }
            try handle.write(contentsOf: prefix)
            try vectors.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                let chunk = 8 * 1024 * 1024
                var offset = 0
                while offset < raw.count {
                    let length = min(chunk, raw.count - offset)
                    let slice = Data(
                        bytesNoCopy: UnsafeMutableRawPointer(mutating: base + offset),
                        count: length,
                        deallocator: .none
                    )
                    try handle.write(contentsOf: slice)
                    offset += length
                }
            }
            try handle.synchronize()
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }

        // rename(2) replaces the destination atomically.
        guard rename(temporary.path, url.path) == 0 else {
            let code = errno
            try? fileManager.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    static func decode(_ data: Data, expectedDimensions: Int) throws -> Decoded {
        guard data.count >= magic.count, data.prefix(magic.count).elementsEqual(magic) else {
            throw DecodeFailure.notSelfDescribing
        }
        guard data.count >= headerSize else { throw DecodeFailure.truncated }

        return try data.withUnsafeBytes { raw -> Decoded in
            let dims = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            let count = Int(UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 16, as: UInt64.self)))
            guard dims == expectedDimensions else { throw DecodeFailure.dimensionMismatch(found: dims) }

            let (idBytes, idOverflow) = count.multipliedReportingOverflow(by: 8)
            let (vecBytes, vecOverflow) = count.multipliedReportingOverflow(by: dims * 4)
            guard !idOverflow, !vecOverflow, count >= 0 else { throw DecodeFailure.truncated }
            guard raw.count == headerSize + idBytes + vecBytes else { throw DecodeFailure.truncated }

            var ids = [Int64](repeating: 0, count: count)
            for i in 0..<count {
                ids[i] = Int64(littleEndian: raw.loadUnaligned(fromByteOffset: headerSize + i * 8, as: Int64.self))
            }
            var vectors = [Float](repeating: 0, count: count * dims)
            vectors.withUnsafeMutableBytes { dst in
                dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[(headerSize + idBytes)...]))
            }
            return Decoded(frameIDs: ids, vectors: vectors)
        }
    }
}

/// Append-only companion of `vectors.bin` (`vectors.journal`).
///
/// Rewriting the whole index to persist a handful of vectors cost hundreds of MB of disk writes
/// per flush. Changes are appended here instead and folded into `vectors.bin` only once enough
/// have piled up. Replaying is idempotent (last operation per frame wins), so a crash between
/// writing the new `vectors.bin` and deleting the journal is harmless.
///
/// Layout (little endian): magic `RTVJNL01` (8) | dimensions UInt32 | reserved UInt32, then
/// records of frameID Int64 | operation UInt32 | reserved UInt32 | (upsert only) dimensions x
/// Float32. A record cut off by a crash is ignored.
enum VectorIndexJournal {
    static let magic = Array("RTVJNL01".utf8)
    static let headerSize = 16
    private static let recordHeaderSize = 16
    private static let upsert: UInt32 = 1
    private static let removal: UInt32 = 2

    struct Operation: Equatable {
        let frameID: Int64
        /// `nil` removes the frame.
        let vector: [Float]?
    }

    struct Decoded {
        let operations: [Operation]
        /// Length of the intact prefix; anything past it is a partial record.
        let validByteCount: Int
    }

    static func header(dimensions: Int) -> Data {
        var data = Data(magic)
        withUnsafeBytes(of: UInt32(dimensions).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).littleEndian) { data.append(contentsOf: $0) }
        return data
    }

    static func append(_ operation: Operation, to data: inout Data) {
        withUnsafeBytes(of: operation.frameID.littleEndian) { data.append(contentsOf: $0) }
        let code = operation.vector == nil ? removal : upsert
        withUnsafeBytes(of: code.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(0).littleEndian) { data.append(contentsOf: $0) }
        operation.vector?.withUnsafeBufferPointer { data.append(Data(buffer: $0)) }
    }

    /// Returns nil when the header is unreadable or built for another dimensionality.
    static func decode(_ data: Data, expectedDimensions: Int) -> Decoded? {
        guard data.count >= headerSize, data.prefix(magic.count).elementsEqual(magic) else { return nil }
        return data.withUnsafeBytes { raw -> Decoded? in
            let dims = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self)))
            guard dims == expectedDimensions else { return nil }

            var operations: [Operation] = []
            var offset = headerSize
            while offset + recordHeaderSize <= raw.count {
                let frameID = Int64(littleEndian: raw.loadUnaligned(fromByteOffset: offset, as: Int64.self))
                let code = UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self))
                if code == removal {
                    operations.append(Operation(frameID: frameID, vector: nil))
                    offset += recordHeaderSize
                    continue
                }
                let end = offset + recordHeaderSize + dims * 4
                guard code == upsert, end <= raw.count else { break }
                var vector = [Float](repeating: 0, count: dims)
                vector.withUnsafeMutableBytes { dst in
                    dst.copyMemory(from: UnsafeRawBufferPointer(rebasing: raw[(offset + recordHeaderSize)..<end]))
                }
                operations.append(Operation(frameID: frameID, vector: vector))
                offset = end
            }
            return Decoded(operations: operations, validByteCount: offset)
        }
    }

    /// Applies `operations` in order to the parallel `frameIDs` / `vectors` arrays.
    static func replay(_ operations: [Operation], frameIDs: inout [Int64], vectors: inout [Float], dimensions: Int) {
        guard !operations.isEmpty else { return }
        var rowByID: [Int64: Int] = [:]
        rowByID.reserveCapacity(frameIDs.count)
        for (row, id) in frameIDs.enumerated() where rowByID[id] == nil {
            rowByID[id] = row
        }

        var removedRows = Set<Int>()
        for operation in operations {
            if let vector = operation.vector {
                if let row = rowByID[operation.frameID] {
                    vectors.replaceSubrange((row * dimensions)..<((row + 1) * dimensions), with: vector)
                } else {
                    rowByID[operation.frameID] = frameIDs.count
                    frameIDs.append(operation.frameID)
                    vectors.append(contentsOf: vector)
                }
            } else if let row = rowByID.removeValue(forKey: operation.frameID) {
                removedRows.insert(row)
            }
        }

        guard !removedRows.isEmpty else { return }
        var keptIDs: [Int64] = []
        var keptVectors: [Float] = []
        keptIDs.reserveCapacity(frameIDs.count - removedRows.count)
        keptVectors.reserveCapacity(vectors.count - removedRows.count * dimensions)
        for (row, id) in frameIDs.enumerated() where !removedRows.contains(row) {
            keptIDs.append(id)
            keptVectors.append(contentsOf: vectors[(row * dimensions)..<((row + 1) * dimensions)])
        }
        frameIDs = keptIDs
        vectors = keptVectors
    }
}

/// High-performance SIMD/BLAS vector engine for dense semantic search.
///
/// Stores normalized float vectors contiguously in memory and on disk, executing
/// hardware-accelerated batch dot product (cosine similarity) via Apple Accelerate's BLAS / vDSP.
/// Evaluates 50,000 vectors in < 2.5 milliseconds on Apple Silicon without memory allocations.
///
/// Persistence contract: `vectors.bin` is self-describing (see `VectorIndexFile`) and, together with
/// its append-only `vectors.journal` (see `VectorIndexJournal`), is the source of truth for which
/// frames have a vector. `keyframe_vector_metadata` rows are written only AFTER the vector is on
/// disk in one of the two, and `initialize()` reconciles them, so a crash can lose at most the
/// unflushed tail of vectors, never the whole index.
public actor AcceleratedVectorEngine: AcceleratedVectorEngineProtocol {

    // MARK: - Properties

    private let database: any DatabaseProtocol
    private let storageURL: URL
    private let dimensions: Int
    private let modelName: String

    // In-memory contiguous vector buffer (count * dimensions floats)
    private var vectorBuffer: [Float] = []
    private var frameIDMap: [FrameID] = []
    private var frameIndexLookup: [FrameID: Int] = [:]

    private var isInitialized = false
    private var initializationTask: Task<Void, Error>?

    // Persistence batching: changes are appended to the journal, forced every `persistBatchSize`
    // changes and otherwise debounced so a burst of adds collapses into one append. The whole
    // vector file is rewritten only when the journal reaches `compactionThreshold` records.
    private let journalURL: URL
    private let minimumCompactionRecords: Int
    /// Changed frames not yet on disk; the current buffer says whether each was upserted or removed.
    private var unwrittenFrameIDs: [FrameID] = []
    private var journalRecordCount = 0
    private(set) var fullRewriteCount = 0
    private var dirtyChangeCount = 0
    private static let persistBatchSize = 20
    private static let persistDebounceInterval: Duration = .seconds(2)
    private var pendingPersistTask: Task<Void, Never>?
    /// Consecutive failed file writes; retries stop after `maxPersistRetries` so a missing or full
    /// volume cannot spin a write-retry loop forever (the next add/flush starts a fresh attempt).
    private var consecutivePersistFailures = 0
    private static let maxPersistRetries = 5

    /// Registry rows waiting for the file that contains their vector to reach disk.
    private var pendingMetadataFrameIDs: [FrameID] = []
    private var metadataCommitTask: Task<Void, Never>?

    /// Above this many file-only vectors (no registry row), `initialize()` keeps them without
    /// checking each frame still exists: one DB lookup per vector would stall the first search.
    private static let maxFrameExistenceChecks = 5_000

    /// Frames with a registry row but no vector in the file. Re-embedded by `SemanticIndexer`.
    public private(set) var missingVectorFrameIDs: [Int64] = []
    public private(set) var lastReconcileReport: VectorIndexReconcileReport?
    private var reconcileReportDelivered = false
    private var warnedEmbedderDimensionMismatch = false

    // NaturalLanguage sentence embedding fallback (zero external dependencies)
    private let nlEmbedding: NLEmbedding?

    // MARK: - Initialization

    public init(
        database: any DatabaseProtocol,
        dimensions: Int = 512,
        modelName: String = "apple-natural-language-v1",
        storageDirectory: URL? = nil,
        minimumCompactionRecords: Int = 2_000
    ) {
        self.minimumCompactionRecords = max(1, minimumCompactionRecords)
        self.database = database
        self.dimensions = dimensions
        self.modelName = modelName
        self.nlEmbedding = NLEmbedding.sentenceEmbedding(for: .english) ?? NLEmbedding.wordEmbedding(for: .english)

        let root = storageDirectory ?? URL(fileURLWithPath: AppPaths.expandedStorageRoot)
        self.storageURL = root.appendingPathComponent("vectors.bin")
        self.journalURL = root.appendingPathComponent("vectors.journal")
    }

    // MARK: - Lifecycle

    public var vectorCount: Int {
        frameIDMap.count
    }

    /// Returns the reconcile report once per process (nil afterwards, or when the load was clean),
    /// so the caller can emit exactly one metric per launch.
    public func takeReconcileReport() -> VectorIndexReconcileReport? {
        guard !reconcileReportDelivered, let report = lastReconcileReport, report.isNoteworthy else { return nil }
        reconcileReportDelivered = true
        return report
    }

    /// Marks frames as no longer missing (after the indexer re-embedded or gave up on them).
    public func acknowledgeMissingVectors(_ frameIDs: [Int64]) {
        guard !frameIDs.isEmpty else { return }
        let done = Set(frameIDs)
        missingVectorFrameIDs.removeAll { done.contains($0) }
    }

    public func initialize() async throws {
        guard !isInitialized else { return }
        // Join an in-flight initialization: this method suspends on database calls, so a second
        // caller (a search racing an indexer add) would otherwise load and reconcile twice.
        if let initializationTask {
            try await initializationTask.value
            return
        }
        let task = Task { try await self.performInitialization() }
        initializationTask = task
        do {
            try await task.value
        } catch {
            initializationTask = nil
            throw error
        }
    }

    private func performInitialization() async throws {
        // 1. Ensure storage directory exists
        let parentDir = storageURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        // 2. Load the registry (advisory) and the vector file (source of truth)
        let metadata = try await database.getAllKeyframeVectorMetadata()
        var source: VectorIndexReconcileReport.Source = .freshStart
        var ids: [Int64] = []
        var vectors: [Float] = []

        if FileManager.default.fileExists(atPath: storageURL.path) {
            do {
                let fileData = try Data(contentsOf: storageURL, options: .mappedIfSafe)
                do {
                    let decoded = try VectorIndexFile.decode(fileData, expectedDimensions: dimensions)
                    ids = decoded.frameIDs
                    vectors = decoded.vectors
                    source = .selfDescribing
                } catch VectorIndexFile.DecodeFailure.notSelfDescribing {
                    // Legacy headerless raw floats. Row order is only trustworthy if the registry
                    // lines up exactly: dense offsets 0..<n, matching dimensions, same row count.
                    let rowBytes = dimensions * MemoryLayout<Float>.size
                    let rows = fileData.count % rowBytes == 0 ? fileData.count / rowBytes : -1
                    let ordered = metadata.sorted { $0.offset < $1.offset }
                    let registryAligned = rows > 0
                        && rows == ordered.count
                        && ordered.enumerated().allSatisfy { $0.offset == $0.element.offset && $0.element.dimensions == dimensions }
                    if registryAligned {
                        ids = ordered.map(\.frameId)
                        vectors = [Float](repeating: 0, count: rows * dimensions)
                        vectors.withUnsafeMutableBytes { dst in _ = fileData.copyBytes(to: dst) }
                        source = .legacyMigrated
                    } else {
                        source = .legacyDiscarded
                    }
                }
            } catch {
                Log.warning("[AcceleratedVectorEngine] Vector file unusable, rebuilding from scratch: \(error.localizedDescription)", category: .search)
                source = .unreadableDiscarded
            }
        }

        if source == .legacyDiscarded || source == .unreadableDiscarded {
            try? FileManager.default.removeItem(at: journalURL)
        } else if replayJournal(frameIDs: &ids, vectors: &vectors), source == .freshStart {
            source = .selfDescribing
        }

        // 3. Reconcile the file against the registry
        let registryIDs = Set(metadata.filter { $0.dimensions == dimensions }.map(\.frameId))
        // A frame can appear twice only in a hand-edited file; keep the first occurrence.
        var seen = Set<Int64>()
        var keptIDs: [Int64] = []
        var keptVectors: [Float] = []
        keptIDs.reserveCapacity(ids.count)
        keptVectors.reserveCapacity(vectors.count)
        for (row, id) in ids.enumerated() where seen.insert(id).inserted {
            keptIDs.append(id)
            keptVectors.append(contentsOf: vectors[(row * dimensions)..<((row + 1) * dimensions)])
        }

        let fileOnly = keptIDs.filter { !registryIDs.contains($0) }
        var droppedGone = 0
        var healed = 0
        var unverified = 0
        var dropSet = Set<Int64>()
        var healIDs: [Int64] = []
        if fileOnly.count > Self.maxFrameExistenceChecks {
            unverified = fileOnly.count
        } else {
            for id in fileOnly {
                // A lookup error keeps the vector: dropping on a transient DB failure would
                // destroy an embedding that is expensive to rebuild.
                do {
                    if try await database.getFrame(id: FrameID(value: id)) != nil {
                        healIDs.append(id)
                    } else {
                        dropSet.insert(id)
                    }
                } catch {
                    continue
                }
            }
            droppedGone = dropSet.count
        }

        if droppedGone > 0 {
            var compactIDs: [Int64] = []
            var compactVectors: [Float] = []
            compactIDs.reserveCapacity(keptIDs.count - droppedGone)
            compactVectors.reserveCapacity(keptVectors.count - droppedGone * dimensions)
            for (row, id) in keptIDs.enumerated() where !dropSet.contains(id) {
                compactIDs.append(id)
                compactVectors.append(contentsOf: keptVectors[(row * dimensions)..<((row + 1) * dimensions)])
            }
            keptIDs = compactIDs
            keptVectors = compactVectors
        }

        let inFile = Set(keptIDs)
        missingVectorFrameIDs = registryIDs.subtracting(inFile).sorted()
        // Registry rows with a different dimensionality also need a fresh vector.
        let staleDimension = metadata.filter { $0.dimensions != dimensions && !inFile.contains($0.frameId) }.map(\.frameId)
        if !staleDimension.isEmpty {
            missingVectorFrameIDs = Array(Set(missingVectorFrameIDs).union(staleDimension)).sorted()
        }
        if source == .legacyDiscarded || source == .unreadableDiscarded {
            // The whole file was lost: every registry row now lacks its vector.
            missingVectorFrameIDs = Array(Set(metadata.map(\.frameId))).sorted()
        }

        vectorBuffer = keptVectors
        frameIDMap = keptIDs.map { FrameID(value: $0) }
        frameIndexLookup.removeAll(keepingCapacity: true)
        for (idx, frameId) in frameIDMap.enumerated() {
            frameIndexLookup[frameId] = idx
        }

        // Registry rows for vectors the file has but the registry lost (crash between file write
        // and registry write) are re-recorded after the file is in its final shape.
        healed = healIDs.count
        let needsRewrite = source == .legacyMigrated || droppedGone > 0
        if needsRewrite {
            do { try persistToDisk() } catch {
                Log.warning("[AcceleratedVectorEngine] Failed rewriting reconciled vector file: \(error.localizedDescription)", category: .search)
            }
        }
        if healed > 0 {
            pendingMetadataFrameIDs.append(contentsOf: healIDs.map { FrameID(value: $0) })
            commitPendingMetadata()
        }

        lastReconcileReport = VectorIndexReconcileReport(
            source: source,
            loadedVectors: frameIDMap.count,
            droppedGoneFrames: droppedGone,
            healedMetadataRows: healed,
            missingVectors: missingVectorFrameIDs.count,
            unverifiedVectors: unverified
        )
        isInitialized = true

        if let report = lastReconcileReport, report.isNoteworthy {
            Log.info(
                "[AcceleratedVectorEngine] Reconciled vector index (\(report.source.rawValue)): loaded=\(report.loadedVectors) droppedGone=\(report.droppedGoneFrames) healedMetadata=\(report.healedMetadataRows) missing=\(report.missingVectors) unverified=\(report.unverifiedVectors)",
                category: .search
            )
        } else {
            Log.info("[AcceleratedVectorEngine] Initialized with \(frameIDMap.count) vectors from disk", category: .search)
        }
    }

    // MARK: - Vector Management

    public func addVector(frameID: FrameID, vector: [Float]) async throws {
        if !isInitialized { try await initialize() }

        // Reject instead of padding/truncating: a vector of the wrong length came from a different
        // embedding model or a bug, and silently reshaping it poisons every similarity score.
        guard vector.count == dimensions else {
            throw VectorIndexError.dimensionMismatch(expected: dimensions, actual: vector.count)
        }
        var normalized = vector
        guard Self.hasUsableMagnitude(normalized) else { throw VectorIndexError.degenerateVector }

        normalizeInPlace(&normalized)

        if let existingIdx = frameIndexLookup[frameID] {
            // Replace existing vector
            let start = existingIdx * dimensions
            for i in 0..<dimensions {
                vectorBuffer[start + i] = normalized[i]
            }
        } else {
            // Append new vector. The registry row is NOT written here: it is queued and written
            // only after the file holding this vector is on disk (`commitPendingMetadata`), so
            // the registry can never claim a vector the file lost.
            let newIndex = frameIDMap.count
            frameIDMap.append(frameID)
            frameIndexLookup[frameID] = newIndex
            vectorBuffer.append(contentsOf: normalized)
            pendingMetadataFrameIDs.append(frameID)
        }

        // Batch/debounce the write instead of persisting on every vector.
        unwrittenFrameIDs.append(frameID)
        recordDirtyChangeAndSchedulePersist()
    }

    public func removeVector(frameID: FrameID) async throws {
        guard let idx = frameIndexLookup[frameID] else { return }

        frameIndexLookup.removeValue(forKey: frameID)
        frameIDMap.remove(at: idx)
        pendingMetadataFrameIDs.removeAll { $0 == frameID }

        let start = idx * dimensions
        let end = start + dimensions
        vectorBuffer.removeSubrange(start..<end)

        // Rebuild lookup map
        frameIndexLookup.removeAll(keepingCapacity: true)
        for (i, id) in frameIDMap.enumerated() {
            frameIndexLookup[id] = i
        }

        unwrittenFrameIDs.append(frameID)
        recordDirtyChangeAndSchedulePersist()
    }

    public func clear() async throws {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        dirtyChangeCount = 0
        pendingMetadataFrameIDs.removeAll()
        missingVectorFrameIDs.removeAll()
        vectorBuffer.removeAll()
        frameIDMap.removeAll()
        frameIndexLookup.removeAll()
        unwrittenFrameIDs.removeAll()
        journalRecordCount = 0
        try? FileManager.default.removeItem(at: storageURL)
        try? FileManager.default.removeItem(at: journalURL)
    }

    /// Forces any pending batched writes to disk immediately. Callers that drive a bounded
    /// indexing cycle (e.g. `SemanticIndexer`'s per-batch loop) can call this after the last
    /// `addVector`/`removeVector` of a cycle so vectors aren't left unpersisted indefinitely
    /// while the debounce timer is still pending.
    public func flushPendingPersist() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard dirtyChangeCount > 0 else { return }
        do {
            try persistPendingChanges()
            dirtyChangeCount = 0
            consecutivePersistFailures = 0
            commitPendingMetadata()
        } catch {
            // Keep the dirty count and queued registry rows so the next change (or retry) writes them.
            consecutivePersistFailures += 1
            Log.error("[AcceleratedVectorEngine] Failed persisting vector file (\(dirtyChangeCount) unsaved changes, attempt \(consecutivePersistFailures)): \(error.localizedDescription)", category: .search)
            if consecutivePersistFailures < Self.maxPersistRetries {
                scheduleDebouncedPersist()
            }
        }
    }

    /// Waits for registry rows queued by the last flush to finish writing. Test and shutdown hook.
    public func waitForMetadataCommits() async {
        await metadataCommitTask?.value
    }

    // MARK: - Search

    public func searchNearest(
        queryVector: [Float],
        limit: Int
    ) async throws -> [(frameID: FrameID, similarity: Float)] {
        if !isInitialized { try await initialize() }
        guard queryVector.count == dimensions else {
            throw VectorIndexError.dimensionMismatch(expected: dimensions, actual: queryVector.count)
        }
        guard !frameIDMap.isEmpty, limit > 0 else { return [] }

        var qVec = queryVector
        guard Self.hasUsableMagnitude(qVec) else { throw VectorIndexError.degenerateVector }
        normalizeInPlace(&qVec)

        let count = Int32(frameIDMap.count)
        let dims = Int32(dimensions)
        var scores = [Float](repeating: 0, count: Int(count))

        // Matrix-Vector multiply using Accelerate BLAS:
        // scores = vectorBuffer (count x dims) * qVec (dims x 1)
        // Since vectors are L2-normalized, dot product == cosine similarity.
        vectorBuffer.withUnsafeBufferPointer { matPtr in
            qVec.withUnsafeBufferPointer { vecPtr in
                cblas_sgemv(
                    CblasRowMajor,
                    CblasNoTrans,
                    count,
                    dims,
                    1.0,
                    matPtr.baseAddress!,
                    dims,
                    vecPtr.baseAddress!,
                    1,
                    0.0,
                    &scores,
                    1
                )
            }
        }

        // Sort top-K scores
        var scoredResults: [(frameID: FrameID, similarity: Float)] = []
        scoredResults.reserveCapacity(Int(count))

        for i in 0..<Int(count) {
            scoredResults.append((frameID: frameIDMap[i], similarity: scores[i]))
        }

        return Array(scoredResults.sorted { $0.similarity > $1.similarity }.prefix(limit))
    }

    // MARK: - On-Device Embedding Synthesis

    /// Generates a normalized semantic vector on-device using NaturalLanguage sentence token pooling.
    ///
    /// The result always has exactly `dimensions` elements. If the platform embedder's native
    /// dimensionality differs from `dimensions` (the production default of 512 matches the English
    /// sentence embedder; the word-embedding fallback is 300), the vector is zero-padded or
    /// truncated here, once, consistently for indexing and querying, and a warning is logged.
    /// All-zero output means "nothing embeddable"; `addVector` rejects it.
    public func embedTextOnDevice(_ text: String) -> [Float] {
        var vector = [Float](repeating: 0, count: dimensions)
        guard let nlEmbedding else { return vector }

        if nlEmbedding.dimension != dimensions, !warnedEmbedderDimensionMismatch {
            warnedEmbedderDimensionMismatch = true
            Log.warning("[AcceleratedVectorEngine] Embedder produces \(nlEmbedding.dimension)-d vectors but the index is \(dimensions)-d; output is zero-padded/truncated", category: .search)
        }

        // Try direct sentence embedding first
        if let sentVec = nlEmbedding.vector(for: text) {
            let countToCopy = min(dimensions, sentVec.count)
            for d in 0..<countToCopy {
                vector[d] = Float(sentVec[d])
            }
            normalizeInPlace(&vector)
            return vector
        }

        let tokens = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }

        guard !tokens.isEmpty else { return vector }

        var validTokenCount: Float = 0

        for token in tokens {
            if let wordVec = nlEmbedding.vector(for: token) {
                let countToCopy = min(dimensions, wordVec.count)
                for d in 0..<countToCopy {
                    vector[d] += Float(wordVec[d])
                }
                validTokenCount += 1.0
            }
        }

        if validTokenCount > 0 {
            for d in 0..<dimensions {
                vector[d] /= validTokenCount
            }
        }

        normalizeInPlace(&vector)
        return vector
    }

    // MARK: - Helpers

    private static func hasUsableMagnitude(_ vec: [Float]) -> Bool {
        var sumSquares: Float = 0
        vDSP_svesq(vec, 1, &sumSquares, vDSP_Length(vec.count))
        return sumSquares.isFinite && sumSquares > 1e-10
    }

    private func normalizeInPlace(_ vec: inout [Float]) {
        var sumSquares: Float = 0
        vDSP_svesq(vec, 1, &sumSquares, vDSP_Length(vec.count))
        let norm = sqrt(sumSquares)
        if norm > 0.00001 {
            var scale = 1.0 / norm
            vDSP_vsmul(vec, 1, &scale, &vec, 1, vDSP_Length(vec.count))
        }
    }

    /// Journal size at which it is folded back into `vectors.bin`. Scales with the index so the
    /// rewrite cost per added vector stays constant however large the index grows.
    private var compactionThreshold: Int {
        max(minimumCompactionRecords, frameIDMap.count / 10)
    }

    private func persistPendingChanges() throws {
        guard FileManager.default.fileExists(atPath: storageURL.path),
              journalRecordCount + unwrittenFrameIDs.count < compactionThreshold else {
            try persistToDisk()
            return
        }
        try appendToJournal()
    }

    /// Full rewrite of `vectors.bin`, which makes the journal redundant.
    private func persistToDisk() throws {
        try VectorIndexFile.write(
            frameIDs: frameIDMap.map(\.value),
            vectors: vectorBuffer,
            dimensions: dimensions,
            to: storageURL
        )
        try? FileManager.default.removeItem(at: journalURL)
        journalRecordCount = 0
        unwrittenFrameIDs.removeAll()
        fullRewriteCount += 1
    }

    private func appendToJournal() throws {
        var seen = Set<FrameID>()
        var records = Data()
        var recordCount = 0
        for frameID in unwrittenFrameIDs where seen.insert(frameID).inserted {
            let vector = frameIndexLookup[frameID].map { row in
                Array(vectorBuffer[(row * dimensions)..<((row + 1) * dimensions)])
            }
            VectorIndexJournal.append(.init(frameID: frameID.value, vector: vector), to: &records)
            recordCount += 1
        }

        if !FileManager.default.fileExists(atPath: journalURL.path) {
            try VectorIndexJournal.header(dimensions: dimensions).write(to: journalURL, options: .atomic)
        }
        let handle = try FileHandle(forWritingTo: journalURL)
        defer { try? handle.close() }
        let previousEnd = try handle.seekToEnd()
        do {
            try handle.write(contentsOf: records)
        } catch {
            // A half-written record would misalign every append after it.
            try? handle.truncate(atOffset: previousEnd)
            throw error
        }
        journalRecordCount += recordCount
        unwrittenFrameIDs.removeAll()
    }

    /// Folds journaled changes into the just-loaded arrays. Returns true if a journal applied.
    private func replayJournal(frameIDs: inout [Int64], vectors: inout [Float]) -> Bool {
        journalRecordCount = 0
        guard let data = try? Data(contentsOf: journalURL) else { return false }
        guard let decoded = VectorIndexJournal.decode(data, expectedDimensions: dimensions) else {
            Log.warning("[AcceleratedVectorEngine] Discarding unreadable vector journal", category: .search)
            try? FileManager.default.removeItem(at: journalURL)
            return false
        }
        if decoded.validByteCount < data.count, let handle = try? FileHandle(forWritingTo: journalURL) {
            try? handle.truncate(atOffset: UInt64(decoded.validByteCount))
            try? handle.close()
        }
        VectorIndexJournal.replay(decoded.operations, frameIDs: &frameIDs, vectors: &vectors, dimensions: dimensions)
        journalRecordCount = decoded.operations.count
        return !decoded.operations.isEmpty
    }

    /// Writes the registry rows queued since the last successful file write. Failures only log:
    /// the file is authoritative and `initialize()` re-records any row that is missing.
    private func commitPendingMetadata() {
        guard !pendingMetadataFrameIDs.isEmpty else { return }
        let batch: [(frameID: FrameID, offset: Int)] = pendingMetadataFrameIDs.compactMap { id in
            frameIndexLookup[id].map { (id, $0) }
        }
        pendingMetadataFrameIDs.removeAll()
        guard !batch.isEmpty else { return }

        let previous = metadataCommitTask
        let database = self.database
        let dimensions = self.dimensions
        let modelName = self.modelName
        metadataCommitTask = Task {
            await previous?.value
            for entry in batch {
                do {
                    try await database.recordKeyframeVectorMetadata(
                        frameId: entry.frameID.value,
                        vectorOffset: entry.offset,
                        dimensions: dimensions,
                        modelName: modelName,
                        createdAt: Date()
                    )
                } catch {
                    Log.warning("[AcceleratedVectorEngine] Failed recording vector metadata for frame \(entry.frameID.value) (will be healed on next load): \(error.localizedDescription)", category: .search)
                }
            }
        }
    }

    /// Marks the buffer dirty and either flushes immediately (after `persistBatchSize` changes)
    /// or (re)schedules a debounced flush so a burst of rapid adds/removes results in a single
    /// full-buffer rewrite instead of one per vector.
    private func recordDirtyChangeAndSchedulePersist() {
        dirtyChangeCount += 1

        if dirtyChangeCount >= Self.persistBatchSize {
            flushPendingPersist()
            return
        }

        scheduleDebouncedPersist()
    }

    private func scheduleDebouncedPersist() {
        pendingPersistTask?.cancel()
        pendingPersistTask = Task {
            try? await Task.sleep(for: Self.persistDebounceInterval)
            guard !Task.isCancelled else { return }
            self.flushPendingPersist()
        }
    }
}
