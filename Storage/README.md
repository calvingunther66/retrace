# Storage Module

**Owner**: STORAGE Agent
**Instructions**: See [AGENTS.md](AGENTS.md)

## Responsibility

- Video segment creation (HEVC in an MP4 container via `AVAssetWriter`, hardware accelerated on Apple Silicon)
- Crash-safe frame persistence (write-ahead log of losslessly compressed frames) and startup recovery
- Frame reads from finalized segments and from segments still being written
- Segment rewrite/delete with interrupted-operation recovery
- Disk space, I/O latency and volume health monitoring

Not in this module: encryption. Video segments are written **unencrypted**. Database encryption (SQLCipher, opt-in) lives in `Database/`; the Keychain-backed master key is `Shared/MasterKeyManager.swift`; AES-GCM text protection is `Shared/ReversibleOCRScrambler.swift`.

## Files

```
Storage/
├── StorageManager.swift
├── IncrementalSegmentWriter.swift     # production SegmentWriter (WAL + encoder)
├── SegmentWriterImpl.swift            # simpler writer, unreferenced
├── ImageExtractor.swift               # HEVCStorageExtractor (Retrace), AVAssetExtractor (Rewind)
├── ImageExtractor.swift.bak           # stray tracked backup; remove
├── GeneratorCachePolicy.swift
├── StorageModuleError.swift
├── Audio/AudioSegmentWriter.swift     # dormant
├── FileManager/
│   ├── DirectoryManager.swift
│   ├── TemporaryVideoLink.swift       # scoped .mp4 symlinks for AVAssetReader
│   └── StorageHealthMonitor.swift
├── VideoEncoder/
│   ├── HEVCEncoder.swift
│   └── FrameConverter.swift
├── WAL/
│   ├── WALManager.swift
│   └── RecoveryManager.swift
└── Tests/
    ├── DirectoryManagerTests.swift
    ├── HEVCEncoderTests.swift
    ├── StorageManagerTests.swift
    ├── TemporaryVideoLinkTests.swift
    └── TestLogger.swift
```

## On-disk layout

```
{storageRoot}/chunks/YYYYMM/DD/<videoID>     # MP4/HEVC, no file extension
{storageRoot}/wal/active_segment_<videoID>/  # frames.bin, frame_id_map.bin, metadata.json
{storageRoot}/temp/                          # scratch
```

## Protocols Implemented

- `StorageProtocol` (`StorageManager`, from `Shared/Protocols/StorageProtocol.swift`)
- `SegmentWriter` (`IncrementalSegmentWriter`, `SegmentWriterImpl`)
- `ImageExtractor` (`HEVCStorageExtractor`, `AVAssetExtractor`)

## Running Tests

```bash
swift test --filter StorageTests
```
