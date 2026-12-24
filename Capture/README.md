# Capture Module

**Owner**: CAPTURE Agent
**Status**: Implemented (CGWindowList one-shot capture; audio capture present but dormant)
**Instructions**: See [AGENTS.md](AGENTS.md)

## Overview

The Capture module takes screenshots of the active display, redacts excluded and private windows, drops near-duplicate frames, and attaches app/window/URL metadata.

**Implemented features**:
- Event-driven capture scheduler (interval, window change, optional mouse click) with priorities, settle delays, a refractory window and resource-pressure back-off
- One-shot capture through the legacy CoreGraphics window APIs (`CGDisplayCreateImage`, `CGImage(windowListFromArrayScreenBounds:)`). There is no ScreenCaptureKit stream and no privacy indicator
- Per-capture exclusion/redaction: excluded apps, private/incognito browser windows, window-title rules, browser-URL rules
- Capture pauses on login window, screensaver, session lock and display sleep
- Sampled-pixel frame deduplication
- App metadata: frontmost app, window title, browser URL (AX, with an AppleScript helper subprocess)
- Permission monitoring (Screen Recording, Accessibility, Input Monitoring for clicks), display and display-switch monitoring

**Not active**: `Audio/` (microphone, system audio, meeting detection) compiles but is not wired into `ServiceContainer`.

## Quick Start

```swift
let manager = CaptureManager()

// Check permission
guard await manager.hasPermission() else {
    _ = await manager.requestPermission()
    return
}

// Start capture
try await manager.startCapture(config: .default)

// Consume frames (already deduplicated)
for await frame in await manager.frameStream {
    print("Frame: \(frame.width)x\(frame.height)")
    print("App: \(frame.metadata.appName ?? "unknown")")
}

// Stop capture
try await manager.stopCapture()
```

## Scheduling

`CaptureManager` keeps one pending capture and replaces it when a higher-priority trigger arrives:

| Trigger | Priority | Settle delay | Notes |
| --- | --- | --- | --- |
| interval | 1 | 0 s | Re-armed after each capture attempt. Interval is x1 / x2.5 / x5 at nominal / elevated / critical resource pressure |
| window change | 2 | 0.15 s | App activation and AX focus/window events; `captureOnWindowChange` (default on) |
| mouse click | 3 | 0.15 s | Left-mouse-up; `captureOnMouseClick` (default off, needs Input Monitoring) |

Requests inside the 0.3 s refractory window after a capture are dropped. At least one automatic trigger must remain enabled.

## Architecture

```
CaptureManager (actor) - scheduler, dedup, frameStream
├── CGWindowListCapture (actor) - one-shot capture + exclusion/redaction
│   ├── ScreenLockStateMonitor - lock / screensaver / display-asleep gating
│   └── PrivateWindowDetector - private/incognito detection
├── DisplayMonitor - display enumeration and active display
├── DisplaySwitchMonitor - window/app/display change events (NSWorkspace + AX)
├── MouseClickMonitor - listen-only CGEvent tap
├── PermissionChecker / PermissionMonitor - Screen Recording + Accessibility state
├── FrameDeduplicator - sampled-pixel similarity
└── AppInfoProvider - metadata
    └── BrowserURLExtractor - AX + AppleScript (RetraceAppleScriptHelper subprocess)
```

## Files

```
Capture/
├── CaptureManager.swift
├── ScreenCapture/
│   ├── CGWindowListCapture.swift
│   ├── DisplayMonitor.swift
│   ├── DisplaySwitchMonitor.swift       # includes DisplaySwitchAXRegistry
│   ├── MouseClickMonitor.swift
│   ├── PermissionChecker.swift
│   ├── PermissionMonitor.swift
│   ├── PrivateWindowDetector.swift
│   ├── PrivateWindowMonitor.swift       # unreferenced (dead code)
│   └── ScreenLockStateMonitor.swift
├── Deduplication/
│   ├── FrameDeduplicator.swift
│   └── PerceptualHash.swift             # dHash helper, unreferenced
├── Metadata/
│   ├── AppInfoProvider.swift
│   └── BrowserURLExtractor.swift
├── AppleScriptHelper/main.swift         # separate RetraceAppleScriptHelper executable target
├── Audio/                               # dormant, not wired into ServiceContainer
└── Tests/
    ├── AccessibilityInspectorTest.swift         # interactive part skipped by default
    ├── BrowserURLAppleScriptCoordinatorTests.swift
    ├── CaptureBlockDetectionTests.swift
    ├── CaptureTriggerSchedulingTests.swift      # also holds MouseClickMonitorTests
    ├── DeduplicationTests.swift
    ├── DisplaySwitchAXRegistryTests.swift
    ├── TestLogger.swift
    └── _future/PrivateWindowDetectorTests.swift # name is misleading: CaptureTests has no exclude for it
```

## Configuration

Real fields of `CaptureConfig` (`Shared/Models/Config.swift`), with defaults:

```swift
let config = CaptureConfig(
    captureIntervalSeconds: 2.0,          // periodic capture; <= 0 turns it off
    adaptiveCaptureEnabled: true,
    deduplicationThreshold: 0.9985,       // similarity <= threshold keeps the frame
    keepFramesOnMouseMovement: true,
    maxResolution: .uhd4K,                // frames are downscaled to this
    excludedAppBundleIDs: [],             // no built-in exclusion list
    excludePrivateWindows: true,
    customPrivateWindowPatterns: [],
    showCursor: true,
    redactWindowTitlePatterns: [],
    redactBrowserURLPatterns: [],
    idleThresholdSeconds: 120,
    captureOnWindowChange: true,
    captureOnMouseClick: false
)
```

There is no `captureAllDisplays` option: each tick captures one display (the active/current one).

## Protocols Implemented

- `CaptureProtocol` (`CaptureManager`)
- `DeduplicationProtocol` (`FrameDeduplicator`)

## Integration Points

**Outputs to** (via the App layer):
- `STORAGE`: `CapturedFrame` for HEVC encoding
- `PROCESSING`: `CapturedFrame` for OCR

**Receives from**:
- `APP`: `CaptureConfig` updates and lifecycle control

## Running Tests

```bash
swift test --filter CaptureTests
```

## Notes for Integration

1. **Frame format**: BGRA (`kCVPixelFormatType_32BGRA`) `Data` with an explicit `bytesPerRow` (currently `width * 4`; use the field, not an assumption)
2. **Deduplication**: frames are pre-filtered; only changed frames are emitted
3. **Redaction**: redacted frames are still emitted, with blurred patches over the redacted windows and `metadata.redactionReason` set
4. **Concurrency**: `CaptureManager` is an actor; use async/await
5. **Permissions**: Screen Recording is required; Accessibility is needed for window titles, private-window detection and display-switch events; Input Monitoring only for click-triggered capture
