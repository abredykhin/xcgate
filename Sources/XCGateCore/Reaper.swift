import Foundation

public struct SimReaperConfig: Sendable, Equatable {
    public var simDevicesDir: String
    public var poolDir: String
    public var idleMinutes: Int
    public var poolIdleMinutes: Int
    public var keepNewest: Int
    public var apply: Bool
    public var aggressive: Bool
    public var simctlPath: String?

    public init(
        simDevicesDir: String = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices"),
        poolDir: String = "/tmp/xcgate/sim-pool",
        idleMinutes: Int = 30,
        poolIdleMinutes: Int = 5,
        keepNewest: Int = 0,
        apply: Bool = false,
        aggressive: Bool = false,
        simctlPath: String? = nil
    ) {
        self.simDevicesDir = simDevicesDir
        self.poolDir = poolDir
        self.idleMinutes = max(0, idleMinutes)
        self.poolIdleMinutes = max(0, poolIdleMinutes)
        self.keepNewest = max(0, keepNewest)
        self.apply = apply
        self.aggressive = aggressive
        self.simctlPath = simctlPath
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment,
        apply: Bool = false,
        aggressive: Bool = false
    ) -> SimReaperConfig {
        let stateDir = env["XCGATE_STATE_DIR"] ?? "/tmp/xcgate"
        let poolDir = env["XCGATE_SIM_POOL_DIR"]
            ?? (stateDir as NSString).appendingPathComponent("sim-pool")
        let simDevicesDir = env["XCGATE_SIM_DEVICES_DIR"]
            ?? (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        return SimReaperConfig(
            simDevicesDir: simDevicesDir,
            poolDir: poolDir,
            idleMinutes: env["XCGATE_IDLE_MINUTES"].flatMap(Int.init) ?? 30,
            poolIdleMinutes: env["XCGATE_POOL_IDLE_MINUTES"].flatMap(Int.init) ?? 5,
            keepNewest: env["XCGATE_KEEP_NEWEST"].flatMap(Int.init) ?? 0,
            apply: apply,
            aggressive: aggressive,
            simctlPath: env["XCGATE_SIMCTL_BIN"]
        )
    }

    public var effectiveIdleMinutes: Int {
        aggressive ? min(idleMinutes, 5) : idleMinutes
    }

    public var effectivePoolIdleMinutes: Int {
        aggressive ? 0 : poolIdleMinutes
    }
}

public struct ReapAction: Sendable, Equatable {
    public enum Decision: String, Sendable, Equatable {
        case spare
        case stop
    }

    public let udid: String
    public let name: String
    public let decision: Decision
    public let reason: String

    public init(udid: String, name: String, decision: Decision, reason: String) {
        self.udid = udid
        self.name = name
        self.decision = decision
        self.reason = reason
    }
}

public struct ReapReport: Sendable, Equatable {
    public let apply: Bool
    public let aggressive: Bool
    public let effectiveIdleMinutes: Int
    public let actions: [ReapAction]
    public let stoppedCount: Int

    public func formattedText() -> String {
        if actions.isEmpty {
            return "No booted simulators."
        }
        var mode = apply ? "apply" : "dry run - pass --apply to act"
        if aggressive {
            mode += ", aggressive"
        }
        var lines: [String] = [
            "=== Reap idle simulators (\(mode)) - idle threshold \(effectiveIdleMinutes)m ===",
        ]
        for action in actions {
            switch action.decision {
            case .spare:
                lines.append("  SPARE (\(action.reason))  \(action.name)")
            case .stop:
                lines.append("  STOP  \(action.name)  (\(action.reason))")
            }
        }
        lines.append("")
        if apply {
            lines.append("Shut down \(stoppedCount) simulator(s).")
        } else {
            let candidates = actions.filter { $0.decision == .stop }.count
            lines.append(
                "Nothing was stopped (\(candidates) candidate(s)). Re-run with --apply to act on the list above."
            )
        }
        return lines.joined(separator: "\n")
    }
}

public struct SimReaper: Sendable {
    public let config: SimReaperConfig
    public let simctl: SimctlClient
    public let pool: SimLeasePool

    public init(config: SimReaperConfig = SimReaperConfig.fromEnvironment()) {
        self.config = config
        self.simctl = SimctlClient(customBinaryPath: config.simctlPath)
        self.pool = SimLeasePool(
            config: SimLeaseConfig(poolDir: config.poolDir, simctlPath: config.simctlPath)
        )
    }

    /// Computes the newest modification time across real human/session activity signals only.
    /// Deliberately ignores `data/tmp` and `data/Library/Caches` because idle CoreSimulator
    /// daemons touch those directories every few minutes.
    public func activityDate(forUDID udid: String) -> Date {
        let deviceDir = (config.simDevicesDir as NSString).appendingPathComponent(udid)
        let candidates = [
            pool.releasedMarkerPath(udid),
            (deviceDir as NSString).appendingPathComponent(".xcgate-heartbeat"),
            (deviceDir as NSString).appendingPathComponent("data/Containers/Bundle/Application"),
            (deviceDir as NSString).appendingPathComponent("device.plist"),
        ]

        var newest = Date(timeIntervalSince1970: 0)
        for path in candidates {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path),
               let mtime = attrs[.modificationDate] as? Date,
               mtime > newest
            {
                newest = mtime
            }
        }
        return newest
    }

    public func reap(
        now: Date = Date(),
        hostProcessCommands: [String]? = nil,
        simulatorGUIOpen: Bool? = nil
    ) -> ReapReport {
        let booted = simctl.bootedDevices()
        let effIdle = config.effectiveIdleMinutes
        let effPoolIdle = config.effectivePoolIdleMinutes

        if booted.isEmpty {
            return ReapReport(
                apply: config.apply,
                aggressive: config.aggressive,
                effectiveIdleMinutes: effIdle,
                actions: [],
                stoppedCount: 0
            )
        }

        let hostCmds = hostProcessCommands ?? Self.readHostProcessCommands()
        let guiOpen = simulatorGUIOpen ?? Self.isSimulatorGUIOpen()

        let ranked: [(device: SimctlDevice, lastActivity: Date)] = booted
            .map { ($0, activityDate(forUDID: $0.udid)) }
            .sorted { lhs, rhs in
                if lhs.lastActivity != rhs.lastActivity {
                    return lhs.lastActivity > rhs.lastActivity
                }
                return lhs.device.udid < rhs.device.udid
            }

        let idleCutoff = now.addingTimeInterval(-Double(effIdle * 60))
        let poolCutoff = now.addingTimeInterval(-Double(effPoolIdle * 60))

        var actions: [ReapAction] = []
        var stoppedCount = 0

        for (offset, entry) in ranked.enumerated() {
            let idx = offset + 1
            let dev = entry.device
            let ageMinutes = max(0, Int(now.timeIntervalSince(entry.lastActivity) / 60.0))

            if pool.isLeased(udid: dev.udid) {
                actions.append(ReapAction(udid: dev.udid, name: dev.name, decision: .spare, reason: "active lease"))
                continue
            }

            if hostCmds.contains(where: { $0.localizedCaseInsensitiveContains(dev.udid) }) {
                actions.append(
                    ReapAction(udid: dev.udid, name: dev.name, decision: .spare, reason: "host process holds it")
                )
                continue
            }

            let leaseFile = pool.leaseMetadataPath(dev.udid)
            if FileManager.default.fileExists(atPath: leaseFile) {
                actions.append(ReapAction(udid: dev.udid, name: dev.name, decision: .stop, reason: "lease holder died"))
                if config.apply {
                    if simctl.shutdown(udid: dev.udid) {
                        stoppedCount += 1
                    }
                    try? FileManager.default.removeItem(atPath: leaseFile)
                }
                continue
            }

            if idx <= config.keepNewest {
                actions.append(
                    ReapAction(udid: dev.udid, name: dev.name, decision: .spare, reason: "newest \(idx)/\(config.keepNewest)")
                )
                continue
            }

            if dev.name.hasPrefix(DeviceSelector.poolNamePrefix) {
                if effPoolIdle > 0 && entry.lastActivity > poolCutoff {
                    actions.append(
                        ReapAction(
                            udid: dev.udid,
                            name: dev.name,
                            decision: .spare,
                            reason: "pool sim active \(ageMinutes)m ago"
                        )
                    )
                    continue
                }
                actions.append(
                    ReapAction(
                        udid: dev.udid,
                        name: dev.name,
                        decision: .stop,
                        reason: "unleased pool sim, idle \(ageMinutes)m"
                    )
                )
                if config.apply && simctl.shutdown(udid: dev.udid) {
                    stoppedCount += 1
                }
                continue
            }

            let effectiveCutoff = (guiOpen && !config.aggressive)
                ? now.addingTimeInterval(-Double(effIdle * 2 * 60))
                : idleCutoff

            if entry.lastActivity > effectiveCutoff {
                actions.append(
                    ReapAction(udid: dev.udid, name: dev.name, decision: .spare, reason: "active \(ageMinutes)m ago")
                )
                continue
            }

            actions.append(
                ReapAction(udid: dev.udid, name: dev.name, decision: .stop, reason: "idle \(ageMinutes)m")
            )
            if config.apply && simctl.shutdown(udid: dev.udid) {
                stoppedCount += 1
            }
        }

        return ReapReport(
            apply: config.apply,
            aggressive: config.aggressive,
            effectiveIdleMinutes: effIdle,
            actions: actions,
            stoppedCount: stoppedCount
        )
    }

    private static func readHostProcessCommands() -> [String] {
        let res = ProcessRunner.run(executable: "/bin/ps", arguments: ["-Ao", "command="])
        guard res.exitCode == 0 else { return [] }
        return res.stdout
            .split(whereSeparator: \.isNewline)
            .map(String.init)
            .filter { !$0.contains("/Devices/") }
    }

    private static func isSimulatorGUIOpen() -> Bool {
        ProcessRunner.run(executable: "/usr/bin/pgrep", arguments: ["-x", "Simulator"]).exitCode == 0
    }
}

public struct DiskCleanerConfig: Sendable, Equatable {
    public var derivedDataDir: String
    public var simDevicesDir: String
    public var poolDir: String
    public var derivedDataAgeDays: Int
    public var simAgeDays: Int
    public var activeMinutes: Int
    public var apply: Bool
    public var simctlPath: String?

    public init(
        derivedDataDir: String = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/Xcode/DerivedData"),
        simDevicesDir: String = (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices"),
        poolDir: String = "/tmp/xcgate/sim-pool",
        derivedDataAgeDays: Int = 1,
        simAgeDays: Int = 7,
        activeMinutes: Int = 360,
        apply: Bool = false,
        simctlPath: String? = nil
    ) {
        self.derivedDataDir = derivedDataDir
        self.simDevicesDir = simDevicesDir
        self.poolDir = poolDir
        self.derivedDataAgeDays = max(0, derivedDataAgeDays)
        self.simAgeDays = max(0, simAgeDays)
        self.activeMinutes = max(0, activeMinutes)
        self.apply = apply
        self.simctlPath = simctlPath
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment,
        apply: Bool = false
    ) -> DiskCleanerConfig {
        let stateDir = env["XCGATE_STATE_DIR"] ?? "/tmp/xcgate"
        let poolDir = env["XCGATE_SIM_POOL_DIR"]
            ?? (stateDir as NSString).appendingPathComponent("sim-pool")
        let ddDir = env["XCGATE_DERIVED_DATA_DIR"]
            ?? (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/Xcode/DerivedData")
        let simDir = env["XCGATE_SIM_DEVICES_DIR"]
            ?? (NSHomeDirectory() as NSString)
            .appendingPathComponent("Library/Developer/CoreSimulator/Devices")
        return DiskCleanerConfig(
            derivedDataDir: ddDir,
            simDevicesDir: simDir,
            poolDir: poolDir,
            derivedDataAgeDays: env["XCGATE_DD_AGE_DAYS"].flatMap(Int.init) ?? 1,
            simAgeDays: env["XCGATE_SIM_AGE_DAYS"].flatMap(Int.init) ?? 7,
            activeMinutes: env["XCGATE_ACTIVE_MINUTES"].flatMap(Int.init) ?? 360,
            apply: apply,
            simctlPath: env["XCGATE_SIMCTL_BIN"]
        )
    }
}

public struct CleanCandidate: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case derivedData
        case ephemeralSimulator
        case staleSimulator
    }

    public let kind: Kind
    public let label: String
    public let identifier: String
    public let sizeBytes: UInt64
    public let removed: Bool

    public init(kind: Kind, label: String, identifier: String, sizeBytes: UInt64, removed: Bool) {
        self.kind = kind
        self.label = label
        self.identifier = identifier
        self.sizeBytes = sizeBytes
        self.removed = removed
    }
}

public struct CleanReport: Sendable, Equatable {
    public let apply: Bool
    public let derivedDataAgeDays: Int
    public let simAgeDays: Int
    public let candidates: [CleanCandidate]

    public var totalBytes: UInt64 {
        candidates.reduce(0) { $0 + $1.sizeBytes }
    }

    public func formattedText() -> String {
        let mode = apply ? "apply" : "dry run - pass --apply to delete"
        var lines: [String] = [
            "=== Clean build artifacts and stale simulators (\(mode)) ===",
        ]

        let ddItems = candidates.filter { $0.kind == .derivedData }
        lines.append("--- DerivedData older than \(derivedDataAgeDays)d ---")
        if ddItems.isEmpty {
            lines.append("  (none)")
        } else {
            for item in ddItems {
                lines.append("  \(item.label)  (\(Self.formatBytes(item.sizeBytes)))")
            }
        }

        let simItems = candidates.filter { $0.kind != .derivedData }
        lines.append("--- Dead ephemeral & stale simulators older than \(simAgeDays)d (booted/leased spared) ---")
        if simItems.isEmpty {
            lines.append("  (none)")
        } else {
            for item in simItems {
                let tag = item.kind == .ephemeralSimulator ? "orphaned ephemeral" : "stale"
                lines.append("  \(item.label) [\(tag)]  (\(Self.formatBytes(item.sizeBytes)))")
            }
        }

        lines.append("")
        if apply {
            let deletedCount = candidates.filter(\.removed).count
            lines.append("Removed \(deletedCount) item(s) (\(Self.formatBytes(totalBytes))).")
        } else {
            lines.append(
                "Nothing was deleted (\(candidates.count) candidate(s), \(Self.formatBytes(totalBytes))). "
                    + "Re-run with --apply to delete."
            )
        }
        return lines.joined(separator: "\n")
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024.0 && idx < units.count - 1 {
            value /= 1024.0
            idx += 1
        }
        if idx == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[idx])
    }
}

public struct DiskCleaner: Sendable {
    public let config: DiskCleanerConfig
    public let simctl: SimctlClient
    public let pool: SimLeasePool

    public init(config: DiskCleanerConfig = DiskCleanerConfig.fromEnvironment()) {
        self.config = config
        self.simctl = SimctlClient(customBinaryPath: config.simctlPath)
        self.pool = SimLeasePool(
            config: SimLeaseConfig(poolDir: config.poolDir, simctlPath: config.simctlPath)
        )
    }

    public func clean(
        now: Date = Date(),
        isProcessAlive: (pid_t) -> Bool = LockInspector.isProcessAlive
    ) -> CleanReport {
        var candidates: [CleanCandidate] = []
        let activeCutoff = now.addingTimeInterval(-Double(config.activeMinutes * 60))
        let ddCutoff = now.addingTimeInterval(-Double(config.derivedDataAgeDays * 86_400))
        let simCutoff = now.addingTimeInterval(-Double(config.simAgeDays * 86_400))

        // 1. Stale global DerivedData directories.
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: config.derivedDataDir) {
            for entry in entries.sorted() {
                let fullPath = (config.derivedDataDir as NSString).appendingPathComponent(entry)
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: fullPath, isDirectory: &isDir), isDir.boolValue else {
                    continue
                }
                guard let mtime = modificationDate(of: fullPath) else { continue }
                if mtime >= activeCutoff || mtime >= ddCutoff {
                    continue
                }
                let size = directorySizeBytes(atPath: fullPath)
                var removed = false
                if config.apply {
                    removed = (try? fm.removeItem(atPath: fullPath)) != nil
                }
                candidates.append(
                    CleanCandidate(
                        kind: .derivedData,
                        label: entry,
                        identifier: fullPath,
                        sizeBytes: size,
                        removed: removed
                    )
                )
            }
        }

        // 2. Dead ephemeral and stale Shutdown simulators (never Booted or leased).
        let allDevices = simctl.listDevices().values.flatMap { $0 }
        var handledUDIDs = Set<String>()

        for device in allDevices where !device.isBooted {
            let lowerUDID = device.udid.lowercased()
            if pool.isLeased(udid: device.udid) {
                continue
            }

            if let deadPID = Self.parseEphemeralPID(deviceName: device.name), !isProcessAlive(deadPID) {
                let devPath = (config.simDevicesDir as NSString).appendingPathComponent(device.udid)
                let size = directorySizeBytes(atPath: devPath)
                var removed = false
                if config.apply {
                    removed = simctl.delete(udid: device.udid)
                }
                candidates.append(
                    CleanCandidate(
                        kind: .ephemeralSimulator,
                        label: device.name,
                        identifier: device.udid,
                        sizeBytes: size,
                        removed: removed
                    )
                )
                handledUDIDs.insert(lowerUDID)
                continue
            }

            let devPath = (config.simDevicesDir as NSString).appendingPathComponent(device.udid)
            if let mtime = modificationDate(of: devPath), mtime < activeCutoff, mtime < simCutoff {
                let size = directorySizeBytes(atPath: devPath)
                var removed = false
                if config.apply {
                    removed = simctl.delete(udid: device.udid)
                }
                candidates.append(
                    CleanCandidate(
                        kind: .staleSimulator,
                        label: device.name,
                        identifier: device.udid,
                        sizeBytes: size,
                        removed: removed
                    )
                )
                handledUDIDs.insert(lowerUDID)
            }
        }

        return CleanReport(
            apply: config.apply,
            derivedDataAgeDays: config.derivedDataAgeDays,
            simAgeDays: config.simAgeDays,
            candidates: candidates
        )
    }

    public static func parseEphemeralPID(deviceName: String) -> pid_t? {
        let prefix = "xcgate ephemeral "
        guard deviceName.hasPrefix(prefix) else { return nil }
        let suffix = deviceName.dropFirst(prefix.count)
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber), let pid = Int32(suffix) else {
            return nil
        }
        return pid
    }

    private func modificationDate(of path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private func directorySizeBytes(atPath path: String) -> UInt64 {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else { return 0 }
        let url = URL(fileURLWithPath: path)
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsPackageDescendants]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
               values.isRegularFile == true,
               let size = values.fileSize
            {
                total += UInt64(max(0, size))
            }
        }
        return total
    }
}
