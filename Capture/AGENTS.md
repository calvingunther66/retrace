# CAPTURE Agent Instructions

You are responsible for the **Capture** module of Retrace: event-driven screen capture via the legacy **CGWindowList / CoreGraphics** APIs, window/private-window redaction, frame deduplication, and app/URL metadata extraction.

**Status**: Implemented and in production use. **There is no ScreenCaptureKit capture path** (no `SCStream`; the purple privacy indicator never appears). ScreenCaptureKit is used only for `SCShareableContent` queries (display enumeration in `DisplayMonitor`, the permission request in `PermissionChecker`) and the `SCWindow` overload of `PrivateWindowDetector`; the dormant `Audio/SystemAudio` capture also uses it. Audio capture exists in `Audio/` but is **dormant** (compiled, not wired into `ServiceContainer`).

## Your Directory

```
Capture/
├── CaptureManager.swift           # CaptureProtocol implementation: priority capture scheduler + dedup pipeline
├── ScreenCapture/
│   ├── CGWindowListCapture.swift  # One-shot capture (CGDisplayCreateImage) + per-capture exclusion/redaction
│   ├── ExcludedWindowMasker.swift # Blurs excluded regions; returns nil (no frame) if any step fails
│   ├── WindowServerAccess.swift   # Injectable window list / display image / display bounds reads
│   ├── DisplayMonitor.swift       # Display enumeration, active-display resolution
│   ├── DisplaySwitchMonitor.swift # NSWorkspace + AX observers: window/app/display change events
│   │                              #   (includes DisplaySwitchAXRegistry: token registry guarding AX C callbacks)
│   ├── MouseClickMonitor.swift    # Listen-only CGEvent tap for left-mouse-up (needs Input Monitoring)
│   ├── ExclusionPatternMatcher.swift # Case/diacritic-insensitive substring matching shared by capture redaction and input logging
│   ├── PermissionChecker.swift    # Screen Recording preflight/request (CGPreflightScreenCaptureAccess)
│   ├── PermissionMonitor.swift    # Polls Screen Recording + Accessibility, cached status, safe AX wrappers
│   ├── ScreenLockStateMonitor.swift # Lock / screensaver / display-asleep state via distributed notifications
│   ├── PrivateWindowDetector.swift  # Private/incognito detection (AXTitle markers, browser-mode AppleScript)
│   └── PrivateWindowMonitor.swift   # UNREFERENCED (see below)
├── Input/                         # Input event logging (clicks, scrolls, shortcuts, typing counts), off by default
│   ├── InputEventModels.swift     # RawInputEvent/InputModifiers/InputButton: tap-level records (key codes + flags, never characters)
│   ├── InputKeyNames.swift        # ANSI virtual-key-code -> name table + special-key set (shortcut spelling only)
│   ├── InputEventAggregator.swift # Pure state machine: click pairing (+drag rejection), scroll bursts, shortcuts, typing counts
│   ├── InputContext.swift         # InputContext + InputContextProviding (display, window, AX) seam
│   ├── LiveInputContextProvider.swift # Real display layout, window-under-pointer, AX hit-test + capped clickable-element snapshot
│   ├── InputPrivacyPolicy.swift   # Fail-closed event policy (secure field/excluded app/window/private window), stats, event builder
│   └── InputEventMonitor.swift    # Actor + listen-only CGEvent tap (mouse, scroll, key-down); pump/completion split
├── Deduplication/
│   ├── FrameDeduplicator.swift    # DeduplicationProtocol impl: sampled-pixel similarity (used in production)
│   └── PerceptualHash.swift       # dHash helper; currently UNREFERENCED anywhere in the repo
├── Metadata/
│   ├── AppInfoProvider.swift      # Foreground app/window context (its CGWindowList window first, AX focused window fallback)
│   ├── ForegroundWindowSelection.swift # Which window may supply frame metadata: foreground app only, no sharing indicator/automation helper
│   ├── BrowserWindowMatcher.swift # Pure title + frame matching of a CGWindowList window to an AX window (unique or ambiguous)
│   └── BrowserURLExtractor.swift  # Browser URL via AX, with BrowserURLAppleScriptCoordinator
│                                  #   (cache, in-flight join, timeout/denied/syntax cooldowns)
├── AppleScriptHelper/
│   └── main.swift                 # Separate `RetraceAppleScriptHelper` executable target (excluded from the
│                                  #   Capture target in Package.swift). Runs one AppleScript source via
│                                  #   NSAppleScript with activation policy .prohibited, launched as a subprocess
│                                  #   by BrowserURLExtractor instead of /usr/bin/osascript so AppleEvents do not
│                                  #   flash a Dock icon on Retrace's own process.
├── Audio/                         # DORMANT: audio capture (see "Audio" below)
│   ├── AudioCaptureManager.swift  # AudioCaptureProtocol implementation
│   ├── ConsentDialogHelper.swift  # Consent dialog + menu bar helper
│   ├── FormatConversion/AudioFormatConverter.swift
│   ├── MeetingDetection/MeetingDetector.swift
│   ├── Microphone/MicrophoneAudioCapture.swift
│   └── SystemAudio/SystemAudioCapture.swift   # ScreenCaptureKit audio-only stream
└── Tests/                         # CaptureTests target (path: Capture/Tests)
    ├── AccessibilityInspectorTest.swift          # Interactive-only (skips unless RUN_INTERACTIVE_ACCESSIBILITY_INSPECTOR=1) + browser recognizer check
    ├── BrowserURLAppleScriptCoordinatorTests.swift # Cache/cooldown/in-flight-join behavior, active-tab window selection script, browser recognition, AX URL normalization
    ├── BrowserWindowMatcherTests.swift           # Window-scoped URL lookup: background, same-titled, moving and unidentified windows
    ├── CaptureBlockDetectionTests.swift          # loginwindow / screensaver capture-block reasons
    ├── CaptureTriggerSchedulingTests.swift       # Scheduler priorities, settle delay, refractory, click/window-change races; MouseClickMonitorTests
    ├── DeduplicationTests.swift                  # FrameDeduplicator similarity/keep rules, mouse-movement keep rule
    ├── DisplaySwitchAXRegistryTests.swift        # AX callback token registry: stale/garbage refcons are inert (use-after-free regression)
    ├── ForegroundWindowSelectionTests.swift      # Foreground-only attribution on a recorded window list
    ├── ExcludedWindowMaskingTests.swift          # Real capture path with known windows/pixels: masking coverage, alpha/cover rule, dropped frames
    ├── InputEventAggregatorTests.swift           # Click/scroll/shortcut/typing rules, secure-input discard, key-name table
    ├── InputEventMonitorTests.swift              # Monitor flow with fake tap + context, privacy policy, real-CGEvent -> RawInputEvent conversion
    ├── LiveInputContextProviderTests.swift       # Real display layout / window / geometry (no AX permission assumed)
    ├── TestLogger.swift
    └── _future/
        └── PrivateWindowDetectorTests.swift      # Despite the name, picked up by CaptureTests (see below)
```

### Files that look live but are not

- `ScreenCapture/PrivateWindowMonitor.swift` (`actor PrivateWindowMonitor`) is **unreferenced** (`grep -rn PrivateWindowMonitor` finds only its own declaration). Private-window redaction runs inside `CGWindowListCapture.computeExcludedWindowIDs` on every capture via `PrivateWindowDetector`; it does not use this monitor.
- `Deduplication/PerceptualHash.swift` (dHash) is **unreferenced**. `FrameDeduplicator` does its own sampled-pixel comparison. Do not describe the dedup path as perceptual hashing.
- `Tests/_future/` is **not excluded** from the `CaptureTests` target. `Package.swift` sets `exclude: ["_future"]` only for `DatabaseTests`; `CaptureTests` has `path: "Capture/Tests"` with no `exclude`, so SwiftPM compiles `Tests/_future/PrivateWindowDetectorTests.swift` along with the rest (the `Capture` library target excludes the whole `Tests` dir, which is a different thing). The name is misleading: treat `_future` here as ordinary tests. Derived from `Package.swift`; not confirmed by a test run. Other modules' `_future` dirs (`Database/Tests/_future`, `Processing/Tests/_future`) are separate and must be checked in their own targets.

## System Requirements

- **macOS 13.0+**, **Apple Silicon only**
- **Permissions**: Screen Recording (required), Accessibility (required for app/window context and private-window detection; also what lets input logging record *what* was clicked and verify secure fields), Input Monitoring (optional; click-triggered capture and input event logging), Automation/AppleEvents (optional; browser URL / private-mode AppleScript)

## Protocols You Must Implement

### `CaptureProtocol` (from `Shared/Protocols/CaptureProtocol.swift`)
- `hasPermission` / `requestPermission`
- `startCapture(config:)` / `stopCapture()` / `updateConfig(_:)` / `getConfig()`
- `frameStream: AsyncStream<CapturedFrame>` (already deduplicated)
- `getAvailableDisplays()` / `getFocusedDisplay()`

### `DeduplicationProtocol`
Implemented by `FrameDeduplicator`.

## Key Implementation Details

### 1. Capture scheduling (`CaptureManager`)

There is **no `Timer.scheduledTimer` poll**. `CaptureManager` (an actor) keeps at most one `pendingCapture` and one `scheduledCaptureTask` (`Task.sleep(for:)` until `fireTime`). Triggers carry a priority, and a higher-priority request replaces a lower-priority pending one:

| Trigger | Priority | Settle delay | Source |
| --- | --- | --- | --- |
| `interval` | 1 | 0 s | Re-armed after every capture attempt (`scheduleNextIntervalCapture`) |
| `windowChange` | 2 | 0.15 s | `DisplaySwitchMonitor` app-activation / AX-activation events (gated by `captureOnWindowChange`) |
| `mouseClick` | 3 | 0.15 s | `MouseClickMonitor` left-mouse-up (gated by `captureOnMouseClick`, default off) |
| `inputPre` | 4 | 0 s | `InputEventMonitor` mouse-down (gated by `inputEventLoggingEnabled`, default off). **Bypasses the refractory window** (but still yields to an executing capture) and does **not** start one |
| `inputPost` | 3 | 0.15 s | A logged action finished (click/scroll/shortcut/typing), gated by `inputEventLoggingEnabled`. Skipped for left clicks when `captureOnMouseClick` already covers them |

(`CaptureSchedulingConfiguration.production`: settle delays 0.15 s for click and window change, 0 for interval; `minimumInterCaptureInterval` 0.3 s refractory; first interval capture fires immediately on start.) Equal priority: the later `fireTime` wins.

- **Refractory**: requests whose fire time falls within 0.3 s of the last actual capture are dropped (not buffered). The window is anchored to the last *non-`inputPre`* capture (`lastRefractoryAnchorTime`), so the forced mouse-down frame cannot swallow the settled post-click capture 230 ms later. Requests arriving while a capture is executing are dropped, except the self-rescheduled interval capture (`bypassRefractoryDrop`).
- **Pressure scaling**: the interval is `captureIntervalSeconds` x1 (nominal), **x2.5** (elevated) or **x5** (critical), from `ResourcePressureMonitor.shared.currentLevel`, read when the next interval capture is scheduled.
- `captureIntervalSeconds <= 0` turns off periodic capture; at least one automatic trigger must stay enabled (`startCapture`/`updateConfig` throw otherwise).
- Window-change captures are verified against the captured frame's app metadata; mismatches are dropped and retried (see `CaptureTriggerSchedulingTests`).
- After each captured frame, `handleCapturedFrame` enriches metadata (`AppInfoProvider`, browser URL when allowed), deduplicates against `lastKeptFrame`, optionally keeps frames on cursor movement (`keepFramesOnMouseMovement`), and yields to `frameStream` (buffer limit 8).

### Input event logging (`Input/`)

Off by default (`CaptureConfig.inputEventLoggingEnabled`, independent of `captureOnMouseClick`). A second listen-only `CGEvent` tap (`InputEventMonitor`; `MouseClickMonitor` is untouched) feeds a pure `InputEventAggregator`, then a context lookup, then `InputPrivacyPolicy`, then `CaptureManager.onInputEvent` (App persists it, see `App/InputEventWriter.swift`).

- **Privacy contract.** Only key *codes* and modifier flags are read; `keyboardEventUnicodeString` is never touched (`InputRawEventFactoryTests` proves a Unicode payload does not survive). Typing is only a count; shortcuts are only a spelled-out combo (`cmd+shift+t`). Opt/Shift-only key-downs are typing (they produce characters), not shortcuts. AX is read for role/subrole/title/description/identifier/geometry only, **never `AXValue`**; names are truncated to 80 chars.
- **Fail-closed.** Dropped (and counted): secure text field focused, `IsSecureEventInputEnabled()`, excluded app, window-title pattern, private window. If a check cannot be completed (no Accessibility, private state unknown) the event is kept but tagged `privacyState != "ok"`; export skips those by default.
- **Latency.** The tap callback stamps wall-clock time on the tap thread (same clock/truncation as `frame.createdAt`) and yields into a FIFO `AsyncStream`. The pump handles mouse-down immediately (`onMouseDown` -> forced `inputPre` capture + AX snapshot at mouse-down); slow AX work runs on a separate completion consumer and a dedicated serial queue with 0.2 s per-app messaging timeouts. Never set a timeout on the system-wide AX element (it is process-global).
- **Frame links.** Capture does not know frame ids. `onInputPreCaptureOutcome` reports the stored forced frame's exact timestamp (`InputPreCaptureResult.keptFrameTimestampMs`); the App layer links `pre` (strict last frame <= mouse-down), `down` (forced frame, exact timestamp) and `post` lazily by timestamp (`InputEventQueries.resolveLinks`).
- **Chromium/Electron** only build their AX tree after `AXManualAccessibility` is set; the provider sets it once per process for apps it hit-tests (same switch the URL extractor uses). This can raise those apps' CPU while logging is on.
- Key names assume an ANSI layout (physical key positions), so some letter/punctuation names are wrong on other layouts.

### 2. CGWindowList one-shot capture (`CGWindowListCapture`)

Not a stream and not ScreenCaptureKit. Each `captureFrame(displayID:)` call:

1. `computeExcludedWindowIDs`: walks `CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements])` for the target display and decides, per window, whether to exclude/redact it:
   - excluded app bundle IDs (`CaptureConfig.excludedAppBundleIDs`)
   - private/incognito browser windows (`excludePrivateWindows`, `customPrivateWindowPatterns`; AXTitle markers via `PrivateWindowDetector`, browser private-mode AppleScript, and companion untitled windows of private-browser PIDs)
   - window-title substring rules (`redactWindowTitlePatterns`)
   - browser URL substring rules (`redactBrowserURLPatterns`; fast path on title, then a lookup of *that window's* URL; if the window cannot be identified, every window it could be is tested, so it is redacted rather than missed)
   - capture-block states: `loginwindow` or screensaver window visible (`captureBlockReason`), and session-locked / screensaver / display-asleep from `ScreenLockStateMonitor`. When blocked the capture returns `nil` (a skipped tick, logged once as `[CapturePause]`).
   - window list or display bounds unavailable while any exclusion rule is configured: also a blocked tick (`window-list-unavailable`), because "nothing excluded" would be a guess
2. `captureWithFiltering`: no exclusions uses `CGDisplayCreateImage(displayID)`. With exclusions it first tries `CGImage(windowListFromArrayScreenBounds:)` over included layer-0 windows (only when nothing needs redaction); if that API fails it sets `arrayCaptureBroken` and permanently uses `captureWithMasking`. When redaction is needed (`forceMasking`) it takes the full-display image and replaces the **visible** (non-occluded) parts of redacted windows with a heavily blurred patch of the screen (`ExcludedWindowMasker`: blur radius 400 over the full region, plus a rounded border). Only layer-0 windows with alpha >= 1 count as covering a redacted window; window alpha cannot reveal per-pixel transparency. If the window list, geometry, blur or drawing fails, the frame is **dropped** (`nil`), never returned unmasked. Note the `CaptureConfig` doc comments still say "black placeholder pixels"; the code blurs.
3. Converts to BGRA `Data` (downscaling to `maxResolution`) and returns a `CapturedFrame` whose `FrameMetadata` carries app/window context and `redactionReason` (window name is withheld when a redaction applied).

Successfully redacted frames are **kept** (with blurred patches over the redacted regions). A dropped tick is not an error: `CaptureManager` schedules the next interval capture and recording continues. Capture covers **one display per tick** (the active/current display chosen by `CaptureManager.displayIDForCapture`); there is no `captureAllDisplays` setting in `CaptureConfig`.

### 3. Permissions

`PermissionChecker.hasScreenRecordingPermission()` uses `CGPreflightScreenCaptureAccess()` (no prompt); `requestPermission()` calls `SCShareableContent` on the main actor to trigger the prompt. `PermissionMonitor.shared` (actor with a lock-protected cache) polls Screen Recording + Accessibility and exposes `safe*` AX wrappers (`safeGetFocusedWindow`, `safeGetWindowTitle`, ...) used by `DisplayMonitor`, `DisplaySwitchMonitor` and `AppInfoProvider`. `MouseClickMonitor` uses `CGPreflightListenEventAccess()` and a listen-only tap; `CaptureManager.retryMouseClickMonitoringIfNeeded()` retries after the user grants it.

### 4. Frame deduplication (`FrameDeduplicator`)

- `computeSimilarity`: samples a uniform ~10,000-point grid of both frames and counts pixels whose R, G and B each differ by < 13 (about 5%); similarity is matching/total. Different dimensions return 0.0.
- `shouldKeepFrame(_:comparedTo:threshold:)`: keep when there is no reference, the size changed, or `similarity <= threshold`. Default threshold `CaptureConfig.defaultDeduplicationThreshold` = **0.9985**.
- `CaptureManager.shouldKeepFrameForMouseMovement` can force-keep a frame when the pointer moved.
- `computeHash` is a 64-sample channel-sum checksum (not dHash) and is not used for keep/drop decisions.
- Dedup rate depends on screen activity; do not assume a fixed ~95%.

### 5. Metadata

- `AppInfoProvider.getFrontmostAppInfo(includeBrowserURL:preferredDisplayID:)` describes the **foreground app**: its front eligible CGWindowList window on the capture display (`ForegroundWindowSelection`), then its AX focused window if that is on the display. A background process on top never supplies metadata. `CGWindowListCapture` applies the same rule to the frame's own app/window context.
- `CaptureManager.enrichFrameMetadata` fills missing fields only from a lookup of the same app; if the user switched apps in between, they stay empty.
- **URLs are window-scoped.** `BrowserURLExtractor` reads the window `BrowserWindowMatcher` identifies, not the focused one. `getURL` returns nil if the window is uncertain; `getRedactionCandidateURLs` returns all plausible URLs and is for redaction only, never attribution.
- `BrowserURLExtractor` strategy per browser (see its doc comment): Safari AXToolbar/AXTextField, Chromium AXDocument (+ `AXManualAccessibility`), Arc via AppleScript (active tab of the window with the same title; Vivaldi and app shims use the same script as a fallback), Firefox intentionally disabled, generic AXWebArea AXURL fallback. AppleScript calls go through `BrowserURLAppleScriptCoordinator` (cache, single in-flight runner per key, exponential timeout backoff, permission-denied/syntax-error cooldowns) and the `RetraceAppleScriptHelper` subprocess.

### 6. Audio (dormant)

`Capture/Audio/*` compiles as part of the `Capture` target and conforms to `AudioCaptureProtocol`, but `AudioCaptureManager` is **not constructed** anywhere: the audio lines in `App/ServiceContainer.swift` are commented out ("Release 2 only"). Nothing here runs in the shipping app. Do not enable it without the owner's explicit decision.

## Excluded apps

`CaptureConfig.excludedAppBundleIDs` defaults to an empty set; there is no built-in default exclusion list in code. Exclusion lists come from user settings.

## Error Handling

Use errors from `Shared/Models/Errors.swift` (`CaptureError.permissionDenied`, `.noDisplaysAvailable`, `.captureSessionFailed(underlying:)`). `CGWindowListCapture.captureFrame` returns `nil` rather than throwing for per-tick failures; `CaptureManager` reschedules the next interval capture.

## Testing

Tests live in `Capture/Tests` and run with `swift test --filter CaptureTests`. Scheduler tests inject a fake `ScreenCaptureBackend`, display/click monitors, `now` clock and `CaptureSchedulingConfiguration`; keep new time-dependent logic injectable the same way. `AccessibilityInspectorTest.testShowAccessibilityDataDialog` is interactive-only and skips by default.

## Dependencies

- **Output to**: STORAGE and PROCESSING via the App layer (`CapturedFrame` from `frameStream`)
- **Uses types**: `CapturedFrame`, `FrameMetadata`, `CaptureConfig`, `CaptureStatistics`, `DisplayInfo`, `ResourcePressureMonitor` (Shared)

## DO NOT

- Modify files outside `Capture/` directory
- Import from other module directories (only `Shared/`)
- Handle video encoding (STORAGE) or OCR/text extraction (PROCESSING)
- Store frames to disk
- Add a silent fail-open path around exclusion/redaction decisions without recording why
- Log window titles, URLs or matched user rules; log window IDs, bundle IDs, counts or lengths
- Wire up `Capture/Audio` without the owner's explicit decision

## Performance Targets

- Capture-to-frame latency well under 100 ms on Apple Silicon
- Deduplication comparison: a few ms per frame
- Memory: at most a few full frames held (current frame, last kept frame, stream buffer of 8); see `MemoryLedger` tags in `CaptureManager` / `CGWindowListCapture`
- CPU: mostly idle between captures

## Current Limitations

- CGWindowList has no streaming API; capture is one-shot per scheduled tick
- One display per capture tick (follows the active display)
- Private-window detection is heuristic (AX title markers + AppleScript private-mode probe)
- Audio capture is dormant

## Getting Started

1. `CaptureManager.swift`: scheduler (`CaptureTrigger`, `enqueueCapture`, `executePendingCapture`, `scheduleNextIntervalCapture`)
2. `ScreenCapture/CGWindowListCapture.swift`: `captureFrameInternal`, `computeExcludedWindowIDs`, `captureWithFiltering`, `captureWithMasking`
3. `Deduplication/FrameDeduplicator.swift`
4. `Metadata/AppInfoProvider.swift` and `Metadata/BrowserURLExtractor.swift`
5. `Tests/CaptureTriggerSchedulingTests.swift` for the scheduler contract
