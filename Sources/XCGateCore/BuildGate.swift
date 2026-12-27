import Foundation

public enum BuildAction: String, Sendable, Equatable, CaseIterable {
    case build
    case buildForTesting = "build-for-testing"
    case analyze
    case archive
    case test
    case testWithoutBuilding = "test-without-building"
    case clean
    case installsrc
    case install
    case docbuild
}

public struct BuildGateConfig: Sendable, Equatable {
    public var xcodebuildPath: String
    public var stateDir: String
    public var slots: Int
    public var jobs: Int
    public var timeoutSeconds: TimeInterval
    public var pollInterval: TimeInterval
    public var bypassGate: Bool
    public var memoryConfig: MemoryGateConfig

    public init(
        xcodebuildPath: String = "/usr/bin/xcodebuild",
        stateDir: String = "/tmp/xcgate",
        slots: Int = 1,
        jobs: Int = 4,
        timeoutSeconds: TimeInterval = 1800,
        pollInterval: TimeInterval = 0.2,
        bypassGate: Bool = false,
        memoryConfig: MemoryGateConfig = MemoryGateConfig()
    ) {
        self.xcodebuildPath = xcodebuildPath
        self.stateDir = stateDir
        self.slots = max(1, slots)
        self.jobs = max(1, jobs)
        self.timeoutSeconds = max(0, timeoutSeconds)
        self.pollInterval = max(0.01, pollInterval)
        self.bypassGate = bypassGate
        self.memoryConfig = memoryConfig
    }

    public static func fromEnvironment(
        _ env: [String: String] = ProcessInfo.processInfo.environment
    ) -> BuildGateConfig {
        let stateDir = env["XCGATE_STATE_DIR"] ?? "/tmp/xcgate"
        let xcodebuild = env["XCGATE_XCODEBUILD_BIN"] ?? "/usr/bin/xcodebuild"
        let slots = env["XCGATE_BUILD_SLOTS"].flatMap(Int.init).map { max(1, $0) } ?? 1
        let jobs = env["XCGATE_BUILD_JOBS"].flatMap(Int.init).map { max(1, $0) } ?? 4
        let timeout = env["XCGATE_BUILD_TIMEOUT_SECONDS"].flatMap(TimeInterval.init) ?? 1800
        let bypass = env["XCGATE_BYPASS_GATE"] == "1"
        return BuildGateConfig(
            xcodebuildPath: xcodebuild,
            stateDir: stateDir,
            slots: slots,
            jobs: jobs,
            timeoutSeconds: timeout,
            bypassGate: bypass,
            memoryConfig: MemoryGateConfig.fromEnvironment(env)
        )
    }

    public var buildPoolDir: String {
        (stateDir as NSString).appendingPathComponent("build")
    }
}

public struct BuildPoolStatus: Sendable, Equatable {
    public let poolDir: String
    public let totalSlots: Int
    public let activeSlots: [Int]
    public let waitingTickets: [QueueTicket]

    public func formattedText() -> String {
        var lines: [String] = [
            "=== Build gate (\(poolDir), slots=\(totalSlots)) ===",
        ]
        if activeSlots.isEmpty {
            lines.append("  (no active builds)")
        } else {
            for slot in activeSlots {
                lines.append("  ACTIVE  slot-\(slot)")
            }
        }
        if !waitingTickets.isEmpty {
            lines.append("  Waiting queue (\(waitingTickets.count)):")
            for ticket in waitingTickets {
                lines.append("    WAIT  pid \(ticket.pid) (\(ticket.filename))")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct BuildGate: Sendable {
    public let config: BuildGateConfig
    public let environment: [String: String]

    public init(
        config: BuildGateConfig = BuildGateConfig.fromEnvironment(),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.config = config
        self.environment = environment
    }

    public var pool: SlotPool {
        SlotPool(rootDirectory: config.buildPoolDir, slotCount: config.slots)
    }

    public static func detectAction(in args: [String]) -> BuildAction? {
        for arg in args {
            if let action = BuildAction(rawValue: arg) {
                return action
            }
        }
        return nil
    }

    public static func injectJobsIfMissing(in args: [String], jobs: Int) -> [String] {
        if args.contains("-jobs") {
            return args
        }
        return ["-jobs", String(jobs)] + args
    }

    public static func normalizedArgs(_ args: [String], defaultAction: BuildAction) -> [String] {
        if detectAction(in: args) != nil {
            return args
        }
        return [defaultAction.rawValue] + args
    }

    public func status() -> BuildPoolStatus {
        BuildPoolStatus(
            poolDir: config.buildPoolDir,
            totalSlots: config.slots,
            activeSlots: pool.activeSlotIndices(),
            waitingTickets: pool.queue.liveTickets()
        )
    }

    /// Runs `xcodebuild` inside the FIFO compile queue with `-jobs` capping and memory gating.
    public func run(
        args: [String],
        onMessage: (@Sendable (String) -> Void)? = nil
    ) -> Int32 {
        let log: @Sendable (String) -> Void = onMessage ?? { msg in
            fputs("\(msg)\n", stderr)
        }

        if let memoryExit = checkMemoryGate(log: log) {
            return memoryExit
        }

        let finalArgs = Self.injectJobsIfMissing(in: args, jobs: config.jobs)

        if config.bypassGate {
            return ProcessRunner.runInherited(
                executable: config.xcodebuildPath,
                arguments: finalArgs,
                environment: environment
            )
        }

        let configuredSlots = config.slots
        let memConfig = config.memoryConfig
        let envCopy = environment

        let allowedSlotsClosure: @Sendable () -> Int = {
            guard configuredSlots > 1 else { return 1 }
            let snapshot = MemoryPressureMonitor.readSnapshot(environment: envCopy)
            let capGB = memConfig.effectiveHardSwapGB(for: snapshot)
            if snapshot.pressureLevel >= 4 || snapshot.swapUsedGB >= capGB {
                return 1
            }
            return configuredSlots
        }

        let lease: SlotLease
        do {
            let timeoutInt = Int(config.timeoutSeconds)
            lease = try pool.acquire(
                timeout: config.timeoutSeconds,
                pollInterval: config.pollInterval,
                allowedSlotCount: allowedSlotsClosure,
                onWait: {
                    log("xcgate: waiting for build slot (slots=\(configuredSlots), timeout \(timeoutInt)s)")
                }
            )
        } catch let err as FileLockError {
            log("xcgate: \(err.description)")
            return 75
        } catch {
            log("xcgate: failed to acquire build slot: \(error.localizedDescription)")
            return 75
        }
        defer { lease.release() }

        // Re-check memory after waiting in the queue.
        if let memoryExit = checkMemoryGate(log: log) {
            return memoryExit
        }

        return ProcessRunner.runInherited(
            executable: config.xcodebuildPath,
            arguments: finalArgs,
            environment: environment
        )
    }

    private func checkMemoryGate(log: (String) -> Void) -> Int32? {
        if config.bypassGate || config.memoryConfig.bypass {
            return nil
        }
        let snapshot = MemoryPressureMonitor.readSnapshot(environment: environment)
        let decision = MemoryPressureEvaluator.evaluate(
            snapshot: snapshot,
            config: config.memoryConfig,
            kind: .build
        )
        switch decision {
        case .allow:
            return nil
        case .warn(let msg):
            log("xcgate: \(msg)")
            return nil
        case .deny(let msg):
            log("xcgate: \(msg)")
            return decision.exitCode
        }
    }
}
