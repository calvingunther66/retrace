# STORAGE Agent Instructions

You are responsible for the **Storage** module of Retrace: video segment writing (HEVC in an MP4 container), crash-safe write-ahead logging, frame reads, segment rewrite/recovery, and disk/volume health.

**Status**: HEVC encoding works with hardware acceleration via `AVAssetWriter` (VideoToolbox underneath). **Not yet optimized** for size: expect roughly 50-70GB/month against a 15-20GB/month goal. **Apple Silicon required**. **There is no file-level encryption of video segments** and no `Storage/Encryption/` directory (see "Encryption: what actually exists"). Audio segment storage code exists but is dormant.

## Your Directory

```
Storage/
├── StorageManager.swift          # StorageProtocol implementation (actor): writers, reads, rewrite/delete, recovery, size accounting, WAL
├── IncrementalSegmentWriter.swift # SegmentWriter used in production: raw frames to WAL, then HEVC encoder
├── SegmentWriterImpl.swift       # Simpler SegmentWriter (no WAL); UNREFERENCED, nothing constructs it
├── ImageExtractor.swift          # ImageExtractor protocol + HEVCStorageExtractor (Retrace) + AVAssetExtractor (Rewind MP4)
├── FrameImageEncoder.swift       # FrameImageEncoder: never-upscaling max-side downscale + JPEG/PNG encode of a decoded CGImage (CGContext/ImageIO, safe off the main thread). Used by Export; Tests/FrameImageEncoderTests decode the output and assert exact pixels
├── ImageExtractor.swift.bak      # STRAY tracked backup file, not compiled; should be removed with `git rm`
├── GeneratorCachePolicy.swift    # Idle/LRU eviction policy for AVAssetImageGenerator caches
├── StorageModuleError.swift      # Storage-local RetraceError cases
├── Audio/
│   └── AudioSegmentWriter.swift  # Sentence-level M4A writer; dormant (only referenced from commented-out ServiceContainer lines and Processing/Audio)
├── FileManager/
│   ├── DirectoryManager.swift    # chunks/YYYYMM/DD/<id> layout, temp dir, segment file listing
│   ├── TemporaryVideoLink.swift  # Scoped .mp4 symlink for AVAssetReader; removed on success and error
│   └── StorageHealthMonitor.swift # Volume mount/eject, free space, I/O latency, keep-alive notifications
├── VideoEncoder/
│   ├── HEVCEncoder.swift         # AVAssetWriter HEVC encoder, fragmented MP4, tuning + hardware check
│   └── FrameConverter.swift      # CapturedFrame BGRA bytes to CVPixelBuffer
├── WAL/
│   ├── WALManager.swift          # Per-segment write-ahead log: lossless LZFSE records (V2) + legacy raw reads, checksums, quarantine handling
│   └── RecoveryManager.swift     # Startup recovery: re-encode orphaned WAL sessions, repair unfinalized videos
└── Tests/                        # StorageTests target (path: Storage/Tests)
    ├── DirectoryManagerTests.swift
    ├── HEVCEncoderTests.swift
    ├── StorageManagerTests.swift
    ├── TemporaryVideoLinkTests.swift # Link lifecycle, incl. no links left behind by real reads/rewrites
    └── TestLogger.swift
```

## Protocols You Must Implement

### 1. `StorageProtocol` (from `Shared/Protocols/StorageProtocol.swift`)
- Initialize storage directories, create segment writers
- Read frames (`readFrame`, `readFrameFromWAL` for segments still being written)
- Segment path/exists/delete, frame counting, video validity (`isVideoValid`)
- Post-capture rewrite/delete of finalized segments and recovery of interrupted rewrites (`applySegmentRewrite`, `recoverInterruptedSegmentRewrites`, `finishInterruptedSegmentRewriteRecovery`)
- Storage accounting (`getTotalStorageUsed`, `getStorageUsedForDateRange`, `getAvailableDiskSpace`) and retention cleanup (`cleanupOldSegments`)

### 2. `SegmentWriter` (from `Shared/Protocols/StorageProtocol.swift`)
- Append frames to a video segment, finalize, cancel and clean up

## Directory Structure on Disk

Location: `AppPaths.storageRoot` (default `~/Library/Application Support/Retrace`, configurable in Settings).

```
{storageRoot}/
├── retrace.db                     # SQLite/SQLCipher database (owned by DATABASE)
├── chunks/
│   └── YYYYMM/                    # e.g. 202610
│       └── DD/                    # e.g. 15
│           └── <videoID>          # Int64 id, NO extension; the bytes are an MP4 (HEVC)
├── wal/
│   └── active_segment_<videoID>/  # frames.bin (losslessly compressed BGRA frames), frame_id_map.bin, metadata.json
└── temp/                          # Scratch files (e.g. UUID.mp4 symlinks so AVAsset can open extensionless segments)
```

- The `chunks/YYYYMM/DD/<id>` layout is built in `DirectoryManager.segmentURL(for:date:)` and `candidateSegmentURL(for:date:)`; the Rewind importer's chunks directory uses the same shape. Lookup tries the day bucket first, then scans, and accepts both extensionless and `.mp4` names.
- `AppPaths.segmentsPath` (`{storageRoot}/segments`) exists in `Shared/AppPaths.swift` but the Storage module does not write there.
- Segments are 5-minute targets (`StorageConfig.segmentDurationSeconds = 300`). Rewrites create hidden `.rewrite-working-<id>.mp4` / `.rewrite-backup-<id>` siblings next to the segment until committed.
- Rewind data lives under its own root (`AppPaths.rewindStorageRoot/chunks`) and is read through `AVAssetExtractor`.

## Key Implementation Details

### 1. Video encoding
`HEVCEncoder` (actor) uses `AVAssetWriter` + pixel-buffer adaptor with HEVC, a movie-fragment interval so a segment is readable while still being written, and a 30 fps media timeline (each frame is 1/30 s of video time; `frameIndex` is the position in the video, not a wall-clock offset). Hardware acceleration is verified at initialization and logged. `FrameConverter` builds `CVPixelBuffer`s from BGRA bytes.

### 2. Crash safety (WAL)
`IncrementalSegmentWriter` writes each frame losslessly to the WAL (`WALManager`) before encoding, so a crash loses at most the in-flight frame. `RecoveryManager` runs on startup: it replays orphaned WAL sessions into video, checks video validity (`isVideoValid`) and discards unfinalised database video rows, and quarantines unreadable WAL data (`quarantined_segment_*` is discardable, `retained_segment_*` is kept). If the WAL directory is unusable `WALManager` throws `StorageError.walUnavailable` and `StorageManager` writes an emergency diagnostics report.

WAL format and rules:
- New records start with `RTRCWAL2`, then a UInt32 codec (0 = raw fallback, 1 = LZFSE), a UInt32 decoded size and a 32-byte SHA-256 of the pixels, followed by the original 36-byte frame header, metadata strings and payload. All integers are little-endian.
- Records without the magic are the older raw format. They must stay readable, including both formats in one file. Builds from before V2 **cannot** read V2 records (see the version note in `WALManager`).
- Records are independent: index scans skip payloads, and OCR/recovery decode one frame at a time. Losing `metadata.json` must not prevent recovery.
- Only an incomplete last record counts as a truncated tail. A complete record with an unknown codec, impossible size or bad checksum fails that session, which is kept as `retained_segment_*`; it must never block other sessions.
- Check decoded sizes against the dimensions and the 256 MiB frame limit before allocating. `readFrames` enforces a decoded budget (512 MiB at most), whatever the file size.
- A failed append truncates the partial record (only if the seek gave a valid offset), closes the writer handle and drops both offset caches. Writer handles are an eight-entry LRU.
- `appendFrame` saves metadata from the caller's copy of the session, so it must fold in the durable video state kept in `activeMetadata`.
- WAL write latency reported to `StorageHealthMonitor` excludes compression time.

### 3. Reading frames
`readFrame` opens the segment with `AVAssetImageGenerator` (via a temp `.mp4` symlink because segment files have no extension). Generators are cached per segment and evicted by `GeneratorCachePolicy`, which removes their link. `AVAssetReader` paths (decode, count, validity, rewrite) use `TemporaryVideoLink` with a `defer` so no link outlives the read. Segments still being written are read from the WAL (`readFrameFromWAL`).

### 4. Disk and volume health
`StorageHealthMonitor.shared` posts `storageLow` (<5GB), `storageCriticalLow` (<1GB), `storageHealthy`, `storageSlowIO` (>500ms), `storageInaccessible` and `storageVolumeMounted` notifications. It is the module's fail-safe against full or vanished volumes; do not add silent fallbacks around it.

## Encryption: what actually exists

The old docs described `Storage/Encryption/EncryptionManager.swift` and `KeychainHelper.swift` with `.hevc.enc` files. **Those files do not exist and video segments are written unencrypted.** The real mechanisms are elsewhere:

| Mechanism | Where | Notes |
| --- | --- | --- |
| SQLCipher database encryption | `Database/DatabaseManager.setEncryptionKey` (`PRAGMA key`) | Opt-in: only when the `encryptionEnabled` default (suite `io.retrace.app`) is true; key generated and stored in Keychain (`AppPaths.keychainService/Account`) |
| Master key + recovery phrase | `Shared/MasterKeyManager.swift` | Keychain-backed; derives the secret used for OCR-region scrambling/redaction; includes an AES-GCM self-test |
| AES-GCM protected text | `Shared/ReversibleOCRScrambler.swift` | Protected OCR text (`rtx1.` prefix) and reversible patch scrambling |

`SegmentWriterImpl` and `DirectoryManager` carry comments to this effect ("no encryption at file level", "Database is encrypted with SQLCipher instead"). `Storage/Tests/StorageManagerTests.swift` has a stale header mentioning encrypt/decrypt tests; no such tests exist.

## File Naming Convention

```
chunks/YYYYMM/DD/<videoID>      # MP4/HEVC, no extension
```

## Error Handling

Use errors from `Shared/Models/Errors.swift` (`StorageError.fileWriteFailed`, `.fileNotFound`, `.walUnavailable`, `.insufficientDiskSpace`, ...). Storage-local cases go in `StorageModuleError.swift`.

## Testing Strategy

Run `swift test --filter StorageTests`. Tests cover HEVC encoding with real frames (`XCTSkip` when HEVC encoding is unavailable), directory layout, segment write/read/rewrite/recovery and WAL behavior. Use temp directories only; never point tests at the live storage root.

## Dependencies

- **Input from**: CAPTURE (via the App layer: `CapturedFrame` to encode and store)
- **Output to**: UI (frame data for playback), DATABASE (`VideoSegment` metadata via the App layer)
- **Uses types**: `CapturedFrame`, `VideoSegment`, `VideoSegmentID`, `StorageConfig`, `VideoEncoderConfig`, `StorageError`

## DO NOT

- Modify any files outside `Storage/`
- Import from other module directories (only `Shared/`)
- Store metadata in the database (that's DATABASE's job)
- Handle OCR or text extraction (that's PROCESSING's job)
- Make decisions about what to capture (that's CAPTURE's job)
- Re-introduce docs for files that do not exist (`Encryption/`, `.enc` naming)

## Performance Targets

- Encoding: hardware accelerated on Apple Silicon, well under the capture interval per frame
- Storage: ~15-20GB per month of continuous capture is the goal (current output is higher)
- `StorageConfig` defaults: 90-day retention, 50GB cap, 300 s segments

## Getting Started

1. `VideoEncoder/HEVCEncoder.swift` and `FrameConverter.swift`: encode path
2. `IncrementalSegmentWriter.swift` and `WAL/WALManager.swift`: write path with crash safety
3. `StorageManager.swift`: public surface (readers, rewrite/delete, recovery, accounting)
4. `WAL/RecoveryManager.swift`: startup recovery
5. `FileManager/DirectoryManager.swift`: on-disk layout

## Cleanup Needed (not done here)

- Remove tracked stray file `Storage/ImageExtractor.swift.bak` (`git ls-files` lists it; it differs from `ImageExtractor.swift`).
- `Storage/SegmentWriterImpl.swift` has no callers; delete it or document why it is kept.
