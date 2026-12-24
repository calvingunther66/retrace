import Foundation
import Darwin
import os

// MARK: - Launch Trace

/// Records a timeline of app-launch phases plus the machine's state around them, so slow
/// boots (especially the first launch after the whole Mac restarts) can be attributed to a
/// specific step or to system contention instead of guessed at.
///
/// - The clock starts at *process exec* (via `sysctl`), so pre-`main` work such as dyld and
///   static init shows up as the offset of the first mark.
/// - Each `mark` records its offset, the time since the previous mark, and whether it ran
///   on the main thread. It also emits an `OSSignposter` event for Instruments.
/// - A launch context block records how the app was started (parent process, login item vs
///   user, seconds since the Mac booted) so reboot launches are easy to pick out.
/// - Machine snapshots (load, free memory, memory pressure, thermal state, own footprint and
///   CPU, busiest other processes) are taken at fixed offsets across the observation window,
///   showing whether the Mac itself was busy settling after boot.
/// - A main-thread stall monitor records stalls over 150ms for the whole observation window;
///   `MainThreadWatchdog` can't see these because it only starts after the coordinator is up.
/// - The report is written to `~/Library/Logs/Retrace/launch/launch-<timestamp>.json` off the
///   main thread: once at `finish` (ready) and again when the observation window closes, so a
///   quit mid-window still leaves a usable file. The newest `maxRetainedTraces` are kept.
///
/// Measurement only: nothing here changes launch behavior.
public final class LaunchTrace: @unchecked Sendable {
    public static let shared = LaunchTrace()

    public struct Mark: Codable, Sendable {
        public let phase: String
        /// Milliseconds since process exec.
        public let tMs: Double
        /// Milliseconds since the previous mark.
        public let sincePreviousMs: Double
        public let onMainThread: Bool
    }

    public struct Stall: Codable, Sendable {
        public let startMs: Double
        public let durationMs: Double
        /// Last phase marked or activity label set before the stall began.
        public let during: String
    }

    public struct Snapshot: Codable, Sendable {
        public let tMs: Double
        public let load1: Double
        public let load5: Double
        public let freeMemoryMB: Double
        /// kern.memorystatus_vm_pressure_level: 1 normal, 2 warn, 4 critical.
        public let memoryPressureLevel: Int
        public let thermalState: String
        public let lowPowerMode: Bool
        public let ownFootprintMB: Double
        public let ownCPUSeconds: Double
        /// Busiest processes by CPU at this instant, "pcpu% rssMB name".
        public let busiestProcesses: [String]
    }

    public struct Context: Codable, Sendable {
        public let secondsSinceBootAtLaunch: Double
        /// True when the Mac booted within `bootLaunchWindowSeconds` of this launch.
        public let isPostBootLaunch: Bool
        public let parentPID: Int32
        public let parentName: String
        public let launchServiceName: String
        public let physicalMemoryGB: Double
        public let activeProcessors: Int
        public let onBattery: Bool?
        public let thermalStateAtLaunch: String
        public let lowPowerModeAtLaunch: Bool
    }

    private struct Report: Codable {
        let launchedAt: String
        let appVersion: String
        let readyReason: String?
        let observationComplete: Bool
        let context: Context
        let preMainMs: Double
        let readyMs: Double?
        let observedMs: Double
        let marks: [Mark]
        let mainThreadStalls: [Stall]
        let snapshots: [Snapshot]
    }

    public static let launchDirectory = NSHomeDirectory() + "/Library/Logs/Retrace/launch"
    private static let maxRetainedTraces = 20
    private static let stallThresholdMs: Double = 150
    private static let bootLaunchWindowSeconds: Double = 15 * 60
    /// How long after launch the trace keeps watching for stalls and sampling the machine.
    private static let observationWindowSeconds: Double = 120
    private static let snapshotOffsetsSeconds: [Double] = [0, 5, 15, 30, 60, 120]
    private static let signposter = OSSignposter(subsystem: "io.retrace.app", category: "launch")

    private let lock = NSLock()
    private let processStart: Date
    private let preMainMs: Double
    private let monotonicOrigin: UInt64
    private var marks: [Mark] = []
    private var stalls: [Stall] = []
    private var snapshots: [Snapshot] = []
    private var lastMarkMs: Double
    private var readyReason: String?
    private var readyMs: Double?
    private var isComplete = false
    private var activity = "idle"
    private var lastBeatNanos: UInt64
    private var monitorStarted = false
    private var heartbeatTimer: DispatchSourceTimer?
    private var launchContext: Context?

    private init() {
        let now = Date()
        let start = Self.processStartDate() ?? now
        processStart = start
        preMainMs = max(0, now.timeIntervalSince(start) * 1000)
        monotonicOrigin = DispatchTime.now().uptimeNanoseconds
        lastMarkMs = preMainMs
        lastBeatNanos = monotonicOrigin
    }

    // MARK: - Public API

    /// Record that `phase` just completed. Safe to call from any thread or actor.
    public static func mark(_ phase: String) {
        shared.recordMark(phase)
    }

    /// Label what the app is doing right now (e.g. "timeline.open"). Watchdog and launch
    /// stall reports include the latest label so a stall is attributable.
    public static func setActivity(_ label: String) {
        shared.lock.lock()
        shared.activity = label
        shared.lock.unlock()
    }

    public static var currentActivity: String {
        shared.lock.lock()
        defer { shared.lock.unlock() }
        return shared.activity
    }

    /// Start the trace: launch context, stall monitor, machine snapshots. Call once, as early
    /// as possible in `applicationDidFinishLaunching`.
    public static func beginLaunch() {
        shared.startObservation()
        shared.recordMark("trace.begin")
    }

    /// The app is usable (UI reachable). The report is written now and again when the
    /// observation window closes. Later calls are ignored.
    public static func finish(reason: String) {
        shared.markReady(reason: reason)
    }

    // MARK: - Marks

    private func elapsedMs() -> Double {
        let delta = DispatchTime.now().uptimeNanoseconds - monotonicOrigin
        return preMainMs + Double(delta) / 1_000_000
    }

    private func recordMark(_ phase: String) {
        let onMain = Thread.isMainThread
        let t = elapsedMs()

        lock.lock()
        guard !isComplete else {
            lock.unlock()
            return
        }
        let mark = Mark(
            phase: phase,
            tMs: t,
            sincePreviousMs: t - lastMarkMs,
            onMainThread: onMain
        )
        lastMarkMs = t
        marks.append(mark)
        activity = phase
        lock.unlock()

        Self.signposter.emitEvent("launch.mark", "\(phase, privacy: .public)")
        Log.recordLatency(
            "launch.\(phase)",
            valueMs: mark.sincePreviousMs,
            category: .app,
            summaryEvery: 1_000_000,
            warningThresholdMs: 750
        )
    }

    private func markReady(reason: String) {
        recordMark("launch.ready:\(reason)")

        lock.lock()
        guard readyReason == nil else {
            lock.unlock()
            return
        }
        readyReason = reason
        readyMs = elapsedMs()
        lock.unlock()

        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.persist(complete: false)
        }
    }

    // MARK: - Observation (stall monitor + machine snapshots)

    private func startObservation() {
        lock.lock()
        guard !monitorStarted else {
            lock.unlock()
            return
        }
        monitorStarted = true
        lock.unlock()

        // Main-thread heartbeat; the monitor thread compares against it.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.lastBeatNanos = DispatchTime.now().uptimeNanoseconds
            self.lock.unlock()
        }
        timer.resume()
        lock.lock()
        heartbeatTimer = timer
        lock.unlock()

        let stallThread = Thread { [weak self] in
            self?.stallMonitorLoop()
        }
        stallThread.name = "retrace.launch-stall-monitor"
        stallThread.qualityOfService = .utility
        stallThread.start()

        // Context and snapshots are gathered off the launching thread so they never delay it.
        let snapshotThread = Thread { [weak self] in
            self?.snapshotLoop()
        }
        snapshotThread.name = "retrace.launch-snapshots"
        snapshotThread.qualityOfService = .utility
        snapshotThread.start()
    }

    private func stallMonitorLoop() {
        var stallStartNanos: UInt64?
        var stallDuring = ""
        let deadline = monotonicOrigin + UInt64(Self.observationWindowSeconds * 1_000_000_000)

        while true {
            Thread.sleep(forTimeInterval: 0.05)

            lock.lock()
            let now = DispatchTime.now().uptimeNanoseconds
            if now >= deadline {
                if let start = stallStartNanos {
                    appendStallLocked(startNanos: start, endNanos: now, during: stallDuring)
                }
                lock.unlock()
                return
            }
            let sinceBeatMs = Double(now &- lastBeatNanos) / 1_000_000

            if sinceBeatMs > Self.stallThresholdMs {
                if stallStartNanos == nil {
                    stallStartNanos = lastBeatNanos
                    stallDuring = activity
                }
            } else if let start = stallStartNanos {
                appendStallLocked(startNanos: start, endNanos: lastBeatNanos, during: stallDuring)
                stallStartNanos = nil
            }
            lock.unlock()
        }
    }

    private func appendStallLocked(startNanos: UInt64, endNanos: UInt64, during: String) {
        let durationMs = Double(endNanos &- startNanos) / 1_000_000
        guard durationMs > Self.stallThresholdMs else { return }
        let startMs = preMainMs + Double(startNanos &- monotonicOrigin) / 1_000_000
        stalls.append(Stall(startMs: startMs, durationMs: durationMs, during: during))
    }

    private func snapshotLoop() {
        let context = Self.captureContext(secondsSinceExec: preMainMs / 1000)
        lock.lock()
        launchContext = context
        lock.unlock()

        Log.info(
            "[LAUNCH] context postBoot=\(context.isPostBootLaunch) secondsSinceBoot=\(Int(context.secondsSinceBootAtLaunch)) parent=\(context.parentName)(\(context.parentPID)) service=\(context.launchServiceName) thermal=\(context.thermalStateAtLaunch) lowPower=\(context.lowPowerModeAtLaunch) battery=\(context.onBattery.map(String.init) ?? "unknown")",
            category: .app
        )

        for offset in Self.snapshotOffsetsSeconds {
            let targetMs = preMainMs + offset * 1000
            let waitMs = targetMs - elapsedMs()
            if waitMs > 0 { Thread.sleep(forTimeInterval: waitMs / 1000) }

            let snapshot = Self.captureSnapshot(tMs: elapsedMs())
            lock.lock()
            snapshots.append(snapshot)
            lock.unlock()
        }

        // Observation window closed: stop the heartbeat and write the final report.
        Thread.sleep(forTimeInterval: 0.3)
        lock.lock()
        isComplete = true
        let timer = heartbeatTimer
        heartbeatTimer = nil
        lock.unlock()
        timer?.cancel()
        persist(complete: true)
    }

    // MARK: - Machine state

    private static func captureContext(secondsSinceExec: Double) -> Context {
        let info = ProcessInfo.processInfo
        let secondsSinceBoot = secondsSinceBootNow() - secondsSinceExec
        let ppid = getppid()
        return Context(
            secondsSinceBootAtLaunch: max(0, secondsSinceBoot),
            isPostBootLaunch: secondsSinceBoot >= 0 && secondsSinceBoot < bootLaunchWindowSeconds,
            parentPID: ppid,
            parentName: processName(pid: ppid),
            launchServiceName: info.environment["XPC_SERVICE_NAME"] ?? "none",
            physicalMemoryGB: Double(info.physicalMemory) / 1_073_741_824,
            activeProcessors: info.activeProcessorCount,
            onBattery: isOnBattery(),
            thermalStateAtLaunch: thermalDescription(info.thermalState),
            lowPowerModeAtLaunch: info.isLowPowerModeEnabled
        )
    }

    private static func secondsSinceBootNow() -> Double {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return -1 }
        let boot = Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
        return Date().timeIntervalSince1970 - boot
    }

    private static func processName(pid: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 1024)
        let length = proc_name(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : "unknown"
    }

    private static func isOnBattery() -> Bool? {
        // pmset is cheap and avoids linking IOKit into Shared. Absent on desktops → nil.
        guard let output = run("/usr/bin/pmset", ["-g", "batt"], maxLines: 2) else { return nil }
        let text = output.joined(separator: " ")
        if text.contains("Battery Power") { return true }
        if text.contains("AC Power") { return false }
        return nil
    }

    private static func thermalDescription(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func captureSnapshot(tMs: Double) -> Snapshot {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)

        var pressure: Int32 = 0
        var pressureSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0)

        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000

        let info = ProcessInfo.processInfo
        let busiest = run("/bin/ps", ["-Aceo", "pcpu,rss,comm", "-r"], maxLines: 7)?
            .dropFirst() // header
            .map { line -> String in
                let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
                guard parts.count == 3, let rssKB = Double(parts[1]) else { return line }
                return "\(parts[0])% \(Int(rssKB / 1024))MB \(parts[2])"
            } ?? []

        return Snapshot(
            tMs: tMs,
            load1: loads[0],
            load5: loads[1],
            freeMemoryMB: freeMemoryMB(),
            memoryPressureLevel: Int(pressure),
            thermalState: thermalDescription(info.thermalState),
            lowPowerMode: info.isLowPowerModeEnabled,
            ownFootprintMB: ownFootprintMB(),
            ownCPUSeconds: cpu,
            busiestProcesses: Array(busiest)
        )
    }

    private static func freeMemoryMB() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        let pages = Double(stats.free_count) + Double(stats.inactive_count)
        return pages * Double(vm_kernel_page_size) / 1_048_576
    }

    private static func ownFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// Run a short-lived system tool and return its first `maxLines` lines. Used only on the
    /// snapshot thread, never on main.
    private static func run(_ path: String, _ arguments: [String], maxLines: Int) -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return Array(text.split(separator: "\n").prefix(maxLines).map(String.init))
    }

    // MARK: - Persistence

    private func persist(complete: Bool) {
        lock.lock()
        guard let context = launchContext else {
            lock.unlock()
            return
        }
        let report = Report(
            launchedAt: ISO8601DateFormatter().string(from: processStart),
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            readyReason: readyReason,
            observationComplete: complete,
            context: context,
            preMainMs: preMainMs,
            readyMs: readyMs,
            observedMs: elapsedMs(),
            marks: marks,
            mainThreadStalls: stalls,
            snapshots: snapshots
        )
        lock.unlock()

        do {
            let fm = FileManager.default
            try fm.createDirectory(atPath: Self.launchDirectory, withIntermediateDirectories: true)

            let stamp = ISO8601DateFormatter().string(from: processStart)
                .replacingOccurrences(of: ":", with: "-")
            let boot = report.context.isPostBootLaunch ? "-postboot" : ""
            let url = URL(fileURLWithPath: Self.launchDirectory)
                .appendingPathComponent("launch-\(stamp)\(boot).json")

            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: url, options: .atomic)

            let existing = try fm.contentsOfDirectory(atPath: Self.launchDirectory)
                .filter { $0.hasPrefix("launch-") && $0.hasSuffix(".json") }
                .sorted()
            if existing.count > Self.maxRetainedTraces {
                for name in existing.prefix(existing.count - Self.maxRetainedTraces) {
                    try? fm.removeItem(atPath: Self.launchDirectory + "/" + name)
                }
            }

            Log.info(
                "[LAUNCH] trace written complete=\(complete) readyMs=\(report.readyMs.map { String(Int($0)) } ?? "pending") stalls=\(report.mainThreadStalls.count) path=\(url.path)",
                category: .app
            )
        } catch {
            Log.warning("[LAUNCH] failed to write launch trace: \(error.localizedDescription)", category: .app)
        }
    }

    // MARK: - Process start time

    private static func processStartDate() -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000)
    }
}
