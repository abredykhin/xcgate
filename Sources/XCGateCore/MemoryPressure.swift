import Darwin
import Foundation

public struct MemorySnapshot: Sendable, Equatable, Codable {
    public let pressureLevel: Int
    public let swapUsedMB: Double
    public let reclaimableMB: Int
    public let bootedSimulators: Int
    public let runningEmulators: Int
    public let targetAlreadyBooted: Bool

    public init(
        pressureLevel: Int,
        swapUsedMB: Double,
        reclaimableMB: Int,
        bootedSimulators: Int = 0,
        runningEmulators: Int = 0,
        targetAlreadyBooted: Bool = false
    ) {
        self.pressureLevel = pressureLevel
        self.swapUsedMB = swapUsedMB
        self.reclaimableMB = reclaimableMB
        self.bootedSimulators = bootedSimulators
        self.runningEmulators = runningEmulators
        self.targetAlreadyBooted = targetAlreadyBooted
    }

    public var swapUsedGB: Int {
        Int(swapUsedMB) / 1024
    }

    public var totalDevices: Int {
        bootedSimulators + runningEmulators
    }

    public var pressureLabel: String {
        switch pressureLevel {
        case 1: return "normal"
        case 2: return "warn"
        case 4: return "critical"
        default: return "level-\(pressureLevel)"
        }
    }
}

public struct MemoryGateConfig: Sendable, Equatable {
    public var hardSwapGB: Int
    public var hardSwapExplicitlySet: Bool
    public var coldSwapGB: Int
    public var softSwapGB: Int
    public var minReclaimableMB: Int
    public var maxDevices: Int
    public var bypass: Bool

    public init(
        hardSwapGB: Int = 12,
        hardSwapExplicitlySet: Bool = false,
        coldSwapGB: Int = 20,
        softSwapGB: Int = 6,
        minReclaimableMB: Int = 4096,
        maxDevices: Int = 3,
        bypass: Bool = false
    ) {
        self.hardSwapGB = hardSwapGB
        self.hardSwapExplicitlySet = hardSwapExplicitlySet
        self.coldSwapGB = coldSwapGB
        self.softSwapGB = softSwapGB
        self.minReclaimableMB = minReclaimableMB
        self.maxDevices = maxDevices
        self.bypass = bypass
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> MemoryGateConfig {
        let explicitHard = env["XCGATE_HARD_SWAP_GB"].flatMap(Int.init)
        return MemoryGateConfig(
            hardSwapGB: explicitHard ?? 12,
            hardSwapExplicitlySet: explicitHard != nil,
            coldSwapGB: env["XCGATE_COLD_SWAP_GB"].flatMap(Int.init) ?? 20,
            softSwapGB: env["XCGATE_SOFT_SWAP_GB"].flatMap(Int.init) ?? 6,
            minReclaimableMB: env["XCGATE_MIN_RECLAIMABLE_MB"].flatMap(Int.init) ?? 4096,
            maxDevices: env["XCGATE_MAX_SIMS"].flatMap(Int.init) ?? 3,
            bypass: env["XCGATE_BYPASS_MEMORY"] == "1"
        )
    }

    /// Distinguishes hot swap (under active VM pressure with scarce reclaimable RAM)
    /// from cold swap (parked inactive pages while the kernel reports normal pressure
    /// or plenty of reclaimable RAM).
    public func effectiveHardSwapGB(for snapshot: MemorySnapshot) -> Int {
        if !hardSwapExplicitlySet
            && (snapshot.pressureLevel == 1 || snapshot.reclaimableMB >= minReclaimableMB)
        {
            return coldSwapGB
        }
        return hardSwapGB
    }
}

public enum MemoryCheckKind: String, Sendable, Equatable {
    case build
    case sim
}

public enum MemoryDecision: Sendable, Equatable {
    case allow
    case warn(String)
    case deny(String)

    public var isDenied: Bool {
        if case .deny = self { return true }
        return false
    }

    public var exitCode: Int32 {
        switch self {
        case .allow, .warn: return 0
        case .deny: return 75
        }
    }

    public var label: String {
        switch self {
        case .allow: return "allow"
        case .warn: return "warn"
        case .deny: return "deny"
        }
    }

    public var message: String? {
        switch self {
        case .allow: return nil
        case .warn(let msg), .deny(let msg): return msg
        }
    }
}

public enum MemoryPressureEvaluator {
    public static func evaluate(
        snapshot: MemorySnapshot,
        config: MemoryGateConfig = MemoryGateConfig(),
        kind: MemoryCheckKind = .build,
        reapedCount: Int = 0
    ) -> MemoryDecision {
        if config.bypass {
            return .allow
        }

        let effectiveHardGB = config.effectiveHardSwapGB(for: snapshot)
        let simBudgetExceeded: Bool
        switch kind {
        case .sim:
            simBudgetExceeded = !snapshot.targetAlreadyBooted && snapshot.totalDevices >= config.maxDevices
        case .build:
            simBudgetExceeded = snapshot.totalDevices > config.maxDevices
        }

        if snapshot.pressureLevel < 4
            && snapshot.swapUsedGB < config.softSwapGB
            && snapshot.swapUsedGB < effectiveHardGB
            && !simBudgetExceeded
        {
            return .allow
        }

        let heldHint =
            "Every running device is actively leased, held by a host process, or used recently "
            + "(iOS sims: \(snapshot.bootedSimulators), Android emulators: \(snapshot.runningEmulators)). "
            + "Inspect active leases with `xcgate status` or shut down idle devices with `xcgate reap --apply`."

        if snapshot.pressureLevel >= 4 || snapshot.swapUsedGB >= effectiveHardGB {
            let reason =
                "Memory critical: \(snapshot.swapUsedGB)GB swapped out (\(snapshot.reclaimableMB)MB reclaimable RAM), "
                + "kernel pressure level \(snapshot.pressureLevel) (\(snapshot.pressureLabel)), "
                + "threshold \(effectiveHardGB)GB. Reaped \(reapedCount) idle simulator(s); "
                + "\(snapshot.totalDevices) device(s) still running. "
                + "Starting now will thrash every concurrent session. \(heldHint) "
                + "Retry once memory recovers, or set XCGATE_BYPASS_MEMORY=1 to override."
            return .deny(reason)
        }

        if kind == .sim && simBudgetExceeded {
            let reason =
                "Device budget full: \(snapshot.totalDevices)/\(config.maxDevices) devices already running "
                + "(\(snapshot.bootedSimulators) iOS sim(s), \(snapshot.runningEmulators) Android emulator(s)) "
                + "after reaping \(reapedCount) idle simulator(s). \(heldHint)"
            return .deny(reason)
        }

        var message =
            "Memory pressure: \(snapshot.swapUsedGB)GB swapped out (\(snapshot.reclaimableMB)MB reclaimable RAM), "
            + "kernel pressure level \(snapshot.pressureLevel) (\(snapshot.pressureLabel)). "
            + "Reaped \(reapedCount) idle simulator(s); \(snapshot.totalDevices) device(s) running "
            + "(budget: \(config.maxDevices))."
        if snapshot.totalDevices > config.maxDevices {
            message += " \(heldHint)"
        }
        return .warn(message)
    }
}

public enum MemoryPressureMonitor {
    /// Reads live macOS memory metrics directly via Darwin syscalls without spawning subprocesses,
    /// supporting `XCGATE_TEST_*` environment overrides for deterministic testing.
    public static func readSnapshot(
        targetUDID: String? = nil,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MemorySnapshot {
        let pressureLevel = environment["XCGATE_TEST_PRESSURE_LEVEL"].flatMap(Int.init)
            ?? readKernelPressureLevel()

        let swapUsedMB = environment["XCGATE_TEST_SWAP_MB"].flatMap(Double.init)
            ?? readSwapUsedMB()

        let reclaimableMB = environment["XCGATE_TEST_RECLAIMABLE_MB"].flatMap(Int.init)
            ?? readReclaimableMB()

        let bootedSimulators: Int
        let runningEmulators: Int
        let targetAlreadyBooted: Bool

        if let testSims = environment["XCGATE_TEST_SIMS"].flatMap(Int.init) {
            bootedSimulators = testSims
            runningEmulators = environment["XCGATE_TEST_EMUS"].flatMap(Int.init) ?? 0
            targetAlreadyBooted = environment["XCGATE_TEST_TARGET_BOOTED"] == "1"
        } else {
            let deviceCounts = countRunningDevices(targetUDID: targetUDID, environment: environment)
            bootedSimulators = deviceCounts.iosSims
            runningEmulators = deviceCounts.androidEmulators
            targetAlreadyBooted = deviceCounts.targetAlreadyBooted
        }

        return MemorySnapshot(
            pressureLevel: pressureLevel,
            swapUsedMB: swapUsedMB,
            reclaimableMB: reclaimableMB,
            bootedSimulators: bootedSimulators,
            runningEmulators: runningEmulators,
            targetAlreadyBooted: targetAlreadyBooted
        )
    }

    public static func readKernelPressureLevel() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        let rc = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return rc == 0 ? Int(level) : 1
    }

    public static func readSwapUsedMB() -> Double {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        let rc = sysctlbyname("vm.swapusage", &usage, &size, nil, 0)
        guard rc == 0 else { return 0 }
        return Double(usage.xsu_used) / (1024.0 * 1024.0)
    }

    public static func readReclaimableMB() -> Int {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(
            MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size
        )
        let host = mach_host_self()
        let result = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(host, HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }

        var pageSize: vm_size_t = 0
        if host_page_size(host, &pageSize) != KERN_SUCCESS || pageSize == 0 {
            pageSize = 16384
        }

        let reclaimablePages =
            UInt64(stats.free_count)
            + UInt64(stats.inactive_count)
            + UInt64(stats.speculative_count)
        return Int((reclaimablePages * UInt64(pageSize)) / (1024 * 1024))
    }

    /// Parses `sysctl -n vm.swapusage` output and returns swap used in MB.
    /// Deliberately ignores `total` because macOS grows swap files dynamically on demand,
    /// making `used / total` ratio meaningless.
    public static func parseSwapUsage(_ output: String) -> Double? {
        guard let usedRange = output.range(of: "used = ") else { return nil }
        let tail = output[usedRange.upperBound...]
        var numberChars = ""
        var unitChar: Character?
        for ch in tail {
            if ch.isNumber || ch == "." {
                numberChars.append(ch)
            } else if ch == "M" || ch == "G" || ch == "K" {
                unitChar = ch
                break
            } else if !numberChars.isEmpty {
                break
            }
        }
        guard let value = Double(numberChars) else { return nil }
        switch unitChar {
        case "G": return value * 1024.0
        case "K": return value / 1024.0
        default: return value
        }
    }

    /// Parses `vm_stat` output and returns reclaimable RAM (`free + inactive + speculative`) in MB.
    public static func parseVMStat(_ output: String) -> Int? {
        var pageSize: UInt64 = 16384
        var reclaimablePages: UInt64 = 0
        var sawMetric = false

        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.contains("page size of ") {
                if let start = trimmed.range(of: "page size of ")?.upperBound {
                    let digits = trimmed[start...].prefix { $0.isNumber }
                    if let parsed = UInt64(digits), parsed > 0 {
                        pageSize = parsed
                    }
                }
                continue
            }

            if trimmed.hasPrefix("Pages free:")
                || trimmed.hasPrefix("Pages inactive:")
                || trimmed.hasPrefix("Pages speculative:")
            {
                if let colon = trimmed.firstIndex(of: ":") {
                    let digits = trimmed[trimmed.index(after: colon)...].filter(\.isNumber)
                    if let count = UInt64(digits) {
                        reclaimablePages += count
                        sawMetric = true
                    }
                }
            }
        }

        guard sawMetric else { return nil }
        return Int((reclaimablePages * pageSize) / (1024 * 1024))
    }

    private static func countRunningDevices(
        targetUDID: String?,
        environment: [String: String]
    ) -> (iosSims: Int, androidEmulators: Int, targetAlreadyBooted: Bool) {
        let simctlResult: ProcessResult
        if let customSimctl = environment["XCGATE_SIMCTL_BIN"], !customSimctl.isEmpty {
            simctlResult = ProcessRunner.run(executable: customSimctl, arguments: ["list", "devices"])
        } else {
            simctlResult = ProcessRunner.run(
                executable: "/usr/bin/xcrun",
                arguments: ["simctl", "list", "devices"]
            )
        }

        let bootedLines = simctlResult.stdout
            .split(whereSeparator: \.isNewline)
            .filter { $0.localizedCaseInsensitiveContains("(Booted)") }

        var targetBooted = false
        if let targetUDID, !targetUDID.isEmpty {
            targetBooted = bootedLines.contains { $0.localizedCaseInsensitiveContains(targetUDID) }
        }

        let emuResult = ProcessRunner.run(executable: "/usr/bin/pgrep", arguments: ["-fc", "qemu-system"])
        let emus = Int(emuResult.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0

        return (bootedLines.count, max(0, emus), targetBooted)
    }
}

public struct DoctorReport: Sendable, Codable {
    public let version: String
    public let stateDir: String
    public let snapshot: MemorySnapshot
    public let effectiveHardSwapGB: Int
    public let softSwapGB: Int
    public let maxDevices: Int
    public let buildDecision: String
    public let simDecision: String
    public let notes: [String]

    public static func generate(
        config: MemoryGateConfig = MemoryGateConfig.fromEnvironment(),
        stateDir: String = ProcessInfo.processInfo.environment["XCGATE_STATE_DIR"] ?? "/tmp/xcgate",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> DoctorReport {
        let snapshot = MemoryPressureMonitor.readSnapshot(environment: environment)
        let buildEval = MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .build)
        let simEval = MemoryPressureEvaluator.evaluate(snapshot: snapshot, config: config, kind: .sim)
        var notes: [String] = []
        if let msg = buildEval.message {
            notes.append("build: \(msg)")
        }
        if let msg = simEval.message, msg != buildEval.message {
            notes.append("sim: \(msg)")
        }
        return DoctorReport(
            version: XCGateVersion.current,
            stateDir: stateDir,
            snapshot: snapshot,
            effectiveHardSwapGB: config.effectiveHardSwapGB(for: snapshot),
            softSwapGB: config.softSwapGB,
            maxDevices: config.maxDevices,
            buildDecision: buildEval.label,
            simDecision: simEval.label,
            notes: notes
        )
    }

    public func formattedText() -> String {
        let swapGBFormatted = String(format: "%.2f", snapshot.swapUsedMB / 1024.0)
        let swapMode = effectiveHardSwapGB > 12 ? "cold-swap cap" : "hot-swap cap"
        var lines: [String] = [
            "xcgate \(version)",
            "State directory:    \(stateDir)",
            "VM pressure:        level \(snapshot.pressureLevel) (\(snapshot.pressureLabel))",
            "Swap used:          \(swapGBFormatted) GB (soft \(softSwapGB) GB, hard \(effectiveHardSwapGB) GB [\(swapMode)])",
            "Reclaimable RAM:    \(snapshot.reclaimableMB) MB",
            "Running devices:    \(snapshot.totalDevices)/\(maxDevices) (iOS sims: \(snapshot.bootedSimulators), Android emus: \(snapshot.runningEmulators))",
            "Build gate:         \(buildDecision)",
            "Simulator gate:     \(simDecision)",
        ]
        if !notes.isEmpty {
            lines.append("")
            for note in notes {
                lines.append("Note: \(note)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
